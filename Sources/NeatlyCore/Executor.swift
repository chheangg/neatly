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

    static func newId() -> String { "a" + String(UUID().uuidString.prefix(8)).lowercased() }

    /// Applies items (all, or `only` ids). Each item stands alone: one failure does not stop the rest.
    public func apply(_ plan: Plan, only: Set<String>? = nil, autoOnly: Bool = false, actor: String) -> ApplyResult {
        var result = ApplyResult(planId: plan.id, done: [], failed: [])
        let fm = FileManager.default
        // What the person left unchecked is a "no": remember it so later rounds don't ask again.
        if let only, !autoOnly { for item in plan.items where !only.contains(item.id) { journal.dismiss(Plan.skipKey(item)) } }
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
                let folder = dest.deletingLastPathComponent()
                if !fm.fileExists(atPath: folder.path) {
                    guard policy.isInsideAllowedRoot(folder.path) else { throw NeatlyError.unsafe("folder outside allowed folders") }
                    // Journal every folder made, outermost first: undo (newest first) removes Screenshots/2026-11, then Screenshots.
                    for made in Self.missingFolders(folder) {
                        try fm.createDirectory(atPath: made, withIntermediateDirectories: false)
                        try journal.record(JournalEntry(id: Self.newId(), planId: plan.id, time: Date(), op: "mkdir",
                                                        from: made, to: made, actor: actor, category: item.category.rawValue, undone: false))
                    }
                    try journal.bumpTrust(Trust.key(item.category, "folder"), keep: 1)
                }
                dest = SafetyPolicy.freeURL(dest)              // the world may have changed since planning
                try policy.checkDestination(dest)
                try fm.moveItem(at: src, to: dest)             // same-volume move: atomic rename(2)
                journal.supersede(path: src.path)
                let op = item.folder == true ? "move-folder" : item.moves ? "move" : "rename"
                let aid = Self.newId()
                try journal.record(JournalEntry(id: aid, planId: plan.id, time: Date(), op: op,
                                                from: src.path, to: dest.path, actor: actor, category: item.category.rawValue, undone: false,
                                                why: item.why.isEmpty ? nil : item.why.joined(separator: "; ")))
                if item.folder != true { Corrections(journal: journal).track(actionId: aid, at: dest, category: item.category.rawValue) }
                if item.renames { try journal.bumpTrust(Trust.key(item.category, "rename"), keep: 1) }
                if item.moves { try journal.bumpTrust(Trust.key(item.category, "move"), keep: 1) }
                result.done.append(.init(item: item.id, action: op, to: dest.path))
            } catch {
                result.failed.append(.init(item: item.id, reason: "\(error)"))
            }
        }
        // Folding / merging empties folders Neatly made: remove them (journaled; undo puts them back).
        let emptied = Set(plan.items.filter { ["fold", "merge"].contains($0.decidedBy) && result.done.map(\.item).contains($0.id) }
                            .map { URL(fileURLWithPath: $0.source).deletingLastPathComponent().path })
        for dir in emptied.sorted(by: { $0.count > $1.count }) {
            let rest = (try? fm.contentsOfDirectory(atPath: dir))?.filter { $0 != ".DS_Store" } ?? ["?"]
            guard rest.isEmpty, policy.isInsideAllowedRoot(dir) else { continue }
            try? fm.removeItem(atPath: dir + "/.DS_Store")
            if (try? fm.removeItem(atPath: dir)) != nil {
                try? journal.record(JournalEntry(id: Self.newId(), planId: plan.id, time: Date(), op: "rmdir", from: dir, to: dir,
                                                 actor: actor, category: nil, undone: false, why: "empty after tidying"))
            }
        }
        return result
    }

    /// Single direct operation (agent `rename` / `move` tools). Records like a one-item plan.
    public func move(_ src: URL, to dest: URL, op: String, actor: String) throws -> JournalEntry {
        try policy.checkSource(src, to: dest)
        let fm = FileManager.default
        let folder = dest.deletingLastPathComponent()
        if !fm.fileExists(atPath: folder.path) {
            guard policy.isInsideAllowedRoot(folder.path) else { throw NeatlyError.unsafe("folder outside allowed folders") }
            for made in Self.missingFolders(folder) {
                try fm.createDirectory(atPath: made, withIntermediateDirectories: false)
                try journal.record(JournalEntry(id: Self.newId(), planId: nil, time: Date(), op: "mkdir", from: made, to: made, actor: actor, category: nil, undone: false))
            }
        }
        try policy.checkDestination(dest)
        try fm.moveItem(at: src, to: dest)
        journal.supersede(path: src.path)
        let e = JournalEntry(id: Self.newId(), planId: nil, time: Date(), op: op, from: src.path, to: dest.path, actor: actor, category: nil, undone: false)
        try journal.record(e)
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
                    // Only remove a folder Neatly made if it is empty again (ignoring .DS_Store).
                    let contents = (try? fm.contentsOfDirectory(atPath: e.to))?.filter { $0 != ".DS_Store" } ?? []
                    if contents.isEmpty { try? fm.removeItem(atPath: e.to) }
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
