import Foundation

/// How bold Neatly is. Maps to a confidence threshold; per-kind trust shifts it (see Trust.swift).
public enum TrustLevel: String, Codable, Sendable, CaseIterable {
    /// `ask`: nothing moves by itself, ever ("Ask me first").
    case ask, careful, balanced, bold
    public var baseThreshold: Double {
        switch self { case .ask: 1; case .careful: 0.85; case .balanced: 0.7; case .bold: 0.55 }
    }
}

/// How much hierarchy Neatly builds. Any agent can override per plan.
public enum FolderStyle: String, Codable, Sendable, CaseIterable {
    /// Mirror the person: if they keep things flat, stay flat; if they nest, nest.
    case auto
    /// Never make or use subfolders: rename in place (or dump into `into`).
    case flat
    /// Group whenever a cluster forms, up to `maxDepth`.
    case nested
}

/// Per-plan overrides. Anything nil falls back to Settings.
public struct PlanOptions: Codable, Sendable, Equatable {
    public var style: FolderStyle?
    public var maxDepth: Int?
    public var groupThreshold: Int?
    /// Put every file into this one folder (still renamed if the name is bad). "~/…", absolute, or relative to Documents.
    public var into: String?
    /// false = keep names exactly as they are.
    public var rename: Bool?
    /// false = cluster only the files given, ignoring loose files already next to them.
    public var siblings: Bool?
    public init(style: FolderStyle? = nil, maxDepth: Int? = nil, groupThreshold: Int? = nil, into: String? = nil, rename: Bool? = nil, siblings: Bool? = nil) {
        self.style = style; self.maxDepth = maxDepth; self.groupThreshold = groupThreshold; self.into = into; self.rename = rename; self.siblings = siblings
    }
}

/// Everything configurable. Persisted at `<home>/settings.json`.
/// Every directory is overridable so tests and agents can run Neatly against a sandbox.
public struct Settings: Codable, Sendable, Equatable {
    public var watchRoots: [String]
    public var documentsDir: String
    public var downloadsDir: String
    public var desktopDir: String
    public var picturesDir: String
    public var moviesDir: String
    public var musicDir: String
    /// Seconds a new file must rest before Neatly touches it.
    public var graceSeconds: Double
    public var trust: TrustLevel
    /// Files that must share a topic before Neatly makes a folder for them.
    public var groupThreshold: Int
    public var paused: Bool
    /// "auto": Foundation Models when available, else heuristic. "heuristic": never call a model.
    public var brain: String
    /// How much hierarchy to build. See `FolderStyle`.
    public var style: FolderStyle
    /// Deepest folder Neatly may create or file into, counted from a root like ~/Documents.
    public var maxDepth: Int
    /// Steady mode: while idle, take one older loose file at a time from the watched folders,
    /// do it if sure, else add it to the pending suggestions.
    public var steady: Bool
    /// Every this many hours the watcher takes a full look at the watched folders (new rules and earned
    /// trust apply to files it passed over before). 0 = never. The person picks it in Settings.
    public var lookHours: Double
    /// Full looks wait until the Mac is plugged in (new files are still sorted on battery).
    public var lookOnlyCharging: Bool
    /// The watcher only tidies files added after this (set the first time it runs).
    public var watchSince: Date?
    /// Built-in defaults bundle: default | student | professional | minimal (see Presets.swift).
    public var preset: String
    /// Old files too: files from before Neatly arrived are done when sure (not only suggested), loose files at the top of
    /// Documents get their turn, and pictures, videos and archives with no home go to a folder for their kind (`Leftovers`).
    /// Off on a new Mac: someone's old files are theirs until they say so.
    public var sortOld: Bool = false
    /// The person's "when a folder fills up" rules (none by default). See `WhenFull`.
    public var whenFull: [WhenFull] = []

    public static func defaults(home: URL = FileManager.default.homeDirectoryForCurrentUser) -> Settings {
        func p(_ s: String) -> String { home.appendingPathComponent(s).path }
        return Settings(
            watchRoots: [p("Downloads"), p("Desktop")],
            documentsDir: p("Documents"), downloadsDir: p("Downloads"), desktopDir: p("Desktop"),
            picturesDir: p("Pictures"), moviesDir: p("Movies"), musicDir: p("Music"),
            graceSeconds: 300, trust: .balanced, groupThreshold: 3, paused: false, brain: "auto",
            style: .auto, maxDepth: 2, steady: true, lookHours: 3, lookOnlyCharging: false, watchSince: nil, preset: "default")
    }

    /// Directories Neatly may move files into or out of. Nothing outside these is ever touched.
    public var allowedRoots: [String] {
        Array(Set(watchRoots + [documentsDir, downloadsDir, desktopDir, picturesDir, moviesDir, musicDir]))
    }
}

/// "When Downloads has more than 20 new files, sort them": the person's own trigger, off until they add one.
/// New files = loose files added to the folder since Neatly started watching. When more than `over` of them
/// match (any file, a kind, or extensions), the watcher sorts them all at once: every planned move and
/// rename is done, sure or not, because the person asked for it (each is journaled and undoable; items
/// they unchecked before are skipped, and it never earns trust). It fires again only when new files arrive.
public struct WhenFull: Codable, Sendable, Equatable, Identifiable {
    public var id: String
    public var folder: String
    public var over: Int
    public var kind: FileKind?
    public var extensions: [String]?
    public var enabled: Bool
    public init(id: String = String(UUID().uuidString.prefix(8)).lowercased(), folder: String, over: Int, kind: FileKind? = nil, extensions: [String]? = nil, enabled: Bool = true) {
        self.id = id; self.folder = folder; self.over = over; self.kind = kind; self.extensions = extensions; self.enabled = enabled
    }

    public func matches(_ url: URL) -> Bool {
        let ext = url.pathExtension.lowercased()
        if let exts = extensions?.map({ $0.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: ".")) }), !exts.isEmpty, !exts.contains(ext) { return false }
        if let k = kind, FileInspector.kind(forExtension: ext) != k { return false }
        return true
    }

    /// "Downloads · more than 20 PDFs" in plain words.
    public var sentence: String {
        let names: [FileKind: String] = [.audio: "audio files", .code: "code files", .other: "other files"]
        var what = "files"
        if let k = kind { what = names[k] ?? k.rawValue + "s" }
        if let e = extensions, !e.isEmpty { what = e.map { "." + $0 }.joined(separator: "/") + " files" }
        return "When \(URL(fileURLWithPath: folder).lastPathComponent) has more than \(over) new \(what), sort them"
    }
}

/// Where Neatly keeps its state. `NEATLY_HOME` overrides (tests, sandboxes).
public struct AppPaths: Sendable {
    public let home: URL
    public init(home: URL? = nil) {
        if let home { self.home = home }
        else if let env = ProcessInfo.processInfo.environment["NEATLY_HOME"], !env.isEmpty {
            self.home = URL(fileURLWithPath: env)
        } else {
            self.home = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
                .appendingPathComponent("Neatly")
        }
        try? FileManager.default.createDirectory(at: self.home, withIntermediateDirectories: true)
        try? FileManager.default.createDirectory(at: plansDir, withIntermediateDirectories: true)
    }
    public var settings: URL { home.appendingPathComponent("settings.json") }
    public var rules: URL { home.appendingPathComponent("rules.json") }
    public var journal: URL { home.appendingPathComponent("journal.sqlite") }
    public var plansDir: URL { home.appendingPathComponent("plans") }
}

public final class SettingsStore: @unchecked Sendable {
    private let url: URL
    private let lock = NSLock()
    public init(url: URL) { self.url = url }

    public func load() -> Settings {
        lock.lock(); defer { lock.unlock() }
        guard let data = try? Data(contentsOf: url) else { return .defaults() }
        // Merge onto defaults so new fields never break an old settings file.
        let base = (try? JSONSerialization.jsonObject(with: JSONEncoder().encode(Settings.defaults()))) as? [String: Any] ?? [:]
        let saved = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] ?? [:]
        func decode(_ o: [String: Any]) -> Settings? {
            (try? JSONSerialization.data(withJSONObject: o)).flatMap { try? JSONDecoder().decode(Settings.self, from: $0) }
        }
        if let s = decode(base.merging(saved) { _, new in new }) { return s }
        // One bad field (a hand edit, another format) must not throw away the rest, or every folder falls
        // back to the real home: keep each saved field that still decodes.
        var keep = base
        for (k, v) in saved.sorted(by: { $0.key < $1.key }) {
            var t = keep; t[k] = v
            if decode(t) != nil { keep = t }
        }
        return decode(keep) ?? .defaults()
    }

    public func save(_ s: Settings) throws {
        lock.lock(); defer { lock.unlock() }
        let e = JSONEncoder(); e.outputFormatting = [.prettyPrinted, .sortedKeys]
        try e.encode(s).write(to: url, options: .atomic)
    }
}

extension Settings {
    /// "{downloads}" → the Downloads path, etc.
    public func path(forToken t: String) -> String {
        t.replacingOccurrences(of: "{downloads}", with: downloadsDir).replacingOccurrences(of: "{desktop}", with: desktopDir)
            .replacingOccurrences(of: "{documents}", with: documentsDir).replacingOccurrences(of: "{pictures}", with: picturesDir)
            .replacingOccurrences(of: "{movies}", with: moviesDir).replacingOccurrences(of: "{music}", with: musicDir)
    }

    /// Seconds a file rests in this watched folder: the preset's time for it, never less than the person's own wait.
    public func restSeconds(for root: String, preset: Preset) -> Double {
        let r = canonical(root)
        let minutes = preset.rest.first { canonical(path(forToken: $0.key)) == r }?.value
        return max(graceSeconds, (minutes ?? 0) * 60)
    }

    /// Can this folder be watched? Inside the home folder, not the home folder itself, not Library or a hidden folder.
    public static func watchRefusal(_ path: String) -> String? {
        let home = canonical(FileManager.default.homeDirectoryForCurrentUser.path)
        let p = canonical(expand(path))
        var d: ObjCBool = false
        guard FileManager.default.fileExists(atPath: p, isDirectory: &d), d.boolValue else { return "not a folder" }
        guard p.hasPrefix(home + "/") else { return "only folders inside your home folder" }
        let rel = p.dropFirst(home.count + 1)
        if rel.split(separator: "/").contains(where: { $0.hasPrefix(".") }) { return "hidden folder" }
        if rel.hasPrefix("Library") || rel.hasPrefix("Applications") { return "system folder" }
        return nil
    }
}
