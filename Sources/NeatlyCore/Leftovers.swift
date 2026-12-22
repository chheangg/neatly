import Foundation

/// A place for files that fit nowhere: a saved picture, a video or a zip that has sat loose for a day. Used only when
/// `Settings.sortOld` is on. The file's type decides (no guess about what it shows), and its name stays.
enum Leftovers {
    static let restSeconds: Double = 24 * 3600

    static func category(_ kind: FileKind) -> Category? {
        switch kind { case .image: .photos; case .video: .videos; case .archive: .archives; default: nil }
    }

    /// The person's own folder for the kind, next to the file or in Downloads; else the Mac's (Pictures, Movies).
    /// Only archives may start a folder: Downloads/Archives.
    static func home(for card: FileCard, settings: Settings, policy: SafetyPolicy, now: Date = Date()) -> PlacementMatch? {
        guard settings.sortOld, let c = category(card.kind) else { return nil }
        let url = URL(fileURLWithPath: card.path), here = url.deletingLastPathComponent().path
        let loose = Set((settings.watchRoots + [settings.documentsDir]).map(canonical))
        guard loose.contains(canonical(here)), now.timeIntervalSince(Watcher.added(url)) >= restSeconds else { return nil }
        let names: [String] = switch c {
            case .photos: ["Photos", "Images", "Pictures"]
            case .videos: ["Videos", "Movies"]
            default: ["Archives", "Zips"]
        }
        let own = [here, settings.downloadsDir].map(canonical).flatMap { d in names.map { d + "/" + $0 } }
            .first { var isDir: ObjCBool = false; return FileManager.default.fileExists(atPath: $0, isDirectory: &isDir) && isDir.boolValue
                && policy.folderRefusal(URL(fileURLWithPath: $0)) == nil }
        let folder = own ?? canonical(c == .photos ? settings.picturesDir : c == .videos ? settings.moviesDir : settings.downloadsDir + "/Archives")
        guard folder != canonical(here) else { return nil }
        return PlacementMatch(folder: folder, score: 1, why: ["no better home, so with the other \(c.rawValue.lowercased())"])
    }
}
