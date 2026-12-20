import Foundation
import CryptoKit

/// Read-only views for people and agents: what's taking space, where things are, folder trees.
/// No model calls here; everything is deterministic and cheap.
public enum Insights {
    public struct SpaceReport: Codable, Sendable {
        public var path: String
        public var totalBytes: Int64
        public var files: Int
        public var byKind: [String: Int64]
        public var reclaimable: [Bucket]
        /// Biggest folders directly inside, so a person (or agent) can drill down.
        public var folders: [Entry] = []
        public struct Bucket: Codable, Sendable {
            public var name: String          // "installers" | "large" | "untouched" | "duplicates"
            public var bytes: Int64
            public var count: Int
            public var top: [Entry]          // biggest few, so agents need not list everything
        }
        public struct Entry: Codable, Sendable {
            public var path: String; public var bytes: Int64
            /// Why it can probably go ("Conductor is installed", "newer: Conductor_0.95.0…", "unzipped: Project").
            public var note: String? = nil
            public init(path: String, bytes: Int64, note: String? = nil) { self.path = path; self.bytes = bytes; self.note = note }
        }
    }

    public static func space(_ root: String, policy: SafetyPolicy, topN: Int = 8, maxFiles: Int = 600_000) -> SpaceReport {
        let fm = FileManager.default
        let keys: [URLResourceKey] = [.fileSizeKey, .isRegularFileKey, .contentAccessDateKey, .isPackageKey]
        var total: Int64 = 0, count = 0
        var byKind: [String: Int64] = [:]
        var installers: [SpaceReport.Entry] = [], large: [SpaceReport.Entry] = [], untouched: [SpaceReport.Entry] = []
        var bySize: [Int64: [URL]] = [:]
        var folderBytes: [String: Int64] = [:]
        let rootURL = URL(fileURLWithPath: root).standardizedFileURL
        let rootDepth = rootURL.pathComponents.count
        let ninetyDays = Date().addingTimeInterval(-90 * 86_400)
        let e = fm.enumerator(at: URL(fileURLWithPath: root), includingPropertiesForKeys: keys, options: [.skipsHiddenFiles, .skipsPackageDescendants])
        var stop = false
        while !stop, count < maxFiles {
            // Free each file's temporary objects right away: without this a home-folder scan holds
            // millions of them and grew to 12 GB.
            autoreleasepool {
                guard let url = e?.nextObject() as? URL else { stop = true; return }
                visit(url)
            }
        }
        func visit(_ url: URL) {
            guard let v = try? url.resourceValues(forKeys: Set(keys)), v.isRegularFile == true || v.isPackage == true else { return }
            // Space counts everything (node_modules and build folders take real space) except ~/Library,
            // which macOS guards with privacy prompts and Neatly never touches.
            if url.lastPathComponent == "Library" && url.deletingLastPathComponent().path == FileManager.default.homeDirectoryForCurrentUser.path { e?.skipDescendants(); return }
            let size = Int64(v.fileSize ?? 0)
            total += size; count += 1
            let comps = url.standardizedFileURL.pathComponents
            if comps.count > rootDepth + 1 { folderBytes[rootURL.appendingPathComponent(comps[rootDepth]).path, default: 0] += size }
            let kind = FileInspector.kind(forExtension: url.pathExtension.lowercased())
            byKind[kind.rawValue, default: 0] += size
            let entry = SpaceReport.Entry(path: url.path, bytes: size)
            if kind == .installer { installers.append(entry) }
            if size >= 500_000_000 { large.append(entry) }
            if let a = v.contentAccessDate, a < ninetyDays, size >= 10_000_000 { untouched.append(entry) }
            if size >= 1_000_000 { bySize[size, default: []].append(url) }
        }
        // Duplicates: same size, then same SHA-256. The older copy is the original.
        var dupes: [SpaceReport.Entry] = []
        for (size, urls) in bySize where urls.count > 1 {
            var seen: [String: URL] = [:]
            let ordered = urls.sorted { ((try? $0.resourceValues(forKeys: [.creationDateKey]).creationDate) ?? .distantPast) < ((try? $1.resourceValues(forKeys: [.creationDateKey]).creationDate) ?? .distantPast) }
            for u in ordered {
                guard let h = autoreleasepool(invoking: { sha256(u) }) else { continue }
                if let o = seen[h] { dupes.append(.init(path: u.path, bytes: size, note: "copy of \(o.lastPathComponent)")) } else { seen[h] = u }
            }
        }
        // Installers: already installed, or an older version of one that's also here.
        let apps = installedApps()
        var installed: [SpaceReport.Entry] = [], olderInstallers: [SpaceReport.Entry] = []
        let byApp = Dictionary(grouping: installers) { appKey(URL(fileURLWithPath: $0.path).lastPathComponent) }
        for (_, list) in byApp {
            let newestFirst = list.sorted { versionOf($0.path).lexicographicallyPrecedes(versionOf($1.path)) == false }
            for (i, e) in newestFirst.enumerated() {
                if i > 0, list.count > 1 { olderInstallers.append(.init(path: e.path, bytes: e.bytes, note: "newer here: \(URL(fileURLWithPath: newestFirst[0].path).lastPathComponent)")) }
                else if let app = apps[appName(URL(fileURLWithPath: e.path).lastPathComponent)] {
                    installed.append(.init(path: e.path, bytes: e.bytes, note: "\(app) is installed"))
                }
            }
        }
        let flagged = Set((installed + olderInstallers).map(\.path))
        installers = installers.filter { !flagged.contains($0.path) }
        // Zips already unzipped: a folder with the same name sits next to it.
        var unzipped: [SpaceReport.Entry] = []
        for (dir, size) in zipCandidates(rootURL) {
            unzipped.append(.init(path: dir.path, bytes: size, note: "unzipped: \(dir.deletingPathExtension().lastPathComponent)"))
        }
        func bucket(_ name: String, _ list: [SpaceReport.Entry]) -> SpaceReport.Bucket {
            let sorted = list.sorted { $0.bytes > $1.bytes }
            return .init(name: name, bytes: list.reduce(0) { $0 + $1.bytes }, count: list.count, top: Array(sorted.prefix(topN)))
        }
        return SpaceReport(path: root, totalBytes: total, files: count, byKind: byKind,
                           reclaimable: [bucket("installed", installed), bucket("olderInstallers", olderInstallers), bucket("duplicates", dupes),
                                         bucket("unzipped", unzipped), bucket("installers", installers), bucket("large", large), bucket("untouched", untouched)]
                            .filter { $0.count > 0 },
                           folders: folderBytes.map { SpaceReport.Entry(path: $0.key, bytes: $0.value) }.sorted { $0.bytes > $1.bytes }.prefix(12).map { $0 })
    }

    /// "Conductor_0.95.0_aarch64.dmg" → "conductor"; "HackerRank-latest-arm64.dmg" → "hackerrank".
    static func appKey(_ name: String) -> String {
        let stem = (name as NSString).deletingPathExtension.lowercased()
        return String(stem.split(whereSeparator: { !$0.isLetter }).first ?? Substring(stem))
    }
    static func versionOf(_ path: String) -> [Int] {
        let name = URL(fileURLWithPath: path).lastPathComponent
        guard let r = name.range(of: #"\d+(\.\d+)+"#, options: .regularExpression) else { return [] }
        return name[r].split(separator: ".").compactMap { Int($0) }
    }
    /// The app an installer is for, letters only: "Google-Chrome.dmg" / "GoogleChrome.dmg" → "googlechrome",
    /// "Notion-4.2.1-arm64.dmg" → "notion" (words up to the first version number or arch).
    static func appName(_ name: String) -> String {
        let stem = (name as NSString).deletingPathExtension.lowercased()
        var words: [String] = []
        for w in stem.split(whereSeparator: { !$0.isLetter && !$0.isNumber }) {
            if w.first!.isNumber || ["arm", "aarch", "x", "universal", "mac", "macos", "osx", "darwin", "latest", "setup", "installer", "intel", "apple", "silicon"].contains(w.lowercased()) { break }
            words.append(String(w.filter(\.isLetter)))
        }
        return words.joined()
    }
    /// Installed apps by their whole name, letters only ("notioncalendar" → "Notion Calendar"), so
    /// Notion Calendar never vouches for a Notion installer. A one-word app is also its own key.
    static func installedApps(in dirs: [String] = ["/Applications", FileManager.default.homeDirectoryForCurrentUser.path + "/Applications"]) -> [String: String] {
        var out: [String: String] = [:]
        for dir in dirs {
            for n in (try? FileManager.default.contentsOfDirectory(atPath: dir)) ?? [] where n.hasSuffix(".app") {
                let name = String(n.dropLast(4))
                out[name.lowercased().filter(\.isLetter)] = name
            }
        }
        return out
    }
    /// Zips directly in `root` with a same-named folder beside them.
    static func zipCandidates(_ root: URL) -> [(URL, Int64)] {
        let fm = FileManager.default
        return ((try? fm.contentsOfDirectory(at: root, includingPropertiesForKeys: [.fileSizeKey], options: [.skipsHiddenFiles])) ?? []).compactMap { u in
            guard u.pathExtension.lowercased() == "zip" else { return nil }
            var d: ObjCBool = false
            guard fm.fileExists(atPath: u.deletingPathExtension().path, isDirectory: &d), d.boolValue else { return nil }
            return (u, Int64((try? u.resourceValues(forKeys: [.fileSizeKey]))?.fileSize ?? 0))
        }
    }

    static func sha256(_ url: URL) -> String? {
        guard let h = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? h.close() }
        var hasher = SHA256()
        // Free each 1 MB chunk as we go (a 5 GB video otherwise sits in memory whole).
        var more = true
        while more { autoreleasepool { if let c = try? h.read(upToCount: 1 << 20), !c.isEmpty { hasher.update(data: c) } else { more = false } } }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    public struct TreeNode: Codable, Sendable {
        public var name: String
        public var files: Int
        public var folders: [TreeNode]?
        public var sample: [String]?     // a few file names, so agents see what lives here
    }

    public static func tree(_ path: String, depth: Int, sample: Int = 3) -> TreeNode {
        let fm = FileManager.default
        let url = URL(fileURLWithPath: path)
        let items = (try? fm.contentsOfDirectory(at: url, includingPropertiesForKeys: [.isDirectoryKey, .isPackageKey], options: [.skipsHiddenFiles])) ?? []
        var files: [String] = [], dirs: [URL] = []
        for i in items {
            let v = try? i.resourceValues(forKeys: [.isDirectoryKey, .isPackageKey])
            if v?.isDirectory == true && v?.isPackage != true { dirs.append(i) } else { files.append(i.lastPathComponent) }
        }
        let children = depth > 0 ? dirs.sorted { $0.path < $1.path }
            .filter { !FolderMap.skipFolderNames.contains($0.lastPathComponent) }
            .map { tree($0.path, depth: depth - 1, sample: sample) } : nil
        return TreeNode(name: url.lastPathComponent, files: files.count,
                        folders: children?.isEmpty == true ? nil : children,
                        sample: files.isEmpty ? nil : Array(files.sorted().prefix(sample)))
    }

    /// Spotlight search (names and contents), limited to allowed folders.
    public static func search(_ query: String, in folders: [String], limit: Int = 20, byName: Bool = false) -> [String] {
        var out: [String] = []
        // A query starting with "-" would be read by mdfind as an option.
        let query = String(query.drop(while: { $0 == "-" })).trimmingCharacters(in: .whitespaces)
        guard !query.isEmpty, limit > 0 else { return [] }
        for folder in folders where out.count < limit {
            let p = Process()
            p.executableURL = URL(fileURLWithPath: "/usr/bin/mdfind")
            p.arguments = byName ? ["-onlyin", folder, "-name", query] : ["-onlyin", folder, query]
            let pipe = Pipe(); p.standardOutput = pipe; p.standardError = Pipe()
            do { try p.run() } catch { continue }
            let data = pipe.fileHandleForReading.readDataToEndOfFile()
            p.waitUntilExit()
            out += String(decoding: data, as: UTF8.self).split(separator: "\n").map(String.init)
        }
        return Array(out.prefix(limit))
    }
}
