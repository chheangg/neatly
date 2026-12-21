import Foundation

/// Everything Neatly knows about words, in one place. Logic lives elsewhere; this is data.
/// Keep it general: nothing here should be about one person's school, job or folders. Person-specific
/// words go in `<home>/vocabulary.json` (see `Vocabulary.load`), which anyone or any agent can edit.
public enum Vocabulary {
    /// Words that say nothing about a file ("final", "copy", "img").
    nonisolated(unsafe) public static var stopwords: Set<String> = ["the", "and", "for", "with", "from", "your", "you", "this", "that", "copy", "final", "new", "file", "files", "document", "download", "untitled", "img", "dsc", "pdf", "png", "jpg", "jpeg", "doc", "docx", "screenshot", "screen", "shot", "page", "of", "at", "to", "in", "on", "a", "an", "my",
        "image", "photo", "picture", "pic", "docs", "misc", "stuff", "other", "folder", "export", "output", "assets", "temp", "old", "version", "draft", "scan", "attachment", "message"]

    /// Sites that only carry files (chat, mail, cloud, LMS, CDNs): where a file came through says nothing about it. Hosts shaped like cdn/static/storage count too (Tokens.isCarrier).
    nonisolated(unsafe) public static var carriers: Set<String> = ["discordapp", "discord", "googleusercontent", "google", "drive", "dropbox", "dropboxusercontent",
        "wetransfer", "box", "onedrive", "sharepoint", "live", "icloud", "apple", "slack", "slack-edge", "whatsapp", "telegram",
        "messenger", "facebook", "fbcdn", "mail", "gmail", "outlook", "yahoo", "amazonaws", "cloudfront", "github", "githubusercontent",
        "localhost", "file", "blob", "data", "licdn", "linkedin", "twimg", "twitter", "cdninstagram", "instagram", "tiktokcdn",
        "instructure", "canvas", "gradescope", "piazza", "edstem", "notion", "figma-alpha-api", "imgur", "redd", "reddit",
        "wikimedia", "slack-files", "zoom", "docusign", "adobe", "scribd", "unsplash", "pexels"]

    /// Same subject, different words ("mathematics" → "math"). Keys are folded (singular) forms.
    nonisolated(unsafe) public static var synonyms: [String: String] = [
        "mathematic": "math", "maths": "math", "statistic": "stat", "stats": "stat", "calculu": "calc", "calculus": "calc",
        "computer science": "cs", "comp sci": "cs", "economic": "econ", "economics": "econ", "biology": "bio", "chemistry": "chem",
        "physics": "phys", "physic": "phys", "psychology": "psych", "english": "engl", "philosophy": "phil", "accounting": "acct",
        "photo": "photo", "pic": "photo", "picture": "photo", "resume": "resume", "cv": "resume", "receipt": "receipt",
    ]

    /// Short forms in names ("po" → purchase order, "hw" → homework).
    nonisolated(unsafe) public static var abbreviations: [String: [String]] = [
        "po": ["purchase", "order"], "hw": ["homework"], "inv": ["invoice"], "rfq": ["quotation"],
        "hr": ["human", "resource"], "tx": ["tax"], "rx": ["prescription"], "bk": ["book"], "lec": ["lecture"], "ppt": ["slide"],
    ]

    /// Signs a file is about money. Invoices / receipts / taxes / finance need one of these: a small model
    /// otherwise calls any spreadsheet, export or data file "Finance".
    public static let moneyPattern: String = #"(?i)([$€£¥៛]\s?\d|\d[\d,.]*\s?(usd|khr|eur|riel)\b|\b(invoice|receipt|total|subtotal|amount|price|prices|payment|paid|billing|bill to|tax|taxes|bank|statement|premium|quotation|purchase order|p\.?o\.? ?no|balance|salary|payroll|budget|expense|sales|cost|refund|transaction|usd|khr|deposit|loan|insurance|payout|revenue|account number)\b)"#
    /// Hard evidence of money: an amount, or a document that is about money by kind. Soft words ("budget",
    /// "cost", "sales") also show up in plans and reports, so they don't make a file a money record.
    public static let strongMoneyPattern: String = #"(?i)([$€£¥៛]\s?\d|\d[\d,.]*\s?(usd|khr|eur|riel)\b|\b(invoice|receipt|subtotal|amount due|bill to|tax|taxes|bank|statement|premium|payroll|salary|refund|transaction|deposit|loan|insurance|account number|purchase order)\b)"#
    /// What a paper calls itself in its first lines, for when the model only says "Finance": a lease is about a home.
    public static let documentKinds: [(kind: Category, phrases: [String])] = [
        (.home, ["lease agreement", "rental agreement", "tenancy agreement"]),
        (.invoices, ["invoice"]),
        (.receipts, ["receipt"]),
        (.taxes, ["tax return", "w-2", "w-9", "1099", "1040"]),
    ]
    /// Signs a file is coursework (used when a money label had no money in it).
    public static let schoolPattern: String = #"(?i)\b(lecture|syllabus|homework|midterm|final exam|exam|quiz|course|professor|prof\.|assignment|problem set|study guide|study sheet|discussion|semester|quarter|due date|proof|theorem|lab report|reading)\b"#

    /// Folders never treated as anyone's home (build output, Neatly's own parking).
    public static let skipFolders: Set<String> = ["node_modules", "build", "dist", ".git", "Library", "Applications", "Pods", "DerivedData", "venv", ".venv", "__pycache__", "Duplicates", "Archives", "Older versions"]

    /// Existing parents people use for a kind ("School", "Classes"…): precedent for where a group goes.
    public static let parentFolders: [Category: [String]] = [
        .school: ["school", "schoolwork", "school work", "classes", "courses", "coursework", "university", "college", "uni", "academics", "study", "studies"],
        .personal: ["personal", "personal documents", "records", "ids", "identity", "career", "resumes", "resume"],
        .work: ["work", "clients", "jobs", "projects"],
        .finance: ["finance", "finances", "money", "banking"],
        .travel: ["travel", "trips"],
        .health: ["health", "medical"],
        .taxes: ["taxes", "tax"],
        .home: ["home", "house", "housing"],
    ]

    /// A name word → the subfolder its files form when a folder gets crowded ("resume" → Resumes).
    nonisolated(unsafe) public static var groupNames: [String: String] = ["resume": "Resumes", "cv": "Resumes", "lecture": "Lectures", "slide": "Slides",
                                   "homework": "Homework", "assignment": "Homework", "exam": "Exams", "midterm": "Exams", "quiz": "Quizzes",
                                   "syllabu": "Syllabi", "invoice": "Invoices", "receipt": "Receipts", "statement": "Statements",
                                   "contract": "Contracts", "agreement": "Contracts", "passport": "IDs", "visa": "IDs", "transcript": "Transcripts"]

    /// IDs and immigration papers (too short for word matching): they group as "IDs & Visas".
    public static let idPattern: String = #"(?i)(\bi[ _-]?20\b|\bf[ _-]?1\b|\bopt\b|\bcpt\b|\bead\b|passport|\bvisa\b|driver'?s? licen[cs]e|\bssn\b|social security|green card|birth certificate)"#

    /// Words that mark a version, not a different document ("final", "updated").
    public static let statusWords: Set<String> = ["final", "finalized", "updated", "update", "draft", "revised", "revise", "revision", "latest", "new", "old", "copy", "edited", "executed"]

    /// Document types whose trailing numbers are versions (resume_8, report 3). Elsewhere a number names a different document (PO-5 vs PO-6).
    public static let revisedKinds: [String] = ["resume", "cv", "cover", "essay", "thesis", "draft", "proposal", "report", "deck", "portfolio", "manuscript"]   // not statement, paper, letter: "Statement 01" and "Statement 02" are different months

    /// School subjects and the words / course prefixes that name them.
    nonisolated(unsafe) public static var subjects: [(subject: String, words: [String])] = [
        ("Computer Science", ["computer science", "cs", "cse", "comp sci", "programming"]),
        ("Math", ["math", "maths", "mathematics", "calculus", "calc", "algebra", "geometry", "statistics", "stats", "stat"]),
        ("Anthropology", ["anthro", "anthropology", "anth"]),
        ("Biology", ["bio", "biology"]),
        ("Chemistry", ["chem", "chemistry"]),
        ("Physics", ["phys", "physics"]),
        ("Economics", ["econ", "economics"]),
        ("Psychology", ["psych", "psyc", "psychology"]),
        ("History", ["hist", "history"]),
        ("English", ["english", "engl", "writing"]),
        ("Philosophy", ["phil", "philosophy"]),
        ("Political Science", ["poli", "polisci", "political science"]),
        ("Sociology", ["soci", "sociology"]),
    ]

    /// Words in resume file names that are not a person's name.
    /// Short names that mean something: a file called "CV" or "W2" is well named.
    public static let shortWords: Set<String> = ["cv", "id", "w2", "w9", "w4", "nda", "po", "sow", "rfp", "tos", "faq", "todo", "ssn",
        "i20", "ds", "tax", "dmv", "irs", "lab", "map", "art", "cat", "dog", "mom", "dad"]

    /// Letters before a number that never make a course code.
    public static let notCourseWords: Set<String> = ["JAN", "FEB", "MAR", "MARCH", "APR", "APRIL", "MAY", "JUN", "JUNE", "JUL", "JULY",
        "AUG", "SEP", "SEPT", "OCT", "NOV", "DEC", "FY", "QTR", "TAX", "TAXES", "COVID", "CVE", "RTX", "GTX", "MP", "PHOTO", "SCAN",
        "FINAL", "DRAFT", "NOTES", "TRIP", "YEAR", "CLASS", "BATCH", "ORDER", "IPHON", "IPAD", "PIXEL", "GALAX"]

    public static let resumeWords: Set<String> = ["resume", "résumé", "cv", "curriculum", "vitae", "final", "updated", "update", "new", "copy", "google",
        "legal", "version", "my", "the", "roast", "review", "draft", "template", "latest", "old", "and", "cover", "letter", "pdf", "edited",
        // Job and field words: "Resume_Product_Designer" is the person's own resume for a role, not someone else's.
        "for", "job", "role", "position", "application", "product", "designer", "design", "graphic", "engineer", "engineering", "software",
        "developer", "development", "frontend", "backend", "fullstack", "full", "stack", "web", "mobile", "ios", "android", "data",
        "analyst", "analytics", "scientist", "science", "research", "researcher", "manager", "management", "marketing", "sales",
        "intern", "internship", "senior", "junior", "lead", "principal", "staff", "consultant", "teacher", "nurse", "accountant",
        "assistant", "director", "operations", "finance", "writer", "editor", "student", "graduate", "general", "short", "long",
        "one", "page", "english", "tech", "technical", "business", "customer", "support", "admin", "project", "program", "ux", "ui"]

    /// The person's own words, from `<home>/vocabulary.json` (merged over the defaults above). Example:
    /// {"subjects": {"Global Health": ["glhs"]}, "groupNames": {"day": "Lectures"},
    ///  "synonyms": {"bio": "biology"}, "abbreviations": {"ta": ["teaching", "assistant"]}, "carriers": ["canvas"]}
    public struct Extra: Codable, Sendable {
        public var subjects: [String: [String]]? = nil
        public var groupNames: [String: String]? = nil
        public var synonyms: [String: String]? = nil
        public var abbreviations: [String: [String]]? = nil
        public var carriers: [String]? = nil
        public var stopwords: [String]? = nil
        public init() {}
    }

    nonisolated(unsafe) static var loadedStamp: Date?? = nil
    nonisolated(unsafe) static var defaults: (subjects: [(subject: String, words: [String])], groupNames: [String: String], synonyms: [String: String],
                                              abbreviations: [String: [String]], carriers: Set<String>, stopwords: Set<String>)?
    /// Merge the person's vocabulary over the defaults. Cheap to call often: it only re-reads when the
    /// file changed (the watcher calls it in upkeep, so edits apply without a restart). A broken file is ignored.
    public static func load(from url: URL) {
        let stamp = (try? FileManager.default.attributesOfItem(atPath: url.path))?[.modificationDate] as? Date
        if let loadedStamp, loadedStamp == stamp { return }
        loadedStamp = .some(stamp)
        if let d = defaults { (subjects, groupNames, synonyms, abbreviations, carriers, stopwords) = d }
        else { defaults = (subjects, groupNames, synonyms, abbreviations, carriers, stopwords) }
        guard let d = try? Data(contentsOf: url), let x = try? JSONDecoder().decode(Extra.self, from: d) else { return }
        for (k, v) in x.subjects ?? [:] { subjects.append((k, v.map { $0.lowercased() })) }
        groupNames.merge(x.groupNames ?? [:]) { $1 }
        synonyms.merge(x.synonyms ?? [:]) { $1 }
        abbreviations.merge(x.abbreviations ?? [:]) { $1 }
        carriers.formUnion(x.carriers ?? [])
        stopwords.formUnion(x.stopwords ?? [])
    }
}
