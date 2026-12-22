import Foundation

public enum NeatlyError: Error, CustomStringConvertible, Sendable {
    case unsafe(String), notFound(String), badArgument(String), io(String), conflict(String)
    public var description: String {
        switch self {
        case .unsafe(let s): "unsafe: \(s)"
        case .notFound(let s): "not found: \(s)"
        case .badArgument(let s): "bad argument: \(s)"
        case .io(let s): "io: \(s)"
        case .conflict(let s): "conflict: \(s)"
        }
    }
}

/// The hard safety rules. Every file operation goes through `check` / `checkDestination`.
/// INVARIANTS (tests in SafetyTests): never delete, never overwrite, never leave allowed roots,
/// never touch bundles, packages, repos, partial downloads, iCloud placeholders or ignored files.
public struct SafetyPolicy: Sendable {
    public let allowedRoots: [String]
    public static let ignoreTag = "neatly-ignore"
    static let partialExtensions: Set<String> = ["crdownload", "download", "part", "partial", "tmp", "opdownload"]
    static let bundleExtensions: Set<String> = ["app", "bundle", "framework", "photoslibrary", "musiclibrary", "tvlibrary", "pkg", "xcodeproj", "xcworkspace", "playground", "rtfd", "pages", "numbers", "key"]
    static let projectMarkers = [".git", "package.json", "Package.swift", "Cargo.toml", "pyproject.toml", "go.mod", ".neatlyignore"]

    public init(allowedRoots: [String]) {
        self.allowedRoots = allowedRoots.map(canonical)
    }

    /// Why this file must not be touched, or nil if it is fair game.
    public func refusal(for url: URL) -> String? {
        let path = canonical(url.path)
        let fm = FileManager.default
        var isDir: ObjCBool = false
        guard fm.fileExists(atPath: path, isDirectory: &isDir) else { return "missing" }
        guard isInsideAllowedRoot(path) else { return "outside allowed folders" }
        let name = url.lastPathComponent
        let ext = url.pathExtension.lowercased()
        if name.hasPrefix(".") { return name.hasSuffix(".icloud") ? "iCloud placeholder" : "hidden file" }
        if hiddenAncestor(of: path) { return "inside a hidden folder" }
        if Self.partialExtensions.contains(ext) { return "download in progress" }
        if name.hasPrefix("~$") || name.hasPrefix(".~lock") { return "open in another app" }
        if isDir.boolValue && !Self.bundleExtensions.contains(ext) { return "folder" }
        if let values = try? url.resourceValues(forKeys: [.tagNamesKey, .isUbiquitousItemKey, .ubiquitousItemDownloadingStatusKey, .isSymbolicLinkKey]) {
            if values.tagNames?.contains(Self.ignoreTag) == true { return "tagged \(Self.ignoreTag)" }
            if values.isSymbolicLink == true { return "symbolic link" }
            if values.isUbiquitousItem == true, values.ubiquitousItemDownloadingStatus == .notDownloaded { return Self.cloudOnly } // .downloaded and .current are both on disk
        }
        if let project = enclosingProject(of: url) { return "inside project \(project)" }
        if let dir = ignoredAncestor(of: path) { return "inside \((dir as NSString).lastPathComponent), tagged \(Self.ignoreTag)" }
        // Bundles (.app, .pages…) are only movable as a whole from a watched root's top level.
        if isDir.boolValue, !isTopLevel(path) { return "bundle not at top level" }
        return nil
    }

    /// `to`: where it is going. A cloud-only iCloud file may move only within iCloud Drive
    /// (a rename there needs no download); everything else must pass `refusal`.
    public func checkSource(_ url: URL, to dest: URL? = nil) throws {
        if let reason = refusal(for: url) {
            if reason == Self.cloudOnly, let dest, Self.inICloud(dest.deletingLastPathComponent()) { return }
            throw NeatlyError.unsafe("\(url.path): \(reason)")
        }
    }

    public static let cloudOnly = "iCloud placeholder"

    /// Why a whole folder may not be moved, or nil. Not a root, not hidden / a link / a bundle,
    /// not a project and not holding one near the top (moving those breaks tools that point at them).
    public func folderRefusal(_ url: URL) -> String? {
        let path = canonical(url.path)
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: path, isDirectory: &isDir), isDir.boolValue else { return "not a folder" }
        guard isInsideAllowedRoot(path), !allowedRoots.contains(path) else { return "outside allowed folders" }
        if url.lastPathComponent.hasPrefix(".") { return "hidden" }
        if Self.bundleExtensions.contains(url.pathExtension.lowercased()) { return "bundle" }
        if (try? url.resourceValues(forKeys: [.isSymbolicLinkKey]))?.isSymbolicLink == true { return "symlink" }
        if let p = enclosingProject(of: url) { return "inside project \(p)" }
        let fm = FileManager.default
        let subs = (try? fm.contentsOfDirectory(at: url, includingPropertiesForKeys: nil, options: [])) ?? []
        for d in [url] + subs where Self.projectMarkers.contains(where: { fm.fileExists(atPath: d.appendingPathComponent($0).path) }) {
            return "holds project \(d.lastPathComponent)"
        }
        if (try? url.resourceValues(forKeys: [.tagNamesKey]))?.tagNames?.contains("neatly-ignore") == true { return "tagged neatly-ignore" }
        if hiddenAncestor(of: path) { return "inside a hidden folder" }
        if let dir = ignoredAncestor(of: path) { return "inside \((dir as NSString).lastPathComponent), tagged \(Self.ignoreTag)" }
        if let held = Self.firstTagged(in: url) { return "holds \(held), tagged \(Self.ignoreTag)" }
        return nil
    }

    /// A file or folder somewhere inside `url` the person tagged neatly-ignore (moving the parent would move it).
    static func firstTagged(in url: URL) -> String? {
        let e = FileManager.default.enumerator(at: url, includingPropertiesForKeys: [.isDirectoryKey, .tagNamesKey],
                                               options: [.skipsHiddenFiles, .skipsPackageDescendants])
        var seen = 0
        while let u = e?.nextObject() as? URL, seen < 5000 {
            seen += 1
            let v = try? u.resourceValues(forKeys: [.isDirectoryKey, .tagNamesKey])
            if v?.tagNames?.contains(ignoreTag) == true { return u.lastPathComponent }   // a tagged file or folder inside
        }
        return nil
    }

    /// A folder between the allowed root and this path whose name starts with "." (.obsidian, .git…).
    func hiddenAncestor(of path: String) -> Bool {
        guard let root = allowedRoots.filter({ path.hasPrefix($0 + "/") }).max(by: { $0.count < $1.count }) else { return false }
        let inner = path.dropFirst(root.count + 1).split(separator: "/").dropLast()
        return inner.contains { $0.hasPrefix(".") }
    }

    /// A folder between this file and its allowed root, the root included, that the person tagged
    /// neatly-ignore ("leave it alone": tagging all of Desktop keeps Neatly out of Desktop).
    func ignoredAncestor(of path: String) -> String? {
        var dir = (path as NSString).deletingLastPathComponent
        while dir.count > 1, isInsideAllowedRoot(dir) {
            if (try? URL(fileURLWithPath: dir).resourceValues(forKeys: [.tagNamesKey]))?.tagNames?.contains(Self.ignoreTag) == true { return dir }
            if allowedRoots.contains(dir) { break }
            dir = (dir as NSString).deletingLastPathComponent
        }
        return nil
    }

    /// Add or remove the neatly-ignore Finder tag, keeping the person's other tags.
    public static func setIgnored(_ url: URL, _ on: Bool) throws {
        var tags = (try? url.resourceValues(forKeys: [.tagNamesKey]))?.tagNames ?? []
        tags.removeAll { $0 == ignoreTag }
        if on { tags.append(ignoreTag) }
        try (url as NSURL).setResourceValue(tags, forKey: .tagNamesKey)
    }

    /// Stored in iCloud but not downloaded ("Optimize Mac Storage"). Never read: reading downloads it.
    public static func isCloudOnly(_ url: URL) -> Bool {
        let v = try? url.resourceValues(forKeys: [.isUbiquitousItemKey, .ubiquitousItemDownloadingStatusKey])
        return v?.isUbiquitousItem == true && v?.ubiquitousItemDownloadingStatus == .notDownloaded
    }

    /// Is this folder (or its nearest existing ancestor) synced by iCloud Drive?
    public static func inICloud(_ folder: URL) -> Bool {
        var d = folder
        while !FileManager.default.fileExists(atPath: d.path), d.path != "/" { d = d.deletingLastPathComponent() }
        return (try? d.resourceValues(forKeys: [.isUbiquitousItemKey]))?.isUbiquitousItem == true
    }

    /// Destinations must be inside allowed roots and must not exist (we never overwrite).
    public func checkDestination(_ url: URL) throws {
        let path = Self.resolved(url.deletingLastPathComponent().path) + "/" + url.lastPathComponent
        guard isInsideAllowedRoot(path) else { throw NeatlyError.unsafe("destination outside allowed folders: \(path)") }
        // Nothing goes into a hidden folder or a folder the person told Neatly to leave alone.
        if hiddenAncestor(of: path) { throw NeatlyError.unsafe("destination inside a hidden folder: \(path)") }
        if let dir = ignoredAncestor(of: path) { throw NeatlyError.unsafe("destination inside \((dir as NSString).lastPathComponent), tagged \(Self.ignoreTag)") }
        if FileManager.default.fileExists(atPath: path) { throw NeatlyError.conflict("destination exists: \(path)") }
        if enclosingProject(of: url.deletingLastPathComponent()) != nil {
            throw NeatlyError.unsafe("destination inside a project folder: \(path)")
        }
    }

    /// A path's real spelling even when its end doesn't exist yet: the nearest existing ancestor with
    /// symlinks and ".." resolved, plus the rest. ("Documents/link/New" where link → /elsewhere is /elsewhere/New.)
    public static func resolved(_ path: String) -> String {
        var head = URL(fileURLWithPath: path).standardizedFileURL, tail: [String] = []
        while !FileManager.default.fileExists(atPath: head.path), head.path != "/" {
            tail.insert(head.lastPathComponent, at: 0); head = head.deletingLastPathComponent()
        }
        return ([canonical(head.path)] + tail).joined(separator: "/").replacingOccurrences(of: "//", with: "/")
    }

    /// May Neatly make this folder (and the missing ones on the way)? Inside a root, really, not in a project.
    public func checkNewFolder(_ path: String) throws {
        let real = Self.resolved(path)
        guard isInsideAllowedRoot(real) else { throw NeatlyError.unsafe("folder outside allowed folders: \(path)") }
        if enclosingProject(of: URL(fileURLWithPath: real)) != nil { throw NeatlyError.unsafe("folder inside a project: \(path)") }
        if hiddenAncestor(of: real + "/x") { throw NeatlyError.unsafe("folder inside a hidden folder: \(path)") }
    }

    public func isInsideAllowedRoot(_ path: String) -> Bool {
        allowedRoots.contains { root in path == root || path.hasPrefix(root + "/") }
    }

    func isTopLevel(_ path: String) -> Bool {
        let parent = canonical(URL(fileURLWithPath: path).deletingLastPathComponent().path)
        return allowedRoots.contains(parent)
    }

    /// Walks up from the file to its allowed root looking for repo / package markers.
    func enclosingProject(of url: URL) -> String? {
        var dir = URL(fileURLWithPath: canonical(url.path))
        var isDir: ObjCBool = false
        if !(FileManager.default.fileExists(atPath: dir.path, isDirectory: &isDir) && isDir.boolValue) {
            dir = dir.deletingLastPathComponent()
        }
        // Up to the allowed root and past it to the home folder: a watched folder can itself be (inside) a repo.
        let home = canonical(FileManager.default.homeDirectoryForCurrentUser.path)
        let stop = allowedRoots.filter { dir.path == $0 || dir.path.hasPrefix($0 + "/") }.min(by: { $0.count < $1.count })
        guard stop != nil else { return nil }
        while dir.path.count > 1, dir.path != home {
            // Below a root any marker makes a project. At a root or above, only a repo or an explicit
            // .neatlyignore does: one downloaded Package.swift must not freeze all of Downloads.
            let atOrAboveRoot = allowedRoots.contains(dir.path) || !isInsideAllowedRoot(dir.path)
            let markers = atOrAboveRoot ? [".git", ".neatlyignore"] : Self.projectMarkers
            for marker in markers where FileManager.default.fileExists(atPath: dir.appendingPathComponent(marker).path) {
                return dir.lastPathComponent
            }
            // Past the root, keep climbing only while still under home (a root outside home stops at itself).
            if let stop, dir.path == stop, !stop.hasPrefix(home + "/") { break }
            dir = dir.deletingLastPathComponent()
        }
        return nil
    }

    /// "Invoice.pdf" → "Invoice 2.pdf" → "Invoice 3.pdf"… until free, on disk and in `reserved` (names a plan already
    /// gave out). A number we added keeps counting: "Invoice 2.pdf" next to "Invoice.pdf" → "Invoice 3.pdf", not "Invoice 2 2.pdf".
    public static func freeURL(_ url: URL, reserved: Set<String> = []) -> URL {
        let fm = FileManager.default
        let taken = { (u: URL) in reserved.contains(u.path) || fm.fileExists(atPath: u.path) }
        if !taken(url) { return url }
        let dir = url.deletingLastPathComponent()
        let ext = url.pathExtension
        let named = { (stem: String) in dir.appendingPathComponent(ext.isEmpty ? stem : "\(stem).\(ext)") }
        var stem = url.deletingPathExtension().lastPathComponent
        var first = 2
        if let r = stem.range(of: #" [1-9]\d{0,2}$"#, options: .regularExpression), let n = Int(stem[r].dropFirst()), n >= 2,
           taken(named(String(stem[..<r.lowerBound]))) {
            stem = String(stem[..<r.lowerBound]); first = n + 1
        }
        for n in first...9999 {
            let candidate = named("\(stem) \(n)")
            if !taken(candidate) { return candidate }
        }
        return named("\(stem) \(UUID().uuidString.prefix(6))")
    }
}
