import Foundation
#if canImport(FoundationModels)
import FoundationModels
#endif

/// Fixed set of categories. Each maps to a default home (see Placement).
public enum Category: String, Codable, Sendable, CaseIterable, CodingKeyRepresentable {
    case invoices = "Invoices", receipts = "Receipts", taxes = "Taxes", finance = "Finance"
    case travel = "Travel", work = "Work", school = "School", home = "Home", health = "Health", personal = "Personal"
    case photos = "Photos", screenshots = "Screenshots", videos = "Videos", music = "Music"
    case installers = "Installers", archives = "Archives", code = "Code", other = "Other"
}

/// What the brain thinks about one file, before placement and safety.
public struct Judgment: Codable, Sendable, Equatable {
    public var title: String?        // new stem, only when the name is bad
    public var category: Category
    public var topic: String?        // short group label, e.g. "Tokyo trip", used for clustering
    public var confidence: Double
    public var source: String        // "rule:<id>", "model", "heuristic"
    public var ruleFolder: String?   // set when a rule decided the folder
    public var modelDeclined: Bool? = nil   // the model was asked and gave no answer: don't ask again for this version
}

public protocol Decider: Sendable {
    var name: String { get }
    func judge(_ card: FileCard) async throws -> Judgment
    /// Only a name, asked again when `judge` gave none for a file whose name says nothing.
    func title(_ card: FileCard) async -> String?
}
extension Decider { public func title(_ card: FileCard) async -> String? { nil } }

/// Picks the decider: rules first, then the on-device model, then heuristics.
public struct Brain: Sendable {
    public let rules: RuleStore
    public let model: Decider?
    public let fallback = HeuristicDecider()

    public init(rules: RuleStore, mode: String) {
        self.rules = rules
        self.model = mode == "heuristic" ? nil : ModelDecider.makeIfAvailable()
    }

    public init(rules: RuleStore, model: Decider?) { self.rules = rules; self.model = model }

    /// Remembers judgments per file version so re-planning (and looking at siblings) costs nothing.
    public var cache: JudgmentCache?

    public var modelName: String { model?.name ?? "heuristic" }

    /// Deterministic corrections on top of any judgment (cached ones too, so fixes apply to the past).
    static func adjust(_ judgment: Judgment, _ card: FileCard) -> Judgment {
        var j = judgment
        // A model topic must come from the file itself (name, text, source). A small model otherwise
        // invents one ("Tokyo trip" for any photo) and unrelated files cluster under it.
        if j.source == "model", let t = j.topic {
            let hay = Rule.normalize(card.name + " " + (card.textSnippet ?? "") + " " + (card.sourceURL ?? ""))
            // Same subject in other words counts ("Mathematics" for a file that says "Math").
            let said = Set(Tokens.of(hay).map { Tokens.canonicalTopic($0) })
            if !Tokens.of(t).contains(where: { hay.contains($0) || said.contains(Tokens.canonicalTopic($0)) }) { j.topic = nil }
        }
        // A money label needs money in the file. Without it, coursework is School and the rest is Other.
        if j.source == "model", [.invoices, .receipts, .taxes, .finance].contains(j.category) {
            let hay = card.name + " " + (card.textSnippet ?? "")
            if hay.range(of: Vocabulary.moneyPattern, options: .regularExpression) == nil {
                let re = try! NSRegularExpression(pattern: Vocabulary.schoolPattern)
                let words = Set(re.matches(in: hay, range: NSRange(hay.startIndex..., in: hay)).map { (hay as NSString).substring(with: $0.range).lowercased() })
                let named = Subjects.of(card.stem) != nil && !FolderMap.codes(card.stem).isEmpty   // "Math 183 Problem Book"
                let school = named || !words.isEmpty && (words.count >= 2 || !FolderMap.codes(String(hay.prefix(300))).isEmpty
                    || Subjects.of(card.stem + " " + (j.topic ?? "")) != nil)
                j.category = school ? .school : .other
                j.confidence = min(j.confidence, school ? 0.8 : 0.5)
            }
        }
        // "Finance" is the model's catch-all for paper with an amount on it. If the file says what it is at the top, believe the file.
        if j.source == "model", j.category == .finance {
            if let said = Self.saysItIs(card) { j.category = said }
        }
        // The person's own resume / transcript / ID is a personal record, whatever the model called it.
        let s = card.stem.lowercased()
        if j.category != .personal, ["resume", "résumé", "transcript", "passport", "i-20", "i20", "visa", "birth certificate"].contains(where: s.contains),
           Owner.names.contains(where: { HeuristicDecider.spaced(card.stem).contains(" " + $0 + " ") }) {
            j.category = .personal
        }
        // Personal means the person's own records. Someone else's resume is not; group those by topic.
        // (IDs, passports and visas stay Personal whoever they belong to: those are family records.)
        let isID = (card.name + " " + (card.textSnippet ?? "").prefix(300)).range(of: Vocabulary.idPattern, options: .regularExpression) != nil
        if j.category == .personal, !isID, Owner.belongsToSomeoneElse(card) {
            j.category = .other
            let s = card.stem.lowercased()
            j.topic = s.contains("resume") || s.contains("cv") || (card.textSnippet ?? "").lowercased().contains("resume") ? "Resumes" : j.topic
        }
        return j
    }

    /// What a paper calls itself, in its name or first lines ("INVOICE INV-2291…").
    static func saysItIs(_ card: FileCard) -> Category? {
        let head = HeuristicDecider.spaced(card.stem + " " + String((card.textSnippet ?? "").prefix(120)))
        return Vocabulary.documentKinds.first { $0.phrases.contains { HeuristicDecider.hasWords(head, $0) } }?.kind
    }

    public func judge(_ card: FileCard) async -> Judgment {
        if let rule = rules.firstMatch(card) {
            var j = fallback.heuristic(card)
            j.title = rule.renamed(card) ?? (card.nameBadness >= NameQuality.renameThreshold ? j.title : nil)
            j.confidence = 1
            j.source = "rule:\(rule.id)"
            j.ruleFolder = rule.toFolder
            return j
        }
        // Screenshots are known for sure and their names already say when: no model, no rename.
        if FileInspector.isScreenCapture(card) {
            return Judgment(title: nil, category: .screenshots, topic: nil, confidence: 0.95, source: "screenshot")
        }
        // A guess made without the model (Apple Intelligence off or still downloading) is redone once it is here.
        if let hit = cache?.get(card), !(hit.source == "heuristic" && model != nil && hit.modelDeclined != true) { return Self.adjust(hit, card) }
        var j: Judgment
        if let model, let m = try? await model.judge(card) { j = m } else {
            j = fallback.heuristic(card)
            if let model {
                j.modelDeclined = true
                // It wouldn't sort the file, but it may still name it: "Lyft Receipt" beats "Receipt – 2026-12-02".
                if card.nameBadness >= NameQuality.renameThreshold, card.kind != .image, card.kind != .video, (card.textSnippet ?? "").count >= 20,
                   let named = NameQuality.usableTitle(await model.title(card), replacing: card) { j.title = named }
            }
        }
        j.title = NameQuality.usableTitle(j.title, replacing: card)
        // The model sometimes sorts a file but forgets to name it: ask once more, for the name alone.
        if j.title == nil, j.source == "model", card.nameBadness >= NameQuality.renameThreshold, card.kind != .image, card.kind != .video,
           (card.textSnippet ?? "").count >= 20 {
            j.title = NameQuality.usableTitle(await model?.title(card), replacing: card)
        }
        cache?.put(card, j)
        return Self.adjust(j, card)
    }
}

// MARK: - Heuristic (no model)

public struct HeuristicDecider: Decider {
    public var name: String { "heuristic" }
    public init() {}
    public func judge(_ card: FileCard) async throws -> Judgment { heuristic(card) }

    /// Whole words or phrases only ("irs" is not in "first", "rent" not in "current", "paid" not in "unpaid").
    static let keywordCategories: [(Category, [String])] = [
        (.invoices, ["invoice", "bill to", "amount due", "factura"]),
        (.receipts, ["receipt", "order confirmation", "thank you for your order", "payment received"]),
        (.taxes, ["w-2", "w2", "1099", "tax return", "irs", "1040", "tax form"]),
        (.finance, ["bank statement", "account statement", "statement period", "brokerage", "payout", "account balance", "ending balance"]),
        (.travel, ["boarding pass", "itinerary", "flight", "hotel", "reservation", "eticket", "booking confirmation"]),
        (.home, ["lease", "rent", "landlord", "mortgage", "utility bill"]),
        (.health, ["patient", "prescription", "medical", "insurance claim", "lab results"]),
        (.personal, ["resume", "résumé", "curriculum vitae", "academic transcript", "official transcript", "unofficial transcript",
                     "transcript of records", "passport", "driver license", "driver's license", "birth certificate", "social security",
                     "visa letter", "visa application", "degree audit", "diploma", "id card"]),
        (.school, ["syllabus", "assignment", "homework", "lecture", "thesis", "midterm", "final exam", "quiz", "problem set"]),
        (.work, ["roadmap", "meeting notes", "proposal", "contract", "offer letter", "agenda"]),
    ]

    /// Does `text` contain `phrase` as whole words? Case and punctuation don't matter ("W-2" = "w 2").
    static func hasWords(_ spacedText: String, _ phrase: String) -> Bool {
        spacedText.contains(spaced(phrase))
    }
    static func spaced(_ s: String) -> String {
        " " + s.lowercased().replacingOccurrences(of: #"[^\p{L}\p{N}]+"#, with: " ", options: .regularExpression).trimmingCharacters(in: .whitespaces) + " "
    }

    public func heuristic(_ card: FileCard) -> Judgment {
        let hay = (card.name + " " + (card.textSnippet ?? "") + " " + (card.sourceURL ?? "")).lowercased()
        var category: Category
        var confidence = 0.5
        switch card.kind {
        case .installer: category = .installers; confidence = 0.9
        case .archive: category = .archives; confidence = 0.6
        case .video:
            let rec = card.stem.lowercased().hasPrefix("screen recording")
            category = rec ? .screenshots : .videos; confidence = rec ? 0.9 : 0.7
        case .audio: category = .music; confidence = 0.7
        case .code: category = .code; confidence = 0.6
        case .image:
            let isShot = card.stem.lowercased().hasPrefix("screenshot") || card.stem.lowercased().hasPrefix("screen shot")
            category = isShot ? .screenshots : .photos; confidence = isShot ? 0.9 : 0.6
        default:
            category = .other
            let words = Self.spaced(hay)
            if let hit = Self.keywordCategories.first(where: { $0.1.contains { Self.hasWords(words, $0) } }) {
                category = hit.0; confidence = 0.75
            }
        }
        var title: String?
        if card.nameBadness >= NameQuality.renameThreshold {
            title = Self.titleGuess(card, category: category)
        }
        return Judgment(title: title, category: category, topic: nil, confidence: confidence, source: "heuristic")
    }

    /// Best-effort readable name without a model: category + source + date.
    static func titleGuess(_ card: FileCard, category: Category) -> String? {
        // A receipt is from the day printed on it, not the day it was downloaded.
        let date = DateFormatter.neatly("yyyy-MM-dd").string(from: PaperDate.of(card, category: category) ?? card.created ?? card.modified ?? Date())
        if card.kind == .image, category == .screenshots { return nil } // screenshot names carry the date already
        // Not the file's first line: without a model that is often a name, a birth date or a diagnosis
        // ("Patient Maria Gonzalez DOB..."), which doesn't belong in a file name.
        var parts: [String] = []
        if category != .other { parts.append(category.rawValue.hasSuffix("s") ? String(category.rawValue.dropLast()) : category.rawValue) }
        if let d = card.sourceDomain { let s = Tokens.service(d); parts.insert(s.prefix(1).uppercased() + s.dropFirst(), at: 0) }
        if parts.isEmpty { return nil }
        parts.append(date)
        return NameQuality.sanitize(parts.joined(separator: " – "))
    }
}

// MARK: - On-device model (Apple Foundation Models)

public enum ModelDecider {
    public static func makeIfAvailable() -> Decider? {
        #if canImport(FoundationModels)
        if case .available = SystemLanguageModel.default.availability { return FoundationDecider() }
        #endif
        return nil
    }

    public static var availability: String {
        #if canImport(FoundationModels)
        switch SystemLanguageModel.default.availability {
        case .available: return "available"
        case .unavailable(let reason): return "unavailable: \(reason)"
        }
        #else
        return "unavailable: FoundationModels not in SDK"
        #endif
    }

    static func prompt(_ card: FileCard) -> String {
        var lines = ["File name: \(card.name)", "Kind: \(card.kind.rawValue)"]
        if let s = card.sourceURL { lines.append("Downloaded from: \(s)") }
        if let d = card.created { lines.append("Created: \(DateFormatter.neatly("yyyy-MM-dd").string(from: d))") }
        if let t = card.textSnippet { lines.append("Text: \(t.prefix(900))") }
        if !card.labels.isEmpty { lines.append("Image shows: \(card.labels.joined(separator: ", "))") }
        lines.append("Name quality (0 good, 1 meaningless): \(String(format: "%.2f", card.nameBadness))")
        return lines.joined(separator: "\n")
    }

    static let instructions = """
    You sort a person's downloaded files on their Mac. For each file, decide a category, a short topic, \
    and, only if the current name is meaningless, a clear human title. Titles look like \
    "Figma Invoice – Dec 2026", "Boarding Pass – SFO to HND – Dec 22" or "Lease – 221 Mission St": \
    who or what, then the key detail (month, place, number) when the text has it. Title Case. \
    No file extension. Never invent facts that are not in the name, source or text. \
    Finance is about money (statements, payouts, budgets), not products or designs that mention payments. \
    Data exports, spreadsheets of non-money data, code, config and web pages are Work or Other. \
    Lectures, exams, homework, syllabi and study notes are School. \
    Personal = records about the person: resume/CV, transcripts, degree audits, IDs, passports, visas, \
    certificates. School = coursework; its topic is the subject or course, e.g. "Chemistry" or "CS 161". \
    Topics are short and reusable across files (a subject, client, trip or project), never a file's own title. \
    Confidence is how sure you are about the category (0 to 1).
    """
}

#if canImport(FoundationModels)
@Generable
struct ModelJudgment {
    @Guide(description: "One of: Invoices, Receipts, Taxes, Finance, Travel, Work, School, Home, Health, Personal, Photos, Screenshots, Videos, Music, Installers, Archives, Code, Other")
    var category: String
    @Guide(description: "A short clear title, at most 6 words, without extension, if the current name is meaningless, else empty")
    var title: String
    @Guide(description: "2-3 word topic taken from this file's own name or text (a course, project, trip or company it names). Empty unless the file itself says it.")
    var topic: String
    @Guide(description: "Confidence in the category, 0 to 1")
    var confidence: Double
}

@Generable
struct ModelTitle {
    @Guide(description: "What this document is, as a file name of 2 to 6 words: who or what, then the key detail (place, month, number). Only facts from the text. No extension.")
    var title: String
}

struct FoundationDecider: Decider {
    var name: String { "apple-foundation-model" }

    func title(_ card: FileCard) async -> String? {
        guard let text = card.textSnippet else { return nil }
        let session = LanguageModelSession(instructions: "You name a person's documents so they can find them later, like \"Boarding Pass – SFO to HND\" or \"Lease – 221 Mission St\". Never invent facts.")
        return (try? await session.respond(to: "Text: \(text.prefix(900))", generating: ModelTitle.self))?.content.title
    }

    func judge(_ card: FileCard) async throws -> Judgment {
        let session = LanguageModelSession(instructions: ModelDecider.instructions)
        let response = try await session.respond(to: ModelDecider.prompt(card), generating: ModelJudgment.self)
        let m = response.content
        let category = Category.allCases.first { $0.rawValue.lowercased() == m.category.lowercased() } ?? .other
        let wantsRename = card.nameBadness >= NameQuality.renameThreshold
        let title = NameQuality.sanitize(m.title)
        let topic = NameQuality.sanitize(m.topic, maxLength: 40)
        return Judgment(
            title: wantsRename && !title.isEmpty ? title : nil,
            category: category,
            topic: topic.isEmpty ? nil : topic,
            confidence: max(0, min(1, m.confidence)),
            source: "model")
    }
}
#endif
