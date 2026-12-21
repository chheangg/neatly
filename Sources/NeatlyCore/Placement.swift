import Foundation

/// Learns the person's existing hierarchy and finds where a file "belongs".
///
/// No hard-coded destinations: each existing folder gets a profile (words in its path and in its
/// files' names, download sources, file types). A file is scored against every profile on
///   - closeness: shared words (project / module / client / topic names),
///   - service:   same download domain as files already there (figma.com, github.com…),
///   - type:      similar kinds / extensions,
/// with a small bonus for specificity, and a fallback to the parent when a deep folder is only
/// a weak match (generalize instead of over-fitting). Categories are just one more word signal.
public struct FolderProfile: Sendable {
    public let path: String
    public let depth: Int                 // below its root
    public let nameTokens: Set<String>    // from the folder's own path components
    public let fileTokens: [String: Int]  // word → how many files mention it
    public let domains: [String: Int]
    public let kinds: [FileKind: Int]
    public let fileCount: Int
    /// Course codes on the files inside ("BIO 101" × 4): a "Biology" folder full of BIO 101 is BIO 101's home, not CHEM 101's.
    public var fileCodes: [String: Int] = [:]
}

public struct PlacementMatch: Codable, Sendable, Equatable {
    public var folder: String
    public var score: Double
    public var why: [String]
    /// A default guess ("documents go in Documents"), not a home found in the person's folders: never automatic.
    public var fallback: Bool = false
    public init(folder: String, score: Double, why: [String], fallback: Bool = false) {
        self.folder = folder; self.score = score; self.why = why; self.fallback = fallback
    }
}

public final class FolderMap: @unchecked Sendable {
    public internal(set) var profiles: [FolderProfile] = []

    /// The map as if `file` had never been in its folder (for leave-one-out evaluation).
    public func without(_ file: URL) -> FolderMap {
        let m = FolderMap(profiles: profiles)   // a copy: FolderMap is a class
        let dir = canonical(file.deletingLastPathComponent().path)
        guard let i = m.profiles.firstIndex(where: { $0.path == dir }) else { return m }
        let p = m.profiles[i]
        var tokens = p.fileTokens, domains = p.domains, kinds = p.kinds
        for t in Set(Tokens.of(file.deletingPathExtension().lastPathComponent)) { tokens[t] = max(0, (tokens[t] ?? 0) - 1) }
        if let d = FileInspector.whereFroms(file).first.flatMap(FileInspector.domain(of:)) {
            let s = Tokens.service(d); if domains[s] != nil { domains[s] = max(0, domains[s]! - 1) }
        }
        let k = FileInspector.kind(forExtension: file.pathExtension.lowercased())
        kinds[k] = max(0, (kinds[k] ?? 0) - 1)
        var codes = p.fileCodes
        for c in Self.codes(file.deletingPathExtension().lastPathComponent) { codes[c] = max(0, (codes[c] ?? 0) - 1) }
        m.profiles[i] = FolderProfile(path: p.path, depth: p.depth, nameTokens: p.nameTokens, fileTokens: tokens.filter { $0.value > 0 },
                                      domains: domains.filter { $0.value > 0 }, kinds: kinds.filter { $0.value > 0 }, fileCount: max(0, p.fileCount - 1),
                                      fileCodes: codes.filter { $0.value > 0 })
        return m
    }
    public static let minScore = 0.45

    /// Evidence that a file is one of the person's records: an ID word, their name in the file name,
    /// or a record word in the name itself (not just somewhere in the text).
    static func isPersonalRecord(_ card: FileCard) -> Bool {
        let head = card.name + " " + String((card.textSnippet ?? "").prefix(300))
        if head.range(of: Vocabulary.idPattern, options: .regularExpression) != nil { return true }
        let stem = HeuristicDecider.spaced(card.stem)
        if Owner.names.contains(where: { $0.count >= 3 && stem.contains(" " + $0.lowercased() + " ") }) { return true }
        return ["resume", "résumé", "cv", "transcript", "diploma", "degree audit", "birth certificate", "id card"].contains { HeuristicDecider.hasWords(stem, $0) }
    }
    static let maxDepth = 3
    static let maxFilesPerFolder = 400
    static var skipFolderNames: Set<String> { Vocabulary.skipFolders }
    static let archiveExtensions = ["zip", "rar", "7z", "tar", "tar.gz", "tgz", "dmg"]

    public init(roots: [String], policy: SafetyPolicy) {
        for root in Set(roots.map(canonical)) { scan(URL(fileURLWithPath: root), root: root, depth: 0, policy: policy) }
    }

    init(profiles: [FolderProfile]) { self.profiles = profiles }

    private func scan(_ dir: URL, root: String, depth: Int, policy: SafetyPolicy) {
        let fm = FileManager.default
        guard let items = try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: [.isDirectoryKey, .isPackageKey], options: [.skipsHiddenFiles]) else { return }
        if depth > 0 {
            // A project / repo folder is a leaf: we may file next to it, never into it.
            if policy.enclosingProject(of: dir) != nil { return }
            // A folder the person said to leave alone is not a home for new files either.
            if (try? dir.resourceValues(forKeys: [.tagNamesKey]))?.tagNames?.contains(SafetyPolicy.ignoreTag) == true { return }
            // An unzipped archive ("Logo/" next to "Logo.zip") is not a home someone chose.
            let parent = dir.deletingLastPathComponent()
            if Self.archiveExtensions.contains(where: { fm.fileExists(atPath: parent.appendingPathComponent(dir.lastPathComponent + "." + $0).path) }) { return }
        }
        var fileTokens: [String: Int] = [:], domains: [String: Int] = [:], kinds: [FileKind: Int] = [:], fileCodes: [String: Int] = [:]
        var files = 0
        var subdirs: [URL] = []
        for item in items {
            let v = try? item.resourceValues(forKeys: [.isDirectoryKey, .isPackageKey])
            if v?.isDirectory == true && v?.isPackage != true {
                if !Self.skipFolderNames.contains(item.lastPathComponent) { subdirs.append(item) }
                continue
            }
            files += 1
            if files > Self.maxFilesPerFolder { continue }
            for t in Set(Tokens.of(item.deletingPathExtension().lastPathComponent)) { fileTokens[t, default: 0] += 1 }
            for c in Self.codes(item.deletingPathExtension().lastPathComponent) { fileCodes[c, default: 0] += 1 }
            kinds[FileInspector.kind(forExtension: item.pathExtension.lowercased()), default: 0] += 1
            if let d = FileInspector.whereFroms(item).first.flatMap(FileInspector.domain(of:)) {
                let s = Tokens.service(d)
                if !Tokens.isCarrier(s) { domains[s, default: 0] += 1 }
            }
        }
        if depth > 0 {
            let dirPath = canonical(dir.path)
            let rel = dirPath.dropFirst(root.count).split(separator: "/").map(String.init)
            profiles.append(FolderProfile(
                path: dirPath, depth: depth, nameTokens: Set(rel.flatMap { Tokens.of($0) }),
                fileTokens: fileTokens, domains: domains, kinds: kinds, fileCount: files, fileCodes: fileCodes))
        }
        if depth < Self.maxDepth { for s in subdirs { scan(s, root: root, depth: depth + 1, policy: policy) } }
    }

    /// Words that describe this file: name, proposed title, topic, category, source service, text.
    public static func signals(_ card: FileCard, _ j: Judgment) -> (words: Set<String>, strong: Set<String>, service: String?) {
        var strong = Set(Tokens.of(card.stem)).union(Tokens.of(j.title ?? "")).union(Tokens.of(j.topic ?? ""))
        if card.nameBadness >= NameQuality.renameThreshold {
            // A poor title can still say what the file is: "receipt (3)" is a receipt. Keep those words, drop the filler.
            let kept = Tokens.of(card.stem).filter { !NameQuality.genericWords.contains($0) }
            strong = Set(Tokens.of(j.title ?? "")).union(Tokens.of(j.topic ?? "")).union(kept)
        }
        // A paper headed "INVOICE" is an invoice as much as one named so: it beats sharing "bill" with the electric bills.
        if let said = Brain.saysItIs(card), said == j.category { strong.formUnion(Tokens.of(said.rawValue)) }
        var words = strong.union(Tokens.of(j.category.rawValue))
        if let s = card.textSnippet { words.formUnion(Tokens.of(String(s.prefix(300)))) }
        // The person's own name is on their invoices, resumes and forms alike: it says nothing about where a file goes.
        // On the person's own records (resume, transcript, ID) it does: those gather together.
        if j.category != .personal {
            let me = Set(Owner.names.flatMap { Tokens.of($0) })
            strong.subtract(me); words.subtract(me)
        }
        let service = card.sourceDomain.map(Tokens.service).flatMap { Tokens.isCarrier($0) ? nil : $0 }
        if let service { strong.insert(service); words.insert(service) }
        return (words, strong, service)
    }

    /// Course / project codes like "CSE21", "MATH 183", "GLHS20", normalized ("CSE 21").
    public static func codes(_ s: String) -> Set<String> {
        let re = try! NSRegularExpression(pattern: #"(?<![A-Za-z])([A-Za-z]{2,5})[ _-]?(\d{2,4}[A-Za-z]?)(?!\d)"#)
        let ns = s as NSString
        return Set(re.matches(in: s, range: NSRange(location: 0, length: ns.length)).compactMap { m in
            let letters = ns.substring(with: m.range(at: 1)).uppercased()
            // Not codes: years, versions, sizes, common prefixes.
            if ["IMG", "DSC", "PO", "HW", "FA", "SP", "SU", "WI", "VER", "V", "PG", "MB", "GB", "KB", "PXL", "VID", "Q", "TOP", "PS",
                "DAY", "DAYS", "WEEK", "WK", "ISBN", "LEC", "CH", "UNIT", "PART", "LAB", "ROOM", "NO", "TABLE", "FIG", "PAGE", "SEC", "ED", "VOL",
                "RFQ", "INV", "REF", "ID", "MAC", "IOS", "WIN", "USB", "HD", "AM", "PM"].contains(letters) { return nil }
            // Dates and well-known names with numbers: "May 2024", "FY 24", "Q3", "COVID 19", "Tax 2024".
            if Vocabulary.notCourseWords.contains(letters) { return nil }
            let digits = ns.substring(with: m.range(at: 2))
            if let n = Int(digits.prefix(4)), digits.count >= 4, (1950...2099).contains(n),
               ns.substring(with: m.range(at: 1)) != letters { return nil }   // "Paris 2024": a year; "CS 2110" (capitals): a course
            return letters + " " + ns.substring(with: m.range(at: 2)).uppercased()
        })
    }

    /// Same course, spelled differently? "CS 21" ~ "CSE 21": same number, one prefix starts the other.
    public static func sameCourse(_ a: Set<String>, _ b: Set<String>) -> Bool {
        a.contains { x in b.contains { y in
            let (xl, xn) = (x.split(separator: " ")[0], x.split(separator: " ")[1])
            let (yl, yn) = (y.split(separator: " ")[0], y.split(separator: " ")[1])
            return xn == yn && (xl.hasPrefix(yl) || yl.hasPrefix(xl))
        } }
    }

    public func rank(_ card: FileCard, _ j: Judgment, limit: Int = 3) -> [PlacementMatch] {
        let sig = Self.signals(card, j)
        // Course codes from the name, the topic, and the top of the text ("GLHS 20: Introduction to…" in scan0001.pdf).
        let fileCodes = Self.codes(card.stem).union(j.topic.map(Self.codes) ?? []).union(Self.codes(String(card.textSnippet?.prefix(200) ?? "")))
        let category = Set(Tokens.of(j.category.rawValue))
        // The model's category word only counts as a name match if the file itself says it.
        let own = Set(Tokens.of(card.stem + " " + (card.textSnippet?.prefix(300) ?? "")))
        let strong = sig.strong.filter { !category.contains($0) || own.contains($0) }
        var scored: [PlacementMatch] = []
        for p in profiles {
            // Different course codes ("CSE 21" file, "GLHS 20" folder) mean a different class: never here.
            var score = 0.0
            var why: [String] = []
            if !fileCodes.isEmpty {
                let folderCodes = Self.codes(p.path.components(separatedBy: "/").suffix(p.depth).joined(separator: " "))
                if !folderCodes.isEmpty && !Self.sameCourse(folderCodes, fileCodes) { continue }
                // A folder named by subject ("Biology") whose files mostly carry other codes ("BIO 101"): another class.
                if folderCodes.isEmpty, p.fileCount > 0 {
                    let inside = p.fileCodes.filter { Double($0.value) >= Double(p.fileCount) * 0.5 }
                    if !inside.isEmpty && !Self.sameCourse(Set(inside.keys), fileCodes) { continue }
                }
                // Same class: as strong as the folder being named after the file.
                if !folderCodes.isEmpty { score += 0.55; why.append("same course: \(folderCodes.sorted().joined(separator: ", ").uppercased())") }
            }
            // Closeness: folder path words (strong) and words shared with files inside.
            let nameHits = p.nameTokens.intersection(strong)
            if !nameHits.isEmpty { score += 0.5 * min(1, Double(nameHits.count) / 1.5); why.append("folder name: \(nameHits.sorted().joined(separator: ", "))") }
            let catHits = p.nameTokens.intersection(category)
            // A folder named after a category ("Finance", "Code") is a weak, generic home: specific folders win.
            if !catHits.isEmpty { score += nameHits.isEmpty ? 0.2 : 0.1; why.append("kind of file: \(j.category.rawValue)") }
            // The person's own records aggregate in their Personal folder, whatever the record is.
            // Only for a real record (an ID, the person's name, a resume…), not a guess from one word.
            if j.category == .personal && !catHits.isEmpty && Self.isPersonalRecord(card) { score += 0.45 }
            if p.fileCount > 0 {
                let shared = sig.strong.compactMap { w -> Double? in
                    guard let n = p.fileTokens[w] else { return nil }
                    return Double(n) / Double(min(p.fileCount, Self.maxFilesPerFolder))
                }
                let fileCloseness = min(1, shared.reduce(0, +) * 1.5)
                if fileCloseness > 0.15 { score += 0.35 * fileCloseness; why.append("similar names inside") }
                // Service: files here came from the same place. Supporting evidence only: on its own it
                // stays below the bar (one site can serve many unrelated things).
                if let s = sig.service, let n = p.domains[s] {
                    let alone = nameHits.isEmpty && catHits.isEmpty && fileCloseness <= 0.15
                    score += (alone ? 0.3 : 0.45) * min(1, Double(n) / 2); why.append("\(n) from \(s)")
                }
                // Type: same kind of file lives here.
                let sameKind = Double(p.kinds[card.kind] ?? 0) / Double(max(1, min(p.fileCount, Self.maxFilesPerFolder)))
                score += 0.15 * sameKind
                if sameKind < 0.1 && p.fileCount >= 5 { score -= 0.15 } // a folder of photos is no home for a PDF
                let code = Double(p.kinds[.code] ?? 0) / Double(max(1, min(p.fileCount, Self.maxFilesPerFolder)))
                if code >= 0.4 && card.kind != .code { score -= 0.4 } // a folder of source files is someone's project
                // A folder of images / video / audio is no home for documents or code, even with a shared word
                // ("Concors Logo/SVG" is not where the Concors migration notes go).
                if p.fileCount >= 2, [.document, .spreadsheet, .presentation, .code].contains(card.kind), sameKind == 0,
                   let top = p.kinds.max(by: { $0.value < $1.value }), [.image, .video, .audio].contains(top.key),
                   Double(top.value) / Double(min(p.fileCount, Self.maxFilesPerFolder)) >= 0.8 { continue }
                // Installers and archives only join folders that already hold some.
                if [.installer, .archive].contains(card.kind) && sameKind == 0 { continue }
                // Same test as misfits: if this file would stick out here, this is not its home.
                if p.fileCount >= 4, nameHits.isEmpty, let top = p.kinds.max(by: { $0.value < $1.value }),
                   Double(top.value) / Double(min(p.fileCount, Self.maxFilesPerFolder)) >= 0.6, top.key != card.kind, sameKind < 0.35 {
                    continue
                }
            }
            // Specific folders win ties; deep folders need real evidence.
            score += 0.03 * Double(p.depth)
            if p.depth >= 3 && nameHits.isEmpty && (sig.service.flatMap { p.domains[$0] } ?? 0) == 0 { score -= 0.1 }
            if score > 0.05 { scored.append(PlacementMatch(folder: p.path, score: (score * 100).rounded() / 100, why: why)) }
        }
        return Array(scored.sorted { $0.score > $1.score }.prefix(limit))
    }

    /// Best existing folder, generalizing to the parent when the specific match is weak.
    public func best(_ card: FileCard, _ j: Judgment) -> PlacementMatch? {
        var ranked = rank(card, j, limit: 8)
        // Someone else's record (Brain.adjust made it Other) never goes under the person's own Personal folder.
        if j.category == .other, Owner.belongsToSomeoneElse(card) {
            let mine = Set(Vocabulary.parentFolders[.personal] ?? [])
            ranked.removeAll { m in m.folder.split(separator: "/").contains { mine.contains($0.lowercased()) } }
        }
        guard let top = ranked.first else { return nil }
        if top.score >= Self.minScore { return top }
        // Weak specific match: is its parent a decent general home?
        let parent = URL(fileURLWithPath: top.folder).deletingLastPathComponent().path
        if let p = ranked.first(where: { $0.folder == parent }), p.score >= Self.minScore * 0.85 { return p }
        return nil
    }
}

/// Word extraction shared by placement and clustering.
public enum Tokens {
    static var stop: Set<String> { Vocabulary.stopwords }

    /// Services that only carry files (chat, mail, cloud links). Where a file came through says
    /// nothing about what it is, so they never count as "same service".
    public static var carriers: Set<String> { Vocabulary.carriers }

    /// Same subject, different words: "Math" = "Mathematics" = "Maths". Used to key clusters and to
    /// reuse an existing folder instead of making a near-duplicate.
    static var synonyms: [String: String] { Vocabulary.synonyms }

    public static func canonicalTopic(_ s: String) -> String {
        var lower = s.lowercased().trimmingCharacters(in: .whitespaces)
        for (k, v) in synonyms where k.contains(" ") { lower = lower.replacingOccurrences(of: k, with: v) }
        let words = lower.split(whereSeparator: { !$0.isLetter && !$0.isNumber }).map { fold(String($0)) }.map { synonyms[$0] ?? $0 }
        return words.joined(separator: " ")
    }

    /// Carriers by name or by shape: content/CDN/storage hosts serve everyone's files.
    public static func isCarrier(_ service: String) -> Bool {
        carriers.contains(service) || service.range(of: #"(cdn|cloudgate|usercontent|static|storage|assets|media|files|download)"#, options: .regularExpression) != nil
    }

    /// Lowercased words ≥ 3 letters, camelCase / snake_case / kebab split, simple plural folding.
    public static func of(_ s: String) -> [String] {
        let spaced = s.replacingOccurrences(of: #"([a-z])([A-Z])"#, with: "$1 $2", options: .regularExpression)
        return spaced.lowercased()
            .split(whereSeparator: { !$0.isLetter })
            .flatMap { abbreviations[String($0)] ?? [String($0)] }
            .filter { $0.count >= 3 && !stop.contains($0) }
            .map(fold)
            .filter { !stop.contains($0) }   // "images" → "image" is still generic
    }

    /// Short forms people use for folder and file names.
    static var abbreviations: [String: [String]] { Vocabulary.abbreviations }

    static func fold(_ w: String) -> String {
        if w.hasSuffix("ies"), w.count > 4 { return String(w.dropLast(3)) + "y" }
        // "taxes" → "tax", "classes" → "class", "boxes", "watches", "wishes": the "es" goes too.
        for end in ["sses", "xes", "ches", "shes", "zes"] where w.hasSuffix(end) && w.count > end.count + 1 { return String(w.dropLast(2)) }
        if w.hasSuffix("s"), !w.hasSuffix("ss"), w.count > 3 { return String(w.dropLast()) }
        return w
    }

    /// "billing.figma.com" → "figma"; "drive.google.com" → "google". The service, not the host.
    public static func service(_ domain: String) -> String {
        let parts = domain.lowercased().split(separator: ".").map(String.init)
        guard parts.count >= 2 else { return domain.lowercased() }
        let generic: Set<String> = ["co", "com", "org", "net", "io", "app", "dev", "ai", "gov", "edu", "ac"]
        var i = parts.count - 2
        while i > 0, generic.contains(parts[i]) { i -= 1 }
        return parts[i]
    }
}
