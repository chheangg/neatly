import Foundation

public struct ApplyResult: Codable, Sendable {
    public var planId: String
    public var done: [Done]
    public var failed: [Failed]
    public struct Done: Codable, Sendable { public var item: String; public var action: String; public var to: String }
    public struct Failed: Codable, Sendable { public var item: String; public var reason: String }
}

public struct UndoResult: Codable, Sendable {
    public var undone: [String]   // action ids
    public var failed: [ApplyResult.Failed]
}

/// The only code that touches the file system. Rename / move / mkdir; never delete files.
public struct Executor: Sendable {
    public let policy: SafetyPolicy
    public let journal: Journal

    public init(policy: SafetyPolicy, journal: Journal) { self.policy = policy; self.journal = journal }

    /// Folders that don't exist yet on the way to `folder`, outermost first.
    static func missingFolders(_ folder: URL) -> [String] {
        var out: [String] = [], u = folder.standardizedFileURL
        while !FileManager.default.fileExists(atPath: u.path), u.path != "/" { out.insert(u.path, at: 0); u = u.deletingLastPathComponent() }
        return out
    }

    /// Who counts as the person: the app ("you") and the command line ("cli"). Tests act as "test".
    static let personActors: Set<String> = ["you", "app", "cli", "test"]

    static func newId() -> String { "a" + String(UUID().uuidString.prefix(8)).lowercased() }

    /// Remove a folder only if it is really an empty folder: not a file, not a link, nothing inside
    /// (a Finder .DS_Store aside). rmdir(2) refuses anything not empty, so a file that lands in the
    /// meantime is never deleted with it.
    static func removeEmptyFolder(_ path: String) -> Bool {
        var st = stat()
        guard lstat(path, &st) == 0, (st.st_mode & S_IFMT) == S_IFDIR else { return false }
        let rest = ((try? FileManager.default.contentsOfDirectory(atPath: path)) ?? ["?"]).filter { $0 != ".DS_Store" }
        guard rest.isEmpty else { return false }
        if FileManager.default.fileExists(atPath: path + "/.DS_Store") { unlink(path + "/.DS_Store") }
        return rmdir(path) == 0
    }

    /// Make the missing folders on the way to `folder`, each journaled (outermost first, so undo removes
    /// the innermost first). Checked before anything is made: really inside a root, not in a project.
    func makeFolders(_ folder: URL, planId: String?, actor: String, category: String?) throws -> Bool {
        guard !FileManager.default.fileExists(atPath: folder.path) else { return false }
        try policy.checkNewFolder(folder.path)
        for made in Self.missingFolders(folder) {
            try FileManager.default.createDirectory(atPath: made, withIntermediateDirectories: false)
            do {
                try journal.record(JournalEntry(id: Self.newId(), planId: planId, time: Date(), op: "mkdir",
                                                from: made, to: made, actor: actor, category: category, undone: false))
            } catch { _ = Self.removeEmptyFolder(made); throw error }
        }
        return true
    }

    /// Move, then journal; if the journal can't be written, move it back, so every move stays undoable.
    func moveJournaled(_ src: URL, to dest: URL, entry: JournalEntry) throws {
        try policy.checkDestination(dest)
        try FileManager.default.moveItem(at: src, to: dest)    // same-volume move: atomic rename(2); refuses an existing dest
        do { try journal.record(entry) } catch {
            try? FileManager.default.moveItem(at: dest, to: src)
            throw error
        }
        journal.supersede(path: src.path)
    }

    /// Parking places (Duplicates, Installers, Older versions…) aren't "a new folder for this kind of file".
    static func isParking(_ item: PlanItem) -> Bool {
        let folder = URL(fileURLWithPath: item.destination).deletingLastPathComponent().lastPathComponent
        return ["Duplicates", "Installers", "Archives", "Older versions"].contains(folder) || item.decidedBy == "versions"
    }

    /// Applies items (all, or `only` ids). Each item stands alone: one failure does not stop the rest.
    public func apply(_ plan: Plan, only: Set<String>? = nil, autoOnly: Bool = false, actor: String) -> ApplyResult {
        var result = ApplyResult(planId: plan.id, done: [], failed: [])
        let fm = FileManager.default
        if let only {
            // Unknown ids are a mistake, not a "no": report them, and dismiss nothing unless something matched.
            let ids = Set(plan.items.map(\.id))
            for bad in only.subtracting(ids).sorted() { result.failed.append(.init(item: bad, reason: "no item \(bad) in plan \(plan.id)")) }
            // What the person left unchecked is a "no": remember it so later rounds don't ask again.
            if !autoOnly, !only.isDisjoint(with: ids) { for item in plan.items where !only.contains(item.id) { journal.dismiss(Plan.skipKey(item)) } }
        }
        // Trust grows from what the person chose in the app or Terminal, not from Neatly's own
        // automatic moves or an agent's (an agent's applies must not make the watcher bolder).
        let countsAsKeep = Self.personActors.contains(actor) && !autoOnly
        for item in plan.items {
            if let only, !only.contains(item.id) { continue }
            if autoOnly && !item.auto { continue }
            do {
                let src = URL(fileURLWithPath: item.source)
                if item.folder == true {
                    if let r = policy.folderRefusal(src) { throw NeatlyError.unsafe("\(src.path): \(r)") }
                } else {
                    try policy.checkSource(src, to: URL(fileURLWithPath: item.destination))
                }
                var dest = URL(fileURLWithPath: item.destination)
                if item.folder == true, canonical(dest.path).hasPrefix(canonical(src.path) + "/") {
                    throw NeatlyError.badArgument("can't move a folder into itself")
                }
                let made = try makeFolders(dest.deletingLastPathComponent(), planId: plan.id, actor: actor, category: item.category.rawValue)
                if made, countsAsKeep, !Self.isParking(item) { try? journal.bumpTrust(Trust.key(item.category, "folder"), keep: 1) }
                dest = SafetyPolicy.freeURL(dest)              // the world may have changed since planning
                let op = item.folder == true ? "move-folder" : item.moves ? "move" : "rename"
                let aid = Self.newId()
                try moveJournaled(src, to: dest, entry: JournalEntry(id: aid, planId: plan.id, time: Date(), op: op,
                                                from: src.path, to: dest.path, actor: actor, category: item.category.rawValue, undone: false,
                                                why: item.why.isEmpty ? nil : item.why.joined(separator: "; ")))
                if item.folder != true { Corrections(journal: journal).track(actionId: aid, at: dest, category: item.category.rawValue) }
                if countsAsKeep {
                    if item.renames { try? journal.bumpTrust(Trust.key(item.category, "rename"), keep: 1) }
                    if item.moves { try? journal.bumpTrust(Trust.key(item.category, "move"), keep: 1) }
                }
                result.done.append(.init(item: item.id, action: op, to: dest.path))
            } catch {
                result.failed.append(.init(item: item.id, reason: "\(error)"))
            }
        }
        // Folding / merging empties folders Neatly made: remove them (journaled; undo puts them back).
        let emptied = Set(plan.items.filter { ["fold", "merge"].contains($0.decidedBy) && result.done.map(\.item).contains($0.id) }
                            .map { URL(fileURLWithPath: $0.source).deletingLastPathComponent().path })
        for dir in emptied.sorted(by: { $0.count > $1.count }) where policy.isInsideAllowedRoot(canonical(dir)) && !policy.allowedRoots.contains(canonical(dir)) {
            if Self.removeEmptyFolder(dir) {
                try? journal.record(JournalEntry(id: Self.newId(), planId: plan.id, time: Date(), op: "rmdir", from: dir, to: dir,
                                                 actor: actor, category: nil, undone: false, why: "empty after tidying"))
            }
        }
        return result
    }

    /// Single direct operation (agent `rename` / `move` tools). Records like a one-item plan.
    public func move(_ src: URL, to dest: URL, op: String, actor: String) throws -> JournalEntry {
        try policy.checkSource(src, to: dest)
        try policy.checkDestination(dest)
        _ = try makeFolders(dest.deletingLastPathComponent(), planId: nil, actor: actor, category: nil)
        let e = JournalEntry(id: Self.newId(), planId: nil, time: Date(), op: op, from: src.path, to: dest.path, actor: actor, category: nil, undone: false)
        try moveJournaled(src, to: dest, entry: e)
        Corrections(journal: journal).track(actionId: e.id, at: dest, category: nil)
        return e
    }

    /// Undo an action id, a plan id, or (nil) the most recent plan / action.
    public func undo(_ target: String?) throws -> UndoResult {
        var entries: [JournalEntry]
        // A plan id (plans "p…", Tell's "t…", any other kind) undoes every action of that plan; otherwise an action id.
        if let target, !target.hasPrefix("a"), let all = try? journal.recent(limit: 10_000, planId: target, includeUndone: true), !all.isEmpty {
            entries = all.filter { !$0.undone }
        } else if let target {
            guard let e = try journal.entry(target) else { throw NeatlyError.notFound("action \(target)") }
            if e.op == "corrected" { throw NeatlyError.badArgument("that was the person's own move; Neatly never reverses it") }
            entries = e.undone ? [] : [e]
        } else {
            guard let last = try journal.recent(limit: 50, includeUndone: false).first(where: { $0.op != "corrected" }) else { return UndoResult(undone: [], failed: []) }
            entries = last.planId.map { (try? journal.recent(limit: 10_000, planId: $0, includeUndone: false)) ?? [last] } ?? [last]
        }
        entries.removeAll { $0.op == "corrected" }   // the person's own moves are never reversed
        // Journal order is newest first (rowid tiebreak), so files go back before their folders are removed.
        var result = UndoResult(undone: [], failed: [])
        let fm = FileManager.default
        for e in entries {
            do {
                if e.op == "rmdir" {
                    try fm.createDirectory(atPath: e.to, withIntermediateDirectories: true)
                } else if e.op == "mkdir" {
                    // Only remove a folder Neatly made if it is still an empty folder (never a file now at that path).
                    _ = Self.removeEmptyFolder(e.to)
                } else {
                    guard fm.fileExists(atPath: e.to) else { throw NeatlyError.notFound("\(e.to) moved since") }
                    let back = SafetyPolicy.freeURL(URL(fileURLWithPath: e.from))
                    try fm.createDirectory(at: back.deletingLastPathComponent(), withIntermediateDirectories: true)
                    try fm.moveItem(atPath: e.to, toPath: back.path)
                    if let c = e.category.flatMap(Category.init(rawValue:)) {
                        try journal.bumpTrust(Trust.key(c, e.op), keep: -1, undo: 1)
                    }
                }
                try journal.markUndone(e.id)
                result.undone.append(e.id)
            } catch {
                result.failed.append(.init(item: e.id, reason: "\(error)"))
            }
        }
        return result
    }
}
