import Foundation

public enum TimeBucket: String, Codable, Sendable { case month, year }

/// A topic Neatly can read straight from a name or text (e.g. course codes for students).
public struct TopicPattern: Codable, Sendable, Equatable {
    public var regex: String       // first capture groups are joined with a space
    public var category: Category? // only for files of this category (nil = any)
}

/// Opinionated defaults, shipped as data. Everything here is a default the person (or an agent)
/// can override with settings, plan options or rules. Pick with `set --preset <name>`.
public struct Preset: Codable, Sendable, Equatable {
    public var name: String
    public var summary: String
    /// Used when settings.style is `auto`.
    public var style: FolderStyle
    /// High-volume, low-meaning files that get a home even alone. Template tokens:
    /// {origin} (the watched folder the file is in), {downloads}, {documents}, {pictures}, {movies}.
    public var alwaysHome: [Category: String]
    /// Categories that get time folders, and when.
    public var timeBuckets: [Category: TimeBucket]
    public var bucketAlways: Set<Category>
    /// Other bucketed categories get time folders once their folder holds this many files.
    public var bucketOver: Int
    public var topicPatterns: [TopicPattern]
    /// Put exact duplicates (same bytes as a file next to them) into {downloads}/Duplicates.
    public var parkDuplicates: Bool
    /// Put archives that were already unzipped next to their folder into {downloads}/Archives.
    public var parkExtractedArchives: Bool
    /// Documents worth keeping that have no home yet leave Downloads/Desktop for the top of Documents,
    /// unless that kind of file already lives in Downloads (then it stays, as the person does).
    public var keepers: Set<Category> = Preset.documentKeepers
    /// Folders this preset suggests watching (the person's own list in Settings always wins).
    public var watch: [String]? = nil
    /// Minutes a new file rests in each watched folder before Neatly touches it. The Desktop is a
    /// workspace, so things there get longer. Folders not listed use the person's "Wait before tidying".
    public var restMinutes: [String: Double]? = nil

    public static let defaultWatch = ["{downloads}", "{desktop}"]
    public static let defaultRest: [String: Double] = ["{desktop}": 60]
    public var suggestedWatch: [String] { watch ?? Self.defaultWatch }
    public var rest: [String: Double] { restMinutes ?? Self.defaultRest }

    public static let documentKeepers: Set<Category> = [.invoices, .receipts, .taxes, .finance, .travel, .work, .school, .health, .home, .personal]

    static let courseCode = TopicPattern(regex: #"(?i)\b([A-Z]{2,5})[ _-]?(\d{2,4}[A-Z]?)\b"#, category: nil)   // months, FY, COVID… are skipped in topic(for:)

    public static let builtIn: [Preset] = [
        Preset(name: "default", summary: "Screenshots by month, installers and duplicates parked, money by year when it grows, mirror your folders.",
               style: .auto,
               alwaysHome: [.screenshots: "{origin}/Screenshots", .installers: "{downloads}/Installers"],
               timeBuckets: [.screenshots: .month, .invoices: .year, .receipts: .year, .taxes: .year, .finance: .year, .photos: .year],
               bucketAlways: [.screenshots], bucketOver: 25, topicPatterns: [],
               parkDuplicates: true, parkExtractedArchives: true),
        Preset(name: "student", summary: "Default, plus school files grouped by course code (CS 161, MATH 221).",
               style: .nested,
               alwaysHome: [.screenshots: "{origin}/Screenshots", .installers: "{downloads}/Installers"],
               timeBuckets: [.screenshots: .month, .receipts: .year, .taxes: .year, .finance: .year],
               bucketAlways: [.screenshots], bucketOver: 25,
               topicPatterns: [courseCode],
               parkDuplicates: true, parkExtractedArchives: true),
        Preset(name: "professional", summary: "Default, plus work grouped by client or service, and all money by year.",
               style: .nested,
               alwaysHome: [.screenshots: "{origin}/Screenshots", .installers: "{downloads}/Installers"],
               timeBuckets: [.screenshots: .month, .invoices: .year, .receipts: .year, .taxes: .year, .finance: .year],
               bucketAlways: [.screenshots, .invoices, .receipts], bucketOver: 25, topicPatterns: [],
               parkDuplicates: true, parkExtractedArchives: true),
        Preset(name: "minimal", summary: "Better names only. No folders.",
               style: .flat, alwaysHome: [:], timeBuckets: [:], bucketAlways: [], bucketOver: .max,
               topicPatterns: [], parkDuplicates: false, parkExtractedArchives: false, keepers: []),
    ]

    /// The person's own presets (and edited built-ins) live as JSON files here. Set by Engine.
    nonisolated(unsafe) public static var userDir: URL?

    /// Built-ins, with the person's edits applied, then their own presets.
    public static func all(dir: URL? = userDir) -> [Preset] {
        let mine = PresetStore.loadAll(dir: dir)
        return builtIn.map { b in mine.first { $0.name == b.name } ?? b } + mine.filter { m in !builtIn.contains { $0.name == m.name } }
    }

    public static func named(_ name: String, dir: URL? = userDir) -> Preset { all(dir: dir).first { $0.name == name } ?? builtIn[0] }
    public static func isBuiltIn(_ name: String) -> Bool { builtIn.contains { $0.name == name } }
    public static func isEdited(_ name: String, dir: URL? = userDir) -> Bool { isBuiltIn(name) && PresetStore.loadAll(dir: dir).contains { $0.name == name } }

    public func topic(for card: FileCard, category: Category) -> String? {
        let hay = card.stem + " " + (card.textSnippet?.prefix(300) ?? "")
        for p in topicPatterns where p.category == nil || p.category == category {
            guard Rule.safePattern(p.regex) == nil, let re = try? NSRegularExpression(pattern: p.regex),
                  let m = re.firstMatch(in: hay, range: NSRange(hay.startIndex..., in: hay)) else { continue }
            let parts = (1..<m.numberOfRanges).compactMap { Range(m.range(at: $0), in: hay).map { String(hay[$0]) } }
            guard !parts.isEmpty else { continue }
            if p.regex == Self.courseCode.regex, Vocabulary.notCourseWords.contains(parts[0].uppercased()) { continue }   // "Dec 2026"
            return parts.joined(separator: " ").uppercased()
        }
        return nil
    }

    public static func bucketName(_ b: TimeBucket, date: Date) -> String {
        DateFormatter.neatly(b == .month ? "yyyy-MM" : "yyyy").string(from: date)
    }

    /// "2025" or "2025-03": a time folder, not a topic.
    public static func isTimeFolder(_ name: String) -> Bool {
        name.range(of: #"^\d{4}(-\d{2})?$"#, options: .regularExpression) != nil
    }

    /// If the person already splits this folder by time, follow their pattern.
    public static func existingBucket(in folder: String) -> TimeBucket? {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: folder)) ?? []
        if names.contains(where: { $0.range(of: #"^\d{4}-\d{2}$"#, options: .regularExpression) != nil }) { return .month }
        if names.contains(where: { $0.range(of: #"^\d{4}$"#, options: .regularExpression) != nil }) { return .year }
        return nil
    }
}


/// Presets as files: anyone can read, edit, share and import them. A built-in with a file of the same
/// name is "edited"; deleting the file (reset) brings the original back.
public enum PresetStore {
    static func url(_ name: String, dir: URL?) -> URL? { dir?.appendingPathComponent(slug(name) + ".json") }
    static func slug(_ s: String) -> String { s.lowercased().replacingOccurrences(of: #"[^a-z0-9]+"#, with: "-", options: .regularExpression).trimmingCharacters(in: CharacterSet(charactersIn: "-")) }

    public static func loadAll(dir: URL? = Preset.userDir) -> [Preset] {
        guard let dir else { return [] }
        return ((try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)) ?? [])
            .filter { $0.pathExtension == "json" }
            .compactMap { try? decode(Data(contentsOf: $0)) }
            .sorted { $0.name < $1.name }
    }

    public static func decode(_ data: Data) throws -> Preset {
        let p = try JSONDecoder().decode(Preset.self, from: data)
        for t in p.topicPatterns {   // refuse broken or runaway patterns up front
            if let why = Rule.safePattern(t.regex) { throw NeatlyError.badArgument("topic pattern \(t.regex): \(why)") }
        }
        guard !slug(p.name).isEmpty else { throw NeatlyError.badArgument("preset name") }
        return p
    }

    public static func encode(_ p: Preset) throws -> Data {
        let e = JSONEncoder(); e.outputFormatting = [.prettyPrinted, .sortedKeys]
        return try e.encode(p)
    }

    @discardableResult
    public static func save(_ p: Preset, dir: URL? = Preset.userDir) throws -> URL {
        guard let dir, let url = url(p.name, dir: dir) else { throw NeatlyError.badArgument("no preset folder") }
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try encode(p).write(to: url, options: .atomic)
        return url
    }

    /// Import from a file anywhere. An existing preset of the same name is replaced (it's a file: re-import to undo).
    public static func importFile(_ from: URL, dir: URL? = Preset.userDir) throws -> Preset {
        let p = try decode(Data(contentsOf: from))
        try save(p, dir: dir)
        return p
    }

    public static func export(_ name: String, to: URL, dir: URL? = Preset.userDir) throws {
        try encode(Preset.named(name, dir: dir)).write(to: to, options: .atomic)
    }

    /// Edited built-in → original again. Own preset → removed.
    public static func reset(_ name: String, dir: URL? = Preset.userDir) throws {
        guard let url = url(name, dir: dir), FileManager.default.fileExists(atPath: url.path) else { return }
        try FileManager.default.removeItem(at: url)
    }

    /// Where to edit a preset by hand: writes the current version to its file if there isn't one yet.
    public static func editableFile(_ name: String, dir: URL? = Preset.userDir) throws -> URL {
        if let url = url(name, dir: dir), FileManager.default.fileExists(atPath: url.path) { return url }
        return try save(Preset.named(name, dir: dir), dir: dir)
    }
}
