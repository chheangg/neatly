import Foundation

/// Judgments keyed by path + size + modified time (a changed file is judged again), stored in the
/// journal's SQLite database. Least-recently-used entries and entries for vanished files are pruned
/// (see `Journal.pruneJudgments`, run by the watcher's upkeep). Rules are not cached: they run first.
public final class JudgmentCache: @unchecked Sendable {
    let journal: Journal
    public static let cap = 50_000

    public init(journal: Journal) { self.journal = journal }

    /// A judgment made after reading the file is stored apart from one made from the name alone, so
    /// reading it later (e.g. once an iCloud file is downloaded) gets a fresh, better judgment.
    static func key(_ c: FileCard) -> String { key(c.path, c.size, c.modified) + (c.textSnippet != nil || !c.labels.isEmpty ? "|r" : "") }
    static func key(_ path: String, _ size: Int64, _ modified: Date?) -> String {
        "\(path)|\(size)|\(Int(modified?.timeIntervalSince1970 ?? 0))"
    }

    public func get(_ c: FileCard) -> Judgment? { decode(journal.judgment(Self.key(c))) }

    /// Cheap lookup without building a FileCard (no content reading).
    public func get(_ url: URL) -> Judgment? {
        let path = canonical(url.path)
        let a = try? FileManager.default.attributesOfItem(atPath: path)
        let base = Self.key(path, (a?[.size] as? NSNumber)?.int64Value ?? 0, a?[.modificationDate] as? Date)
        return decode(journal.judgment(base + "|r")) ?? decode(journal.judgment(base))
    }

    public func put(_ c: FileCard, _ j: Judgment) {
        guard let data = try? JSONEncoder().encode(j) else { return }
        journal.putJudgment(Self.key(c), path: c.path, json: String(decoding: data, as: UTF8.self))
    }

    public func prune() { journal.pruneJudgments(keep: Self.cap) }
    public var count: Int { journal.judgmentCount() }

    func decode(_ s: String?) -> Judgment? { s.flatMap { try? JSONDecoder().decode(Judgment.self, from: Data($0.utf8)) } }
}
