import Foundation
import SQLite3

/// One applied file operation. Undo reverses `to` → `from`.
public struct JournalEntry: Codable, Sendable, Equatable {
    public var id: String
    public var planId: String?
    public var time: Date
    public var op: String          // "rename" | "move" | "mkdir"
    public var from: String
    public var to: String
    public var actor: String       // "neatly", "watch", or the MCP client / CLI --agent name
    public var category: String?
    public var undone: Bool
    public var why: String? = nil  // the reason shown to the person ("fits PO better")
}

/// SQLite log of everything Neatly did, plus per-kind trust counters.
/// Single connection guarded by a lock; fine for one process.
public final class Journal: @unchecked Sendable {
    private var db: OpaquePointer?
    private let lock = NSLock()
    private static let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

    public init(url: URL) throws {
        guard sqlite3_open(url.path, &db) == SQLITE_OK else { throw NeatlyError.io("cannot open journal at \(url.path)") }
        // The app, the login watcher and agents share this file: wait for another writer instead of failing
        // (a failed record after a move would leave a move nobody can undo).
        sqlite3_busy_timeout(db, 10_000)
        try exec("""
        PRAGMA journal_mode=WAL;
        CREATE TABLE IF NOT EXISTS actions(
          id TEXT PRIMARY KEY, plan_id TEXT, time REAL NOT NULL, op TEXT NOT NULL,
          src TEXT NOT NULL, dst TEXT NOT NULL, actor TEXT NOT NULL, category TEXT, undone INTEGER NOT NULL DEFAULT 0);
        CREATE INDEX IF NOT EXISTS actions_time ON actions(time);
        CREATE TABLE IF NOT EXISTS trust(key TEXT PRIMARY KEY, keeps INTEGER NOT NULL DEFAULT 0, undos INTEGER NOT NULL DEFAULT 0);
        CREATE TABLE IF NOT EXISTS judgments(key TEXT PRIMARY KEY, path TEXT NOT NULL, json TEXT NOT NULL, used REAL NOT NULL);
        CREATE INDEX IF NOT EXISTS judgments_used ON judgments(used);
        CREATE INDEX IF NOT EXISTS judgments_path ON judgments(path);
        CREATE TABLE IF NOT EXISTS placements(action_id TEXT PRIMARY KEY, bookmark BLOB, path TEXT NOT NULL, category TEXT,
          domain TEXT, ext TEXT, time REAL NOT NULL, state TEXT NOT NULL DEFAULT 'placed');
        CREATE TABLE IF NOT EXISTS corrections(id INTEGER PRIMARY KEY AUTOINCREMENT, time REAL NOT NULL, action_id TEXT,
          category TEXT, domain TEXT, ext TEXT, neatly_path TEXT NOT NULL, user_path TEXT NOT NULL);
        CREATE TABLE IF NOT EXISTS dismissed(key TEXT PRIMARY KEY);
        """)
        try? exec("ALTER TABLE actions ADD COLUMN why TEXT")   // added later; fails harmlessly once it exists
    }

    deinit { sqlite3_close(db) }

    private func exec(_ sql: String) throws {
        var err: UnsafeMutablePointer<CChar>?
        if sqlite3_exec(db, sql, nil, nil, &err) != SQLITE_OK {
            let msg = err.map { String(cString: $0) } ?? "unknown"
            sqlite3_free(err)
            throw NeatlyError.io("sqlite: \(msg)")
        }
    }

    private func run(_ sql: String, _ bind: [Any?] = [], row: ((OpaquePointer) -> Void)? = nil) throws {
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else {
            throw NeatlyError.io("sqlite prepare: \(String(cString: sqlite3_errmsg(db)))")
        }
        defer { sqlite3_finalize(stmt) }
        for (i, v) in bind.enumerated() {
            let idx = Int32(i + 1)
            switch v {
            case nil: sqlite3_bind_null(stmt, idx)
            case let s as String: sqlite3_bind_text(stmt, idx, s, -1, Self.transient)
            case let d as Double: sqlite3_bind_double(stmt, idx, d)
            case let n as Int: sqlite3_bind_int64(stmt, idx, Int64(n))
            case let b as Bool: sqlite3_bind_int(stmt, idx, b ? 1 : 0)
            case let d as Data: _ = d.withUnsafeBytes { sqlite3_bind_blob(stmt, idx, $0.baseAddress, Int32(d.count), Self.transient) }
            default: sqlite3_bind_text(stmt, idx, "\(v!)", -1, Self.transient)
            }
        }
        while true {
            let rc = sqlite3_step(stmt)
            if rc == SQLITE_ROW { row?(stmt!) }
            else if rc == SQLITE_DONE { break }
            else { throw NeatlyError.io("sqlite step: \(String(cString: sqlite3_errmsg(db)))") }
        }
    }

    private static func text(_ s: OpaquePointer, _ i: Int32) -> String? {
        sqlite3_column_text(s, i).map { String(cString: $0) }
    }

    public func record(_ e: JournalEntry) throws {
        lock.lock(); defer { lock.unlock() }
        try run("INSERT INTO actions(id,plan_id,time,op,src,dst,actor,category,undone,why) VALUES(?,?,?,?,?,?,?,?,?,?)",
                [e.id, e.planId, e.time.timeIntervalSince1970, e.op, e.from, e.to, e.actor, e.category, e.undone, e.why])
    }

    public func markUndone(_ id: String) throws {
        lock.lock(); defer { lock.unlock() }
        try run("UPDATE actions SET undone=1 WHERE id=?", [id])
    }

    /// Newest first. `planId` filters to one plan.
    public func recent(limit: Int = 50, planId: String? = nil, includeUndone: Bool = true) throws -> [JournalEntry] {
        lock.lock(); defer { lock.unlock() }
        var out: [JournalEntry] = []
        var sql = "SELECT id,plan_id,time,op,src,dst,actor,category,undone,why FROM actions"
        var where_: [String] = []
        var bind: [Any?] = []
        if let planId { where_.append("plan_id=?"); bind.append(planId) }
        if !includeUndone { where_.append("undone=0") }
        if !where_.isEmpty { sql += " WHERE " + where_.joined(separator: " AND ") }
        sql += " ORDER BY time DESC, rowid DESC LIMIT ?"
        bind.append(limit)
        try run(sql, bind) { s in
            out.append(JournalEntry(
                id: Self.text(s, 0) ?? "", planId: Self.text(s, 1),
                time: Date(timeIntervalSince1970: sqlite3_column_double(s, 2)),
                op: Self.text(s, 3) ?? "", from: Self.text(s, 4) ?? "", to: Self.text(s, 5) ?? "",
                actor: Self.text(s, 6) ?? "", category: Self.text(s, 7), undone: sqlite3_column_int(s, 8) != 0, why: Self.text(s, 9)))
        }
        return out
    }

    public func entry(_ id: String) throws -> JournalEntry? {
        try recent(limit: 100_000).first { $0.id == id }
    }

    // MARK: trust

    public func bumpTrust(_ key: String, keep: Int = 0, undo: Int = 0) throws {
        lock.lock(); defer { lock.unlock() }
        try run("""
        INSERT INTO trust(key,keeps,undos) VALUES(?,?,?)
        ON CONFLICT(key) DO UPDATE SET keeps=max(0,keeps+excluded.keeps), undos=undos+excluded.undos
        """, [key, keep, undo])
    }

    public func trust(_ key: String) throws -> (keeps: Int, undos: Int) {
        lock.lock(); defer { lock.unlock() }
        var r = (keeps: 0, undos: 0)
        try run("SELECT keeps,undos FROM trust WHERE key=?", [key]) { s in
            r = (Int(sqlite3_column_int(s, 0)), Int(sqlite3_column_int(s, 1)))
        }
        return r
    }


    /// The person took back what Neatly did to the file at this path: it never does that one alone again.
    public func wasUndone(_ path: String) -> Bool {
        let alt = path.hasPrefix("/private/") ? String(path.dropFirst("/private".count)) : "/private" + path
        lock.lock(); defer { lock.unlock() }
        var hit = false
        try? run("SELECT 1 FROM actions WHERE undone=1 AND op IN ('move','rename') AND src IN (?,?) LIMIT 1", [path, alt]) { _ in hit = true }
        return hit
    }

    /// How often the person took this kind of action back, out of the last `window` times it was done.
    /// Old undos fade as newer ones are kept, so one bad batch doesn't make Neatly timid forever.
    public func recentUndos(_ category: String, _ op: String, window: Int = 20) -> Int {
        lock.lock(); defer { lock.unlock() }
        var undone = 0, oldest = 0.0
        try? run("SELECT COALESCE(SUM(undone),0), COALESCE(MIN(time),0) FROM (SELECT undone, time FROM actions WHERE category=? AND op=? ORDER BY time DESC LIMIT ?)",
                 [category, op, window]) { s in undone = Int(sqlite3_column_int(s, 0)); oldest = sqlite3_column_double(s, 1) }
        // A file the person moved or renamed again afterwards is taking it back too.
        var corrected = 0
        try? run("SELECT neatly_path, user_path FROM corrections WHERE category=? AND time>=?", [category, oldest]) { s in
            guard let a = sqlite3_column_text(s, 0), let b = sqlite3_column_text(s, 1) else { return }
            let renamedOnly = (String(cString: a) as NSString).deletingLastPathComponent == (String(cString: b) as NSString).deletingLastPathComponent
            if renamedOnly == (op == "rename") { corrected += 1 }
        }
        return undone + corrected
    }

    // MARK: Judgment cache (see JudgmentCache)

    func judgment(_ key: String) -> String? {
        lock.lock(); defer { lock.unlock() }
        var out: String?
        try? run("SELECT json FROM judgments WHERE key=?", [key]) { out = Self.text($0, 0) }
        if out != nil { try? run("UPDATE judgments SET used=? WHERE key=?", [Date().timeIntervalSince1970, key]) }
        return out
    }

    func putJudgment(_ key: String, path: String, json: String) {
        lock.lock(); defer { lock.unlock() }
        try? run("INSERT OR REPLACE INTO judgments(key,path,json,used) VALUES(?,?,?,?)", [key, path, json, Date().timeIntervalSince1970])
        try? run("DELETE FROM judgments WHERE path=? AND key<>?", [path, key])   // older versions of this file
    }

    /// Least recently used go first; entries for files that no longer exist go too.
    public func pruneJudgments(keep: Int) {
        lock.lock(); defer { lock.unlock() }
        var paths: [String] = []
        try? run("SELECT DISTINCT path FROM judgments") { if let p = Self.text($0, 0) { paths.append(p) } }
        for p in paths where !FileManager.default.fileExists(atPath: p) { try? run("DELETE FROM judgments WHERE path=?", [p]) }
        try? run("DELETE FROM judgments WHERE key IN (SELECT key FROM judgments ORDER BY used DESC LIMIT -1 OFFSET ?)", [keep])
    }

    public func judgmentCount() -> Int {
        lock.lock(); defer { lock.unlock() }
        var n = 0
        try? run("SELECT COUNT(*) FROM judgments") { n = Int(sqlite3_column_int64($0, 0)) }
        return n
    }

    // MARK: Placements and corrections (see Corrections.swift)

    public struct Placement: Sendable { public var actionId: String; public var bookmark: Data?; public var path: String
        public var category: String?; public var domain: String?; public var ext: String?; public var time: Date }

    public func place(_ p: Placement) {
        lock.lock(); defer { lock.unlock() }
        try? run("INSERT OR REPLACE INTO placements(action_id,bookmark,path,category,domain,ext,time,state) VALUES(?,?,?,?,?,?,?, 'placed')",
                 [p.actionId, p.bookmark, p.path, p.category, p.domain, p.ext, p.time.timeIntervalSince1970])
    }

    public func placements(since: Date) -> [Placement] {
        lock.lock(); defer { lock.unlock() }
        var out: [Placement] = []
        try? run("""
            SELECT p.action_id,p.bookmark,p.path,p.category,p.domain,p.ext,p.time FROM placements p
            JOIN actions a ON a.id=p.action_id WHERE p.state='placed' AND a.undone=0 AND p.time>=?
            """, [since.timeIntervalSince1970]) { s in
            let blob = sqlite3_column_blob(s, 1).map { Data(bytes: $0, count: Int(sqlite3_column_bytes(s, 1))) }
            out.append(Placement(actionId: Self.text(s, 0) ?? "", bookmark: blob, path: Self.text(s, 2) ?? "",
                                 category: Self.text(s, 3), domain: Self.text(s, 4), ext: Self.text(s, 5),
                                 time: Date(timeIntervalSince1970: sqlite3_column_double(s, 6))))
        }
        return out
    }

    /// Neatly moved this file again: the old placement is no longer the person's to correct.
    public func supersede(path: String) {
        lock.lock(); defer { lock.unlock() }
        try? run("UPDATE placements SET state='superseded' WHERE path=? AND state='placed'", [path])
    }

    public func setPlacementState(_ actionId: String, _ state: String, path: String? = nil) {
        lock.lock(); defer { lock.unlock() }
        if let path { try? run("UPDATE placements SET state=?, path=? WHERE action_id=?", [state, path, actionId]) }
        else { try? run("UPDATE placements SET state=? WHERE action_id=?", [state, actionId]) }
    }

    public struct Correction: Codable, Sendable { public var time: Date; public var actionId: String?; public var category: String?
        public var domain: String?; public var ext: String?; public var neatlyPath: String; public var userPath: String }

    /// Did any Neatly action leave a file at this path (moved there, or undone back to it)?
    public func neatlyPut(at path: String) -> Bool {
        // The journal keeps paths as they were given; /tmp and /private/tmp (/var, /private/var) are the same place.
        let alt = path.hasPrefix("/private/") ? String(path.dropFirst("/private".count)) : "/private" + path
        if path != alt, ["/tmp/", "/var/", "/private/tmp/", "/private/var/"].contains(where: path.hasPrefix), neatlyPutExact(alt) { return true }
        return neatlyPutExact(path)
    }

    /// How many times Neatly has moved a file with this name (not undone). Rounds use it to stop a file
    /// bouncing between two folders: Neatly may correct itself once, then the file stays.
    public func timesMoved(name: String) -> Int {
        lock.lock(); defer { lock.unlock() }
        var n = 0
        try? run("SELECT COUNT(*) FROM actions WHERE op IN ('move','rename') AND undone=0 AND (dst LIKE ? ESCAPE '\\')",
                 ["%/" + name.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "%", with: "\\%").replacingOccurrences(of: "_", with: "\\_")]) { st in n = Int(sqlite3_column_int(st, 0)) }
        return n
    }

    func neatlyPutExact(_ path: String) -> Bool {
        lock.lock(); defer { lock.unlock() }
        var hit = false
        try? run("""
            SELECT 1 FROM actions WHERE (dst=? AND undone=0) OR (src=? AND undone=1)
              OR (op='move-folder' AND undone=0 AND substr(?, 1, length(dst) + 1) = dst || '/') LIMIT 1
            """, [path, path, path]) { _ in hit = true }
        return hit
    }

    public func addCorrection(_ c: Correction) {
        lock.lock(); defer { lock.unlock() }
        try? run("INSERT INTO corrections(time,action_id,category,domain,ext,neatly_path,user_path) VALUES(?,?,?,?,?,?,?)",
                 [c.time.timeIntervalSince1970, c.actionId, c.category, c.domain, c.ext, c.neatlyPath, c.userPath])
    }

    public func corrections(limit: Int = 500) -> [Correction] {
        lock.lock(); defer { lock.unlock() }
        var out: [Correction] = []
        try? run("SELECT time,action_id,category,domain,ext,neatly_path,user_path FROM corrections ORDER BY time DESC LIMIT ?", [limit]) { s in
            out.append(Correction(time: Date(timeIntervalSince1970: sqlite3_column_double(s, 0)), actionId: Self.text(s, 1),
                                  category: Self.text(s, 2), domain: Self.text(s, 3), ext: Self.text(s, 4),
                                  neatlyPath: Self.text(s, 5) ?? "", userPath: Self.text(s, 6) ?? ""))
        }
        return out
    }

    /// Every trust counter ("move:Screenshots" → kept 12, undone 1), for the app's Memory page.
    public func allTrust() -> [(key: String, keeps: Int, undos: Int)] {
        lock.lock(); defer { lock.unlock() }
        var out: [(String, Int, Int)] = []
        try? run("SELECT key, keeps, undos FROM trust ORDER BY keeps + undos DESC") { st in
            out.append((String(cString: sqlite3_column_text(st, 0)), Int(sqlite3_column_int(st, 1)), Int(sqlite3_column_int(st, 2))))
        }
        return out
    }
    public func resetTrust(_ key: String) { lock.lock(); defer { lock.unlock() }; try? run("DELETE FROM trust WHERE key=?", [key]) }

    /// Suggestions the person unchecked (never offered again), as "skip:<source>→<folder>".
    public func dismissedKeys() -> [String] {
        lock.lock(); defer { lock.unlock() }
        var out: [String] = []
        try? run("SELECT key FROM dismissed") { st in out.append(String(cString: sqlite3_column_text(st, 0))) }
        return out
    }
    public func undismiss(_ key: String) { lock.lock(); defer { lock.unlock() }; try? run("DELETE FROM dismissed WHERE key=?", [key]) }

    public func dismiss(_ key: String) { lock.lock(); defer { lock.unlock() }; try? run("INSERT OR IGNORE INTO dismissed(key) VALUES(?)", [key]) }
    public func isDismissed(_ key: String) -> Bool {
        lock.lock(); defer { lock.unlock() }
        var hit = false
        try? run("SELECT 1 FROM dismissed WHERE key=?", [key]) { _ in hit = true }
        return hit
    }
}
