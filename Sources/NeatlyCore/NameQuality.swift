import Foundation

/// Scores how meaningless a file name is. Only names scoring >= `renameThreshold` get renamed.
public enum NameQuality {
    /// Words that only say "a file": a name made of these says nothing about what it is.
    public static let genericWords: Set<String> = ["screenshot", "image", "photo", "picture", "document", "file", "scan", "untitled", "video", "audio", "download", "copy", "attachment", "unknown", "new"]

    public static let renameThreshold = 0.6

    /// Patterns that say nothing about the content. Order does not matter; the max wins.
    static let bad: [(String, Double)] = [
        (#"^(img|dsc|dscn|dcim|pxl|mvimg|gopr|vid|mov)[_ -]?\d+.*$"#, 0.9),
        (#"^(document|download|file|untitled|unknown|scan|image|photo|new document|attachment)( ?\(?\d+\)?)?$"#, 1.0),
        (#"^untitled.*$"#, 0.9),
        (#"^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$"#, 1.0),
        (#"^[0-9a-f_\-]{8,}$"#, 0.95),
        (#"^[\d_\-\. ]+$"#, 0.95),
        (#"^(docusign|envelope|eticket|invoice|receipt|statement)[_ -]?[a-z0-9_\-]*\d[a-z0-9_\-]*$"#, 0.8),
        (#"^(receipt|invoice|statement|order|order confirmation|confirmation|form|ticket|e-?ticket)( ?\(?\d+\)?)?$"#, 0.8),
        (#"^screenshot \d{4}-\d{2}-\d{2} at .*$"#, 0.65),
        (#"^screen shot .*$"#, 0.65),
        (#"^.*[_ -](\(\d+\)|copy|final|v\d+)$"#, 0.3),
    ]

    public static func badness(_ stem: String) -> Double {
        let s = stem.lowercased().trimmingCharacters(in: .whitespaces)
        if s.isEmpty { return 1 }
        var score = 0.0
        for (pattern, value) in bad where s.range(of: pattern, options: .regularExpression) != nil {
            score = max(score, value)
        }
        // Few real words → probably a bad name.
        // Short known words ("CV", "W2", "NDA") and non-Latin words (合同, 이력서) count: one ideograph can be a word.
        let tokens = s.split(whereSeparator: { !($0.isLetter || $0.isNumber) }).map(String.init)
        let words = tokens.filter { t in
            t.filter(\.isLetter).count >= 3 || Vocabulary.shortWords.contains(t)
                || t.unicodeScalars.contains { $0.properties.isIdeographic || (0xAC00...0xD7AF).contains($0.value) || (0x3040...0x30FF).contains($0.value) }
        }
        if words.isEmpty { score = max(score, 0.85) }
        return score
    }

    /// A proposed title worth renaming to, or nil: drops a repeated extension ("x.MOV"),
    /// titles that only echo the old name, and OCR junk (mostly 1–2 letter fragments, symbols).
    public static func usableTitle(_ title: String?, replacing card: FileCard) -> String? {
        guard var t = title.map({ sanitize($0) }), !t.isEmpty else { return nil }
        if !card.ext.isEmpty, t.lowercased().hasSuffix("." + card.ext) { t = String(t.dropLast(card.ext.count + 1)) }
        if t.lowercased().contains(card.stem.lowercased()) || t.lowercased() == card.stem.lowercased() { return nil }
        let tokens = t.split(separator: " ")
        let tiny = tokens.filter { $0.count <= 2 }.count
        let symbols = t.unicodeScalars.filter { !CharacterSet.alphanumerics.contains($0) && !" -–—.,&'()#$%".unicodeScalars.contains($0) }.count
        if tokens.count >= 6 && Double(tiny) / Double(tokens.count) > 0.35 { return nil }
        if symbols > 2 { return nil }
        let generic = Self.genericWords
        if tokens.count == 1, generic.contains(t.lowercased()) || t.count < 12 { return nil } // "Structure", "placeholder": says too little
        // Every word is a filler or a file type ("PDF File", "New Document"): no better than the old name.
        if tokens.map { $0.lowercased() }.allSatisfy({ w in generic.contains(w) || Vocabulary.stopwords.contains(w) || w.allSatisfy(\.isNumber) }) { return nil }
        // A photo named by when it was taken is already a good name.
        if card.kind == .image || card.kind == .video,
           (card.stem.range(of: #"^(IMG|VID|PXL|DSC|MVIMG)?[_ -]?\d{4}-?\d{2}-?\d{2}"#, options: .regularExpression) != nil
            || card.stem.range(of: #"^(IMG|VID|PXL|DSC|DSCN|DSCF|MVIMG|GOPR|GX|DJI|P)[_ -]?\d{3,}( \(\d+\)| \d)?$"#, options: [.regularExpression, .caseInsensitive]) != nil) { return nil }
        // (Camera names like IMG_5566 are how photos are named; a guess from what's in the picture is worse.)
        if badness(t) >= renameThreshold { return nil }
        // The person's own name says whose file it is, not what it is ("Sam Rivera.docx" for a cover letter).
        let me = Set(Owner.names.flatMap { $0.lowercased().split(separator: " ").map(String.init) })
        if !me.isEmpty, tokens.allSatisfy({ me.contains($0.lowercased()) }) { return nil }
        return t
    }

    /// A folder name from a topic: short (at most 3 words, 28 characters), like a person would name it.
    public static func folderName(_ topic: String) -> String {
        var words = sanitize(topic).split(separator: " ").prefix(3).map(String.init)
        while words.count > 1, ["for", "of", "and", "the", "in", "to", "&", "-", "–"].contains(words.last!.lowercased()) { words.removeLast() }
        return String(words.joined(separator: " ").prefix(28)).trimmingCharacters(in: .whitespaces)
    }

    /// Make a model-proposed title safe and tidy for the file system.
    public static func sanitize(_ title: String, maxLength: Int = 50) -> String {
        var t = title.replacingOccurrences(of: #"[/:\\\n\r\t]"#, with: " ", options: .regularExpression)
        t = t.replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
            .trimmingCharacters(in: CharacterSet(charactersIn: " .-_"))
        // "December 9, 2026" → "December 2026": a full date with a comma makes a long, awkward file name.
        t = t.replacingOccurrences(of: #"\b(January|February|March|April|May|June|July|August|September|October|November|December|Jan|Feb|Mar|Apr|Jun|Jul|Aug|Sep|Sept|Oct|Nov|Dec)\.? \d{1,2}(st|nd|rd|th)?, (\d{4})\b"#, with: "$1 $3", options: .regularExpression)
        if t.count > maxLength {
            // Cut at a word, then drop a dangling clause ("…Homework 10 Graph theory, trees" → "…Homework 10 Graph theory").
            var cut = String(t.prefix(maxLength))
            if let space = cut.lastIndex(of: " ") { cut = String(cut[..<space]) }
            if let comma = cut.lastIndex(of: ","), cut.distance(from: cut.startIndex, to: comma) >= 15 { cut = String(cut[..<comma]) }
            t = cut.trimmingCharacters(in: CharacterSet(charactersIn: " ,;-–"))
            // Never end on a joiner ("…Internship at").
            var words = t.split(separator: " ").map(String.init)
            while words.count > 2, ["at", "for", "of", "and", "the", "in", "to", "on", "with", "a", "an", "&", "from", "by"].contains(words.last!.lowercased()) { words.removeLast() }
            t = words.joined(separator: " ")
        }
        return t
    }
}

/// The date printed on a money paper (receipt, invoice, statement). Only those: a date in other papers can be a
/// birth date, which doesn't belong in a file name. "12/05/2026" is skipped: day and month can't be told apart.
public enum PaperDate {
    static let kinds: Set<Category> = [.receipts, .invoices, .finance]
    private static let month = "(Jan|Feb|Mar|Apr|May|Jun|Jul|Aug|Sep|Oct|Nov|Dec)[a-z]*"
    private static let shapes = [(#"\b"# + month + #"\.? (\d{1,2})(?:st|nd|rd|th)?,? (20\d{2})\b"#, [1, 2, 3]),
                                 (#"\b(\d{1,2}) "# + month + #"\.?,? (20\d{2})\b"#, [2, 1, 3]),
                                 (#"\b(20\d{2})-(\d{2})-(\d{2})\b"#, [2, 3, 1])]

    static func of(_ card: FileCard, category: Category) -> Date? {
        guard kinds.contains(category), let text = card.textSnippet.map({ String($0.prefix(600)) }) else { return nil }
        let ns = text as NSString
        var best: (at: Int, date: Date)?
        for (pattern, order) in shapes {
            guard let m = try! NSRegularExpression(pattern: pattern, options: .caseInsensitive).firstMatch(in: text, range: NSRange(location: 0, length: ns.length)),
                  m.range.location < best?.at ?? .max else { continue }
            let part = order.map { ns.substring(with: m.range(at: $0)) }
            let months = ["jan", "feb", "mar", "apr", "may", "jun", "jul", "aug", "sep", "oct", "nov", "dec"]
            guard let mo = Int(part[0]) ?? months.firstIndex(of: part[0].prefix(3).lowercased()).map({ $0 + 1 }),
                  let day = Int(part[1]), let year = Int(part[2]) else { continue }
            let c = DateComponents(calendar: Calendar(identifier: .gregorian), timeZone: .current, year: year, month: mo, day: day, hour: 12)
            if c.isValidDate, let d = c.date { best = (m.range.location, d) }
        }
        return best?.date
    }

    /// "Lyft Receipt Dec 2026" → "Lyft Receipt Dec 2 2026"; "Lyft Receipt" → "Lyft Receipt – Dec 2 2026". Nil when the date adds nothing.
    static func tellApart(_ title: String, card: FileCard, category: Category) -> String? {
        guard let date = of(card, category: category), title.range(of: #"\d{4}-\d{2}-\d{2}"#, options: .regularExpression) == nil else { return nil }
        let full = DateFormatter.neatly("MMM d yyyy").string(from: date)
        let named = title.replacingOccurrences(of: #"(?i)\b"# + month + #"\.?( \d{1,2},?)? 20\d{2}\b"#, with: full, options: .regularExpression)
        let out = named == title && !title.contains(full) ? "\(title) – \(full)" : named
        return out == title ? nil : out
    }
}
