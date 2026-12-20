import Foundation
import NaturalLanguage

/// Who owns this Mac, from the account (full name and short name). Used only on-device to tell the
/// person's own records ("sam_resume_8") from other people's ("Maria Santos - Legal Resume").
public enum Owner {
    /// Lowercased name parts of 3+ letters. Override with NEATLY_OWNER for tests.
    public static var names: Set<String> {
        if let forced = ProcessInfo.processInfo.environment["NEATLY_OWNER"] { return split(forced) }
        return split(NSFullUserName() + " " + NSUserName()).union(inferred)
    }

    static func split(_ s: String) -> Set<String> {
        Set(s.lowercased().split(whereSeparator: { !$0.isLetter }).map(String.init).filter { $0.count >= 3 })
    }

    /// People often go by another name than their account ("Sam" on resumes, "Park Samuel Lee" on the Mac).
    /// The name on several different versions of a resume is the owner's. Read once per process.
    static let inferred: Set<String> = {
        let home = FileManager.default.homeDirectoryForCurrentUser
        var stems: Set<String> = []
        for root in ["Documents", "Downloads", "Desktop"] {
            let base = home.appendingPathComponent(root)
            let level1 = (try? FileManager.default.contentsOfDirectory(at: base, includingPropertiesForKeys: nil)) ?? []
            let level2 = level1.flatMap { (try? FileManager.default.contentsOfDirectory(at: $0, includingPropertiesForKeys: nil)) ?? [] }
            for u in level1 + level2 {
                let s = u.deletingPathExtension().lastPathComponent.lowercased()
                guard s.contains("resume") || s.contains(" cv") || s.hasPrefix("cv") else { continue }
                stems.insert(s.replacingOccurrences(of: #"\s*\(\d+\)$"#, with: "", options: .regularExpression))
            }
        }
        var counts: [String: Int] = [:]
        for s in stems { for w in Set(s.split(whereSeparator: { !$0.isLetter }).map(String.init)) where w.count >= 3 && !resumeWords.contains(w) { counts[w, default: 0] += 1 } }
        let ranked = counts.sorted { $0.value > $1.value }
        guard let top = ranked.first, top.value >= 3, top.value >= 2 * (ranked.dropFirst().first?.value ?? 0) else { return [] }
        return [top.key]
    }()

    static var resumeWords: Set<String> { Vocabulary.resumeWords }

    /// Does this file name or open with someone else's name (and not the owner's)?
    public static func belongsToSomeoneElse(_ card: FileCard) -> Bool {
        let mine = names
        let stem = card.stem.replacingOccurrences(of: #"[_\-.]+"#, with: " ", options: .regularExpression)
        let text = stem + ". " + String((card.textSnippet ?? "").prefix(200))
        let words = HeuristicDecider.spaced(text)
        if mine.contains(where: { words.contains(" " + $0 + " ") }) { return false }   // "dan" is not in "daniel"
        // A resume named with any other word than resume-words ("Daniel_Resume_v10") is someone's resume.
        let lower = stem.lowercased()
        if lower.contains("resume") || lower.contains("résumé") || lower.split(separator: " ").contains("cv") {
            if lower.split(whereSeparator: { !$0.isLetter }).map(String.init).contains(where: { $0.count >= 3 && !resumeWords.contains($0) }) { return true }
        }
        let tagger = NLTagger(tagSchemes: [.nameType])
        tagger.string = text
        var other = false
        tagger.enumerateTags(in: text.startIndex..<text.endIndex, unit: .word, scheme: .nameType, options: [.omitPunctuation, .omitWhitespace, .joinNames]) { tag, _ in
            if tag == .personalName { other = true }
            return !other
        }
        return other
    }
}
