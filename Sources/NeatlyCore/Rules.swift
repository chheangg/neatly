import Foundation

/// A deterministic instruction, usually written once by an agent or by "Always do this".
/// Rules run before the model, so a matching rule costs no model call and no tokens.
/// All non-nil conditions must match (AND). Case-insensitive.
public struct Rule: Codable, Sendable, Equatable, Identifiable {
    public var id: String
    public var description: String           // plain sentence shown to people
    public var sourceContains: String?       // matched against the download URL
    public var nameMatches: String?          // regex on the file name (with extension)
    public var extensions: [String]?         // e.g. ["pdf"]
    public var textContains: [String]?       // any of these words appear in the text snippet
    public var kind: FileKind?
    /// Files already inside this folder (directly or deeper). Absolute or "~/…". "Everything in Documents/photo …"
    public var fromFolder: String?
    /// Destination folder. Absolute, "~/…", or relative to the documents folder.
    public var toFolder: String?
    /// Rename template. Tokens: {stem} {ext} {date} (yyyy-MM-dd) {month} (yyyy-MM) {domain}
    public var renameTo: String?
    public var enabled: Bool
    public var createdBy: String
    public var created: Date

    /// Why a regex the person or an agent wrote can't be used, or nil. Too long, broken, or a nested
    /// repeat like (a+)+ that can take forever on one file name (and would hang every plan and the watcher).
    public static func safePattern(_ r: String) -> String? {
        if r.count > 200 { return "longer than 200 characters" }
        if (try? NSRegularExpression(pattern: r)) == nil { return "not a valid regex" }
        // A group that repeats something, itself repeated: (a+)+, (\w*)*, (x|y+){2,}
        if r.range(of: #"\((?:[^()\\]|\\.)*(?:[+*]|\{\d+,\d*\})(?:[^()\\]|\\.)*\)(?:[+*]|\{\d+,\d*\})"#, options: .regularExpression) != nil {
            return "repeats a repeat, like (a+)+, which can hang"
        }
        if r.range(of: #"\\\d+"#, options: .regularExpression) != nil { return "uses a backreference" }
        return nil
    }

    public func matches(_ card: FileCard) -> Bool {
        guard enabled else { return false }
        if sourceContains == nil, nameMatches == nil, extensions == nil, textContains == nil, kind == nil, fromFolder == nil { return false }
        if let from = fromFolder.map({ canonical(NeatlyCore.expand($0)) }), !canonical(card.path).hasPrefix(from + "/") { return false }
        if let s = sourceContains?.lowercased(), !(card.sourceURL?.lowercased().contains(s) ?? false) { return false }
        if let r = nameMatches, Self.safePattern(r) != nil || card.name.range(of: r, options: [.regularExpression, .caseInsensitive]) == nil { return false }
        if let exts = extensions?.map({ $0.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: ".")) }), !exts.contains(card.ext) { return false }
        if let words = textContains, !words.isEmpty {
            let raw = (card.textSnippet ?? "") + " " + card.name
            let hay = raw.lowercased() + " " + Self.normalize(raw)   // "Global_Health" matches "global health"
            if !words.contains(where: { Self.mentions(hay, $0) }) { return false }
        }
        if let k = kind, k != card.kind { return false }
        return true
    }

    /// Does this text mention the word? Short words ("in", "cs", "ux") only as whole words: as a substring
    /// they'd match nearly everything ("in" is in "Finance" and "Installers").
    public static func mentions(_ hay: String, _ word: String) -> Bool {
        let w = word.lowercased(), n = normalize(word)
        if n.count >= 4 { return hay.contains(w) || hay.contains(n) }
        let spaced = " " + normalize(hay).replacingOccurrences(of: #"[^a-z0-9]+"#, with: " ", options: .regularExpression) + " "
        return spaced.contains(" " + n.trimmingCharacters(in: .whitespaces) + " ")
    }

    /// Lowercase, with _ - . collapsed to single spaces.
    public static func normalize(_ s: String) -> String {
        s.lowercased().replacingOccurrences(of: #"[_\-.\s]+"#, with: " ", options: .regularExpression)
    }

    public func renamed(_ card: FileCard) -> String? {
        guard let t = renameTo, !t.isEmpty else { return nil }
        let date = card.created ?? card.modified ?? Date()
        let day = DateFormatter.neatly("yyyy-MM-dd").string(from: date)
        let month = DateFormatter.neatly("yyyy-MM").string(from: date)
        let stem = t.replacingOccurrences(of: "{stem}", with: card.stem)
            .replacingOccurrences(of: "{date}", with: day)
            .replacingOccurrences(of: "{month}", with: month)
            .replacingOccurrences(of: "{domain}", with: card.sourceDomain ?? "")
            .replacingOccurrences(of: "{ext}", with: card.ext)
        let clean = NameQuality.sanitize(stem)
        return clean.isEmpty ? nil : clean
    }
}

extension DateFormatter {
    static func neatly(_ format: String) -> DateFormatter {
        let f = DateFormatter(); f.locale = Locale(identifier: "en_US_POSIX"); f.dateFormat = format; return f
    }
}

public final class RuleStore: @unchecked Sendable {
    private let url: URL
    private let lock = NSLock()
    public init(url: URL) { self.url = url }

    public func all() -> [Rule] {
        lock.lock(); defer { lock.unlock() }
        guard let d = try? Data(contentsOf: url) else { return [] }
        let dec = JSONDecoder(); dec.dateDecodingStrategy = .iso8601
        return (try? dec.decode([Rule].self, from: d)) ?? []
    }

    public func save(_ rules: [Rule]) throws {
        lock.lock(); defer { lock.unlock() }
        let e = JSONEncoder(); e.outputFormatting = [.prettyPrinted, .sortedKeys]; e.dateEncodingStrategy = .iso8601
        try e.encode(rules).write(to: url, options: .atomic)
    }

    public func add(_ rule: Rule) throws { var r = all(); r.append(rule); try save(r) }

    @discardableResult
    public func remove(id: String) throws -> Bool {
        var r = all(); let before = r.count
        r.removeAll { $0.id == id }
        try save(r)
        return r.count != before
    }

    public func firstMatch(_ card: FileCard) -> Rule? { all().first { $0.matches(card) } }
}
