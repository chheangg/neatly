import Foundation

/// Learning from what the person does, not only from undo.
///
/// When Neatly places a file it keeps a bookmark (an alias). Bookmarks follow a file across renames and
/// moves on the same volume by file identity (APFS), so later we can find where the person put it.
/// FSEvents is not used: its rename flags can't be paired reliably; re-checking by identity can.
///
/// - Moved or renamed by the person after Neatly placed it → a correction: trust for that kind drops,
///   the correction is remembered, and repeated corrections become a learned home (planner) and,
///   when the files share a source, a suggested rule.
/// - Gone (deleted, other volume) or in the Trash → not a placement signal; just stop tracking.
public struct Corrections: Sendable {
    let journal: Journal
    public static let window: TimeInterval = 60 * 86400    // track placements for 60 days
    public static let learnAfter = 2                       // corrections before Neatly changes its mind

    public init(journal: Journal) { self.journal = journal }

    /// Called by Executor right after a file lands.
    public func track(actionId: String, at url: URL, category: String?) {
        let bookmark = try? url.bookmarkData(options: [], includingResourceValuesForKeys: nil, relativeTo: nil)
        let domain = FileInspector.whereFroms(url).first.flatMap(FileInspector.domain(of:))
        journal.place(.init(actionId: actionId, bookmark: bookmark, path: url.path, category: category,
                            domain: domain, ext: url.pathExtension.lowercased(), time: Date()))
    }

    /// Look for files the person moved or renamed after Neatly placed them. Returns new corrections.
    @discardableResult
    public func check(now: Date = Date()) -> [Journal.Correction] {
        var found: [Journal.Correction] = []
        for p in journal.placements(since: now.addingTimeInterval(-Self.window)) {
            if FileManager.default.fileExists(atPath: p.path) { continue }
            var stale = false
            guard let data = p.bookmark,
                  let url = try? URL(resolvingBookmarkData: data, options: [.withoutUI, .withoutMounting], relativeTo: nil, bookmarkDataIsStale: &stale),
                  FileManager.default.fileExists(atPath: url.path) else {
                journal.setPlacementState(p.actionId, "gone"); continue
            }
            let now = canonical(url.path)
            if now.contains("/.Trash/") || now.contains("/.Trashes/") { journal.setPlacementState(p.actionId, "trashed"); continue }
            // Neatly put it there itself (a later plan, the watcher, an undo): not the person's correction.
            if journal.neatlyPut(at: now) { journal.setPlacementState(p.actionId, "superseded", path: now); continue }
            let c = Journal.Correction(time: Date(), actionId: p.actionId, category: p.category, domain: p.domain, ext: p.ext,
                                       neatlyPath: p.path, userPath: now)
            journal.addCorrection(c)
            let renamedOnly = URL(fileURLWithPath: p.path).deletingLastPathComponent().path == URL(fileURLWithPath: now).deletingLastPathComponent().path
            if let cat = p.category, let category = Category(rawValue: cat) {
                try? journal.bumpTrust(Trust.key(category, renamedOnly ? "rename" : "move"), keep: -1, undo: 1)
            }
            try? journal.record(JournalEntry(id: Executor.newId(), planId: nil, time: Date(), op: "corrected",
                                             from: p.path, to: now, actor: "you", category: p.category, undone: false))
            journal.setPlacementState(p.actionId, "corrected", path: now)
            found.append(c)
        }
        return found
    }

    /// Where the person keeps putting this kind of file, once they've done it `learnAfter` times.
    /// Same source beats same category. The folder must still exist.
    public func learnedHome(category: Category, domain: String?) -> (folder: String, count: Int)? {
        let moves = journal.corrections().filter {
            $0.category == category.rawValue &&
            URL(fileURLWithPath: $0.neatlyPath).deletingLastPathComponent().path != URL(fileURLWithPath: $0.userPath).deletingLastPathComponent().path
        }
        let bySource = domain.map { d in moves.filter { $0.domain == d } }.flatMap { $0.count >= Self.learnAfter ? $0 : nil }
        // Topical kinds (school, work, personal…) span many folders: "school → Math" would be wrong for
        // most school files. For those, only a shared source is specific enough to learn from.
        let topical: Set<Category> = [.school, .work, .personal, .other, .code, .photos, .videos]
        guard let pool = bySource ?? (topical.contains(category) ? nil : moves) else { return nil }
        let byFolder = Dictionary(grouping: pool) { URL(fileURLWithPath: $0.userPath).deletingLastPathComponent().path }
        guard let best = byFolder.max(by: { $0.value.count < $1.value.count }), best.value.count >= Self.learnAfter,
              FileManager.default.fileExists(atPath: best.key) else { return nil }
        return (best.key, best.value.count)
    }

    public struct Suggestion: Codable, Sendable {
        public var id: String
        public var description: String
        public var sourceContains: String
        public var toFolder: String
        public var basedOn: Int
    }

    /// Rules worth adding: files from one source that the person moved to the same folder 2+ times.
    public func suggestions(existing rules: [Rule]) -> [Suggestion] {
        let moved = journal.corrections().filter { $0.domain != nil && !Tokens.isCarrier($0.domain!) && !Tokens.isCarrier(Tokens.service($0.domain!)) }
        let groups = Dictionary(grouping: moved) { "\($0.domain!)→\(URL(fileURLWithPath: $0.userPath).deletingLastPathComponent().path)" }
        return groups.compactMap { key, cs in
            guard cs.count >= Self.learnAfter, !journal.isDismissed(key) else { return nil }
            let domain = cs[0].domain!, folder = URL(fileURLWithPath: cs[0].userPath).deletingLastPathComponent().path
            guard FileManager.default.fileExists(atPath: folder),
                  !rules.contains(where: { $0.sourceContains == domain }) else { return nil }
            let site = domain.split(separator: ".").suffix(2).joined(separator: ".")   // "cdn.figma.com" → "figma.com"
            return Suggestion(id: key, description: "Files from \(site) go to \(URL(fileURLWithPath: folder).lastPathComponent)",
                              sourceContains: domain, toFolder: folder, basedOn: cs.count)
        }.sorted { $0.basedOn > $1.basedOn }
    }
}
