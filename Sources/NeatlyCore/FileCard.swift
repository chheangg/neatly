import Foundation
import PDFKit
import UniformTypeIdentifiers

/// The compact summary of one file that the brain (rules + model) decides from.
/// Keep it small: it is what goes into the model's ~4k-token context.
public struct FileCard: Codable, Sendable, Equatable {
    public var path: String
    public var name: String            // full file name, with extension
    public var stem: String            // name without extension
    public var ext: String             // lowercased, no dot ("" if none)
    public var kind: FileKind
    public var size: Int64
    public var created: Date?
    public var modified: Date?
    public var lastOpened: Date?
    public var sourceURL: String?      // first kMDItemWhereFroms entry (download origin)
    public var sourceDomain: String?   // host of sourceURL, without "www."
    public var textSnippet: String?    // first ~1200 chars of what the file says (text, PDF, Office, OCR)
    public var labels: [String]        // what an image shows ("beach", "document"…), from Vision
    public var tags: [String]
    public var nameBadness: Double     // 0 = great name, 1 = meaningless (see NameQuality)
}

public enum FileKind: String, Codable, Sendable {
    case document, image, video, audio, archive, installer, code, spreadsheet, presentation, other
}

public enum FileInspector {
    static let snippetLimit = 1200

    public static func card(for url: URL, readContent: Bool = true) -> FileCard {
        let fm = FileManager.default
        let attrs = (try? fm.attributesOfItem(atPath: url.path)) ?? [:]
        let ext = url.pathExtension.lowercased()
        let stem = url.deletingPathExtension().lastPathComponent
        let values = try? url.resourceValues(forKeys: [.tagNamesKey, .contentAccessDateKey, .creationDateKey])
        let source = whereFroms(url).first
        let kind = kind(forExtension: ext)
        let size = (attrs[.size] as? NSNumber)?.int64Value ?? 0
        let content = !readContent || SafetyPolicy.isCloudOnly(url) ? ContentReader.Content(text: nil, labels: [])  // don't trigger a download
                                                    : ContentReader.read(url, ext: ext, kind: kind, size: size)
        return FileCard(
            path: canonical(url.path),
            name: url.lastPathComponent,
            stem: stem,
            ext: ext,
            kind: kind,
            size: size,
            created: values?.creationDate ?? attrs[.creationDate] as? Date,
            modified: attrs[.modificationDate] as? Date,
            lastOpened: values?.contentAccessDate,
            sourceURL: source,
            sourceDomain: source.flatMap(domain(of:)),
            textSnippet: content.text,
            labels: content.labels,
            tags: values?.tagNames ?? [],
            nameBadness: NameQuality.badness(stem))
    }

    /// macOS screenshot / screen recording (Spotlight flag, or the names macOS and common tools give them).
    public static func isScreenCapture(_ card: FileCard) -> Bool {
        guard card.kind == .image || card.kind == .video else { return false }   // "Screenshot tips.txt" is a document
        if card.stem.range(of: #"^(Screenshot|Screen Shot|Screen Recording|CleanShot|Bildschirmfoto|Capture d.écran|スクリーンショット)"#,
                           options: [.regularExpression, .caseInsensitive]) != nil { return true }
        let item = MDItemCreate(nil, card.path as CFString)
        return (item.flatMap { MDItemCopyAttribute($0, "kMDItemIsScreenCapture" as CFString) } as? Bool) == true
    }

    public static func kind(forExtension ext: String) -> FileKind {
        switch ext {
        case "pdf", "doc", "docx", "txt", "md", "rtf", "pages", "odt", "epub", "html", "htm": return .document
        case "jpg", "jpeg", "png", "heic", "gif", "webp", "tiff", "tif", "bmp", "raw", "cr2", "nef", "dng", "svg": return .image
        case "mov", "mp4", "m4v", "avi", "mkv", "webm": return .video
        case "mp3", "m4a", "wav", "aiff", "flac", "aac", "ogg": return .audio
        case "zip", "rar", "7z", "tar", "gz", "tgz", "bz2", "xz": return .archive
        case "dmg", "pkg", "mpkg", "app", "iso": return .installer
        case "swift", "py", "js", "ts", "tsx", "jsx", "json", "go", "rs", "c", "cpp", "h", "java", "rb", "sh", "yml", "yaml", "toml", "ipynb", "sql": return .code
        case "xls", "xlsx", "csv", "numbers", "tsv": return .spreadsheet
        case "key", "ppt", "pptx": return .presentation
        default: return .other
        }
    }

    /// Download origin, written by browsers into the `kMDItemWhereFroms` extended attribute.
    public static func whereFroms(_ url: URL) -> [String] {
        let name = "com.apple.metadata:kMDItemWhereFroms"
        let size = getxattr(url.path, name, nil, 0, 0, 0)
        guard size > 0 else { return [] }
        var data = Data(count: size)
        let read = data.withUnsafeMutableBytes { getxattr(url.path, name, $0.baseAddress, size, 0, 0) }
        guard read > 0,
              let list = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String]
        else { return [] }
        return list.filter { !$0.isEmpty }
    }

    public static func setWhereFroms(_ url: URL, _ values: [String]) throws {
        let data = try PropertyListSerialization.data(fromPropertyList: values, format: .binary, options: 0)
        let rc = data.withUnsafeBytes { setxattr(url.path, "com.apple.metadata:kMDItemWhereFroms", $0.baseAddress, data.count, 0, 0) }
        if rc != 0 { throw NeatlyError.io("setxattr failed for \(url.path)") }
    }

    public static func domain(of s: String) -> String? {
        guard let host = URL(string: s)?.host?.lowercased() else { return nil }
        return host.hasPrefix("www.") ? String(host.dropFirst(4)) : host
    }

    static func snippet(_ url: URL, ext: String) -> String? {
        var text: String?
        switch ext {
        case "txt", "md", "csv", "tsv", "json", "html", "htm", "rtf":
            if let h = try? FileHandle(forReadingFrom: url) {
                let d = (try? h.read(upToCount: 8192)) ?? Data()
                try? h.close()
                text = String(decoding: d, as: UTF8.self)
            }
        case "pdf":
            if let doc = PDFDocument(url: url) {
                var out = ""
                for i in 0..<min(doc.pageCount, 2) { out += (doc.page(at: i)?.string ?? "") + "\n" }
                text = out
            }
        default: break
        }
        guard let t = text?.replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
            .trimmingCharacters(in: .whitespaces), !t.isEmpty else { return nil }
        return String(t.prefix(snippetLimit))
    }
}
