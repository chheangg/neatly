import Foundation
import AppKit
import PDFKit
import Vision

/// Reads what a file says, on-device only. Output is a short plain-text snippet (+ image labels)
/// that goes into the FileCard. Each reader is cheap and bounded; failures just return nil.
public enum ContentReader {
    public static let limit = 1200
    static let maxImageBytes: Int64 = 25_000_000

    public struct Content: Sendable { public var text: String?; public var labels: [String] }

    public static func read(_ url: URL, ext: String, kind: FileKind, size: Int64) -> Content {
        var text: String?
        var labels: [String] = []
        switch ext {
        case "txt", "md", "csv", "tsv", "json", "log", "ics", "vcf", "srt", "tex", "bib":
            text = head(url)
        case "pdf":
            text = pdf(url)
        case "doc", "docx", "rtf", "odt", "html", "htm", "webarchive", "wordml":
            text = attributed(url)
        case "xlsx":
            text = zipText(url, entries: ["xl/sharedStrings.xml", "xl/worksheets/sheet1.xml"])
        case "pptx":
            text = zipText(url, entries: ["ppt/slides/slide1.xml", "ppt/slides/slide2.xml", "ppt/slides/slide3.xml"])
        case "epub":
            text = nil
        default:
            if kind == .image, size <= maxImageBytes, let cg = cgImage(url) {
                text = ocr(cg)
                labels = classify(cg)
            }
        }
        return Content(text: clean(text), labels: labels)
    }

    static func clean(_ s: String?) -> String? {
        guard let t = s?.replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
            .trimmingCharacters(in: .whitespaces), t.count >= 3 else { return nil }
        return String(t.prefix(limit))
    }

    static func head(_ url: URL) -> String? {
        guard let h = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? h.close() }
        return String(decoding: (try? h.read(upToCount: 8192)) ?? Data(), as: UTF8.self)
    }

    static func pdf(_ url: URL) -> String? {
        guard let doc = PDFDocument(url: url) else { return nil }
        var out = ""
        for i in 0..<min(doc.pageCount, 2) { out += (doc.page(at: i)?.string ?? "") + "\n" }
        if out.trimmingCharacters(in: .whitespacesAndNewlines).count >= 20 { return out }
        // Scanned PDF: OCR the first page.
        guard let page = doc.page(at: 0) else { return nil }
        let thumb = page.thumbnail(of: CGSize(width: 1400, height: 1800), for: .mediaBox)
        guard let cg = thumb.cgImage(forProposedRect: nil, context: nil, hints: nil) else { return nil }
        return ocr(cg)
    }

    static func attributed(_ url: URL) -> String? {
        (try? NSAttributedString(url: url, options: [:], documentAttributes: nil))?.string
    }

    /// Office Open XML (xlsx / pptx): unzip a few parts and strip tags.
    static func zipText(_ url: URL, entries: [String]) -> String? {
        var out = ""
        for entry in entries {
            let p = Process()
            p.executableURL = URL(fileURLWithPath: "/usr/bin/unzip")
            p.arguments = ["-p", url.path, entry]
            let pipe = Pipe(); p.standardOutput = pipe; p.standardError = Pipe()
            guard (try? p.run()) != nil else { continue }
            let data = pipe.fileHandleForReading.readDataToEndOfFile()
            p.waitUntilExit()
            let xml = String(decoding: data.prefix(200_000), as: UTF8.self)
            // Text lives in <t>…</t> (sheets) and <a:t>…</a:t> (slides); <v> holds cell values.
            let pieces = xml.matches(of: #/<(?:a:)?t[^>]*>([^<]*)</(?:a:)?t>|<v>([^<]*)</v>/#).compactMap { m -> String? in
                let s = String(m.output.1 ?? m.output.2 ?? "")
                return s.isEmpty ? nil : s
            }
            out += pieces.joined(separator: " ") + "\n"
            if out.count > limit { break }
        }
        return out
    }

    static func cgImage(_ url: URL) -> CGImage? {
        guard let src = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
        let opts: [CFString: Any] = [kCGImageSourceCreateThumbnailFromImageAlways: true,
                                     kCGImageSourceThumbnailMaxPixelSize: 1600,
                                     kCGImageSourceCreateThumbnailWithTransform: true]
        return CGImageSourceCreateThumbnailAtIndex(src, 0, opts as CFDictionary)
    }

    static func ocr(_ image: CGImage) -> String? {
        let req = VNRecognizeTextRequest()
        req.recognitionLevel = .fast
        req.usesLanguageCorrection = false
        try? VNImageRequestHandler(cgImage: image).perform([req])
        let lines = (req.results ?? []).compactMap { $0.topCandidates(1).first?.string }
        return lines.isEmpty ? nil : lines.joined(separator: " ")
    }

    /// Top scene labels for photos ("beach", "food", "document"…). Hints for topic and category.
    static func classify(_ image: CGImage) -> [String] {
        let req = VNClassifyImageRequest()
        try? VNImageRequestHandler(cgImage: image).perform([req])
        return (req.results ?? []).filter { $0.confidence > 0.3 }.prefix(4).map(\.identifier)
    }
}


extension FileInspector {
    /// Download offloaded iCloud files so they can be read. Only on the person's request (a reorganize
    /// round), never in the background. Returns how many are now local.
    @discardableResult
    public static func fetch(_ urls: [URL], timeout: TimeInterval = 90) -> Int {
        let fm = FileManager.default
        for u in urls { try? fm.startDownloadingUbiquitousItem(at: u) }
        let deadline = Date().addingTimeInterval(timeout)
        var pending = urls
        while !pending.isEmpty && Date() < deadline {
            pending = pending.filter { SafetyPolicy.isCloudOnly($0) }
            if !pending.isEmpty { Thread.sleep(forTimeInterval: 0.5) }
        }
        return urls.count - pending.count
    }
}
