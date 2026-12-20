import Foundation
#if canImport(FoundationModels)
import FoundationModels
#endif

/// "Tell Neatly": one sentence ("Global Health stuff goes in School") → a rule draft the person can
/// check before saving. For people who don't use an AI agent; agents can use `add_rule` directly.
/// On-device model when available, a simple sentence parser otherwise. Words are matched in file
/// names and text (`Rule.textContains`); the folder is resolved against the person's own folders.
public struct TellDraft: Codable, Sendable {
    public var understood: String        // plain sentence of what Neatly will do
    public var words: [String]
    public var folder: String            // ~ path
    public var folderExists: Bool
    public var rule: Rule
}

public enum Tell {
    struct Parsed { var words: [String]; var folder: String; var from: String? = nil }

    static let filler: Set<String> = ["stuff", "files", "file", "material", "materials", "things", "thing", "anything", "everything",
                                      "all", "about", "my", "the", "any", "related", "to", "docs", "documents", "for", "of", "from",
                                      "class", "course", "please", "always", "that", "mention", "mentions", "with", "named", "called",
                                      "in", "into", "inside", "on", "at", "go", "goes", "should", "be", "is", "are"]

    /// Sentence shapes: "put X in Y", "X goes/belongs in Y", "X → Y".
    static func heuristic(_ text: String) -> Parsed? {
        let t = text.trimmingCharacters(in: .whitespacesAndNewlines).trimmingCharacters(in: CharacterSet(charactersIn: ".!"))
        let patterns = [#"(?i)^(?:please\s+)?(?:always\s+)?(?:put|move|file|keep|send|store)\s+(.+?)\s+(?:in|into|to|under|inside)\s+(.+)$"#,
                        #"(?i)^(.+?)\s+(?:should\s+)?(?:always\s+)?(?:goes|go|belongs?|lives?)\s+(?:in|into|to|under|inside|with)\s+(.+)$"#,
                        #"(?i)^(.+?)\s*(?:->|→|=>)\s*(.+)$"#]
        // "Everything in Documents/photo goes into Documents/photos", "move all files from Downloads/old to Archive":
        // the files are named by where they are, not by what they say.
        let fromShapes = [#"(?i)^(?:please\s+)?(?:move|put|send)?\s*(?:everything|all(?:\s+(?:the\s+)?(?:files|stuff|things))?|(?:the\s+)?files|anything|whatever(?:\s+is)?)\s+(?:that's\s+|that\s+is\s+)?(?:in|from|inside|under)\s+(?:my\s+|the\s+)?(.+?)(?:\s+folder)?,?\s+(?:should\s+)?(?:goes|go|belongs?|moves?|to|into|in)\s+(?:in\s+|into\s+|to\s+|inside\s+)?(?:my\s+|the\s+)?(.+?)(?:\s+folder)?$"#]
        for p in fromShapes {
            guard let re = try? NSRegularExpression(pattern: p),
                  let m = re.firstMatch(in: t, range: NSRange(t.startIndex..., in: t)),
                  let a = Range(m.range(at: 1), in: t), let b = Range(m.range(at: 2), in: t) else { continue }
            let from = String(t[a]).trimmingCharacters(in: .whitespaces), to = String(t[b]).trimmingCharacters(in: .whitespaces)
            if !from.isEmpty, !to.isEmpty { return Parsed(words: [], folder: to, from: from) }
        }
        for p in patterns {
            guard let re = try? NSRegularExpression(pattern: p),
                  let m = re.firstMatch(in: t, range: NSRange(t.startIndex..., in: t)),
                  let a = Range(m.range(at: 1), in: t), let b = Range(m.range(at: 2), in: t) else { continue }
            let words = phrases(String(t[a]))
            var folder = String(t[b]).trimmingCharacters(in: .whitespaces)
            for prefix in ["my ", "the ", "a "] where folder.lowercased().hasPrefix(prefix) { folder = String(folder.dropFirst(prefix.count)) }
            if folder.lowercased().hasSuffix(" folder") { folder = String(folder.dropLast(7)) }
            guard !words.isEmpty, !folder.isEmpty else { return nil }
            return Parsed(words: words, folder: folder)
        }
        return nil
    }

    /// "GLHS and Global Health files" → ["glhs", "global health"].
    static func phrases(_ s: String) -> [String] {
        s.lowercased()
            .replacingOccurrences(of: #"\s*(,|\band\b|\bor\b|&|/)\s*"#, with: "|", options: .regularExpression)
            .split(separator: "|")
            .map { $0.split(separator: " ").filter { !filler.contains(String($0)) }.joined(separator: " ").trimmingCharacters(in: .punctuationCharacters) }
            .filter { $0.count >= 2 && !Vocabulary.stopwords.contains($0) }
    }

    #if canImport(FoundationModels)
    @Generable
    struct ModelTell {
        @Guide(description: "Lowercase words or short phrases that would appear in the names or text of the files the person means, including abbreviations or course codes they mention. Not generic words like files, stuff, documents.")
        var words: [String]
        @Guide(description: "The destination folder exactly as the person named it, e.g. 'School' or 'Work/Clients' or 'Taxes'")
        var folder: String
    }
    #endif

    static func understand(_ text: String, useModel: Bool) async -> Parsed? {
        if let h = heuristic(text), h.from != nil { return h }   // "everything in X → Y" is exact; no model guess needed
        #if canImport(FoundationModels)
        if useModel, case .available = SystemLanguageModel.default.availability {
            let session = LanguageModelSession(instructions: "The person describes where some of their files should go on their Mac. Extract which files (as words found in them) and the destination folder.")
            if let r = try? await session.respond(to: text, generating: ModelTell.self).content {
                let words = r.words.flatMap(phrases)
                if !words.isEmpty, !r.folder.trimmingCharacters(in: .whitespaces).isEmpty {
                    // The parser is exact when the sentence has a clear shape; the model fills gaps.
                    if let h = heuristic(text) { return Parsed(words: Array(NSOrderedSet(array: h.words + words)) as? [String] ?? h.words, folder: h.folder) }
                    return Parsed(words: words, folder: r.folder)
                }
            }
        }
        #endif
        return heuristic(text)
    }

    /// The person's subject words widen the match: "global health" also finds "glhs" files.
    static func expand(_ words: [String]) -> (words: [String], subject: String?) {
        var out = words
        var subject: String?
        for (name, ws) in Vocabulary.subjects where ws.contains(where: { w in words.contains(where: { $0 == w || $0 == name.lowercased() }) }) || words.contains(name.lowercased()) {
            subject = subject ?? name
            out += ws.filter { $0.count >= 3 }
        }
        return (Array(NSOrderedSet(array: out)) as? [String] ?? out, subject)
    }

    /// "passes" → "pass", "boxes" → "box", "policies" → "policy", "resumes" → "resume"; short words and "ss" stay.
    static func singular(_ w: String) -> String {
        guard w.count > 4, w.hasSuffix("s"), !w.hasSuffix("ss") else { return w }
        if w.hasSuffix("ies"), w.count > 4 { return String(w.dropLast(3)) + "y" }
        for end in ["sses", "shes", "ches", "xes", "zes"] where w.hasSuffix(end) { return String(w.dropLast(2)) }
        return String(w.dropLast())
    }

    public static func draft(_ text: String, settings: Settings, useModel: Bool = true, actor: String = "you") async throws -> TellDraft {
        guard let parsed = await understand(text, useModel: useModel) else {
            throw NeatlyError.badArgument("Try a sentence like “receipts go in Finance”.")
        }
        if let from = parsed.from {
            let (src, srcExists) = resolve(from, words: [], subject: nil, settings: settings, exact: true)
            guard srcExists else { throw NeatlyError.badArgument("I couldn't find a folder called “\(from)”. Try its path, like ~/Documents/photo.") }
            let (folder, exists) = resolve(parsed.folder, words: [], subject: nil, settings: settings, exact: true)
            guard canonical(src) != canonical(folder), !canonical(folder).hasPrefix(canonical(src) + "/") else {
                throw NeatlyError.badArgument("That folder is inside “\(from)”. Pick a destination outside it.")
            }
            let rule = Rule(id: "r" + String(UUID().uuidString.prefix(5)).lowercased(), description: text.trimmingCharacters(in: .whitespacesAndNewlines),
                            fromFolder: tilde(src), toFolder: tilde(folder), enabled: true, createdBy: actor, created: Date())
            return TellDraft(understood: "Everything in \(tilde(src)) goes to \(tilde(folder))\(exists ? "" : " (new folder)")",
                             words: [], folder: tilde(folder), folderExists: exists, rule: rule)
        }
        // The destination's own words aren't about the files ("… goes in School" ≠ files mentioning school).
        let folderWords = Set(parsed.folder.lowercased().split(whereSeparator: { $0 == "/" || $0 == " " }).map { Tokens.canonicalTopic(String($0)) })
        let stripped = parsed.words.map { $0.split(separator: " ").filter { !folderWords.contains(Tokens.canonicalTopic(String($0))) }.joined(separator: " ") }
            .filter { $0.count >= 2 }
        // Keep phrases whole: "global health" stays, a lone "health" from it would match far too much.
        let phrases = stripped.filter { $0.contains(" ") }
        let picked = Array(NSOrderedSet(array: stripped.filter { w in w.contains(" ") || !phrases.contains { $0.split(separator: " ").contains(Substring(w)) } })) as? [String] ?? stripped
        guard !picked.isEmpty else { throw NeatlyError.badArgument("Which files? Try “receipts go in Finance”.") }
        // Plurals: "resumes" also finds resume_8.pdf.
        let names = Set(text.split(separator: " ").filter { $0.first?.isUppercase == true }.map { $0.lowercased() })   // "Brightline" is a name
        let singular = picked.compactMap { w -> String? in
            guard !names.contains(w) else { return nil }
            let one = w.split(separator: " ").map { Self.singular(String($0)) }.joined(separator: " ")   // "boarding passes" → "boarding pass"
            return one == w ? nil : one
        }
        let (words, subject) = expand(Array(NSOrderedSet(array: picked + singular)) as? [String] ?? picked)
        let (folder, exists) = resolve(parsed.folder, words: words, subject: subject, settings: settings)
        let rule = Rule(id: "r" + String(UUID().uuidString.prefix(5)).lowercased(), description: text.trimmingCharacters(in: .whitespacesAndNewlines),
                        sourceContains: nil, nameMatches: nil, extensions: nil, textContains: words, kind: nil,
                        toFolder: tilde(folder), renameTo: nil, enabled: true, createdBy: actor, created: Date())
        let quoted = words.prefix(4).map { "“\($0)”" }.joined(separator: " or ")
        return TellDraft(understood: "Files mentioning \(quoted) go to \(tilde(folder))\(exists ? "" : " (new folder)")",
                         words: words, folder: tilde(folder), folderExists: exists, rule: rule)
    }

    /// "School" → the person's existing School folder; if it holds subject folders, the matching one
    /// (or a new one named after the subject). "~/…" and absolute paths are taken as given.
    static func resolve(_ said: String, words: [String], subject: String?, settings: Settings, exact: Bool = false) -> (String, Bool) {
        let fm = FileManager.default
        func isDir(_ p: String) -> Bool { var d: ObjCBool = false; return fm.fileExists(atPath: p, isDirectory: &d) && d.boolValue }
        if said.hasPrefix("~") || said.hasPrefix("/") { let p = NeatlyCore.expand(said); return (p, isDir(p)) }
        var parts = said.split(separator: "/").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        guard !parts.isEmpty else { return (settings.documentsDir, true) }
        let first = parts.removeFirst()
        var base = find(first, settings: settings) ?? (settings.documentsDir as NSString).appendingPathComponent(first)
        let explicit = exact || !parts.isEmpty
        for p in parts {
            // Their spelling of an existing folder: "photos" is their "Photos", and "Photo" is too (one plural apart).
            let kids = ((try? fm.contentsOfDirectory(atPath: base)) ?? []).filter { !$0.hasPrefix(".") && isDir((base as NSString).appendingPathComponent($0)) }
            let have = kids.first { $0.lowercased() == p.lowercased() } ?? kids.first { Tokens.canonicalTopic($0.lowercased()) == Tokens.canonicalTopic(p.lowercased()) }
            base = (base as NSString).appendingPathComponent(have ?? p)
        }
        if !explicit, isDir(base) {
            let subdirs = ((try? fm.contentsOfDirectory(atPath: base)) ?? []).filter { !$0.hasPrefix(".") && isDir((base as NSString).appendingPathComponent($0)) }
            let wanted = Set(words.map(Tokens.canonicalTopic) + [subject.map { Tokens.canonicalTopic($0.lowercased()) }].compactMap { $0 })
            if let hit = subdirs.first(where: { d in wanted.contains(Tokens.canonicalTopic(d.lowercased())) || words.contains(where: { d.lowercased().hasPrefix($0) }) }) {
                base = (base as NSString).appendingPathComponent(hit)
            } else if subdirs.count >= 2, let name = subject ?? words.first.map({ $0.capitalized }), Tokens.canonicalTopic(name.lowercased()) != Tokens.canonicalTopic(first.lowercased()) {
                base = (base as NSString).appendingPathComponent(name)   // a parent of subject folders: this subject gets its own
            }
        }
        return (base, isDir(base))
    }

    /// An existing folder with this name in the person's places, shallowest first (Documents wins ties).
    static func find(_ name: String, settings: Settings) -> String? {
        let fm = FileManager.default
        let want = Tokens.canonicalTopic(name.lowercased())
        let roots = [settings.documentsDir, settings.desktopDir, settings.downloadsDir, settings.picturesDir, settings.moviesDir, settings.musicDir]
        if let r = roots.first(where: { Tokens.canonicalTopic(($0 as NSString).lastPathComponent.lowercased()) == want }) { return r }
        var level = roots
        for _ in 0..<3 {
            var next: [String] = []
            for dir in level {
                for c in (try? fm.contentsOfDirectory(atPath: dir)) ?? [] where !c.hasPrefix(".") && !FolderMap.skipFolderNames.contains(c) {
                    let p = (dir as NSString).appendingPathComponent(c)
                    var d: ObjCBool = false
                    guard fm.fileExists(atPath: p, isDirectory: &d), d.boolValue, !SafetyPolicy.bundleExtensions.contains((c as NSString).pathExtension.lowercased()) else { continue }
                    if Tokens.canonicalTopic(c.lowercased()) == want { return p }
                    next.append(p)
                }
            }
            level = next
        }
        return nil
    }
}

extension Planner {
    /// What a rule would move right now: loose files in the watched folders and top of Documents, plus
    /// whole folders there whose name matches (a "GLHS20" folder moves as one). All proposed, never auto.
    public func tidy(for rule: Rule) -> Plan {
        let s = settings
        let tops = Array(Set((s.watchRoots + [s.documentsDir]).map(canonical)))
        let dest = canonical(NeatlyCore.expand(rule.toFolder ?? s.documentsDir))
        if let from = rule.fromFolder.map({ canonical(NeatlyCore.expand($0)) }) {
            // Everything inside, as it is: files and whole subfolders move into the destination (structure kept).
            var plan = Plan(id: "t" + String(UUID().uuidString.prefix(6)).lowercased(), created: Date(), scope: [from], brain: "rule", options: PlanOptions(), style: settings.style, items: [], skipped: [], applied: false)
            let why = "you said: \(rule.description)"
            let inside = children(from)
            plan.items = inside.files.filter { policy.refusal(for: $0) == nil }.compactMap { moveItem($0, into: dest, by: "rule", why: why) }
                + inside.dirs.filter { canonical($0.path) != dest }.compactMap { moveItem($0, into: dest, folderMove: true, by: "rule", why: why) }
            for i in plan.items.indices { plan.items[i].id = String(i + 1); plan.items[i].auto = false }
            return plan
        }
        var files = candidates(tops).files.filter { !canonical($0.path).hasPrefix(dest + "/") && rule.matches(FileInspector.card(for: $0)) }
        // Files already inside the person's folders count only when their *name* says it ("STATE_DEGREE_AUDIT"
        // in Computer Science): a word deep in the text of an organized file is too weak to move it.
        let nameWords = (rule.textContains ?? []).map(Rule.normalize)
        if !nameWords.isEmpty {
            let have = Set(files.map { canonical($0.path) })
            for dir in foldersToAudit([canonical(s.documentsDir)], depth: 3) where !canonical(dir.path).hasPrefix(dest) && canonical(dir.path) != dest {
                for f in children(canonical(dir.path)).files where !have.contains(canonical(f.path)) && policy.refusal(for: f) == nil {
                    let n = Rule.normalize(f.deletingPathExtension().lastPathComponent)
                    if nameWords.contains(where: { Rule.mentions(n, $0) }) { files.append(f) }
                }
            }
        }
        // Straight moves (the rule is the decision; no model call, works before the rule is saved).
        var plan = Plan(id: "t" + String(UUID().uuidString.prefix(6)).lowercased(), created: Date(), scope: tops, brain: "rule", options: PlanOptions(), style: settings.style, items: [], skipped: [], applied: false)
        let why = "you said: \(rule.description)"
        plan.items = files.compactMap { moveItem($0, into: dest, by: "rule", why: why) }
        for i in plan.items.indices { plan.items[i].id = String(i + 1) }
        let words = rule.textContains ?? []
        var n = plan.items.count
        for top in tops {
            for d in children(top).dirs {
                let name = Rule.normalize(d.lastPathComponent)
                let path = canonical(d.path)
                // A folder already named like the destination is the same thing: don't nest Resumes/Resumes.
                guard path != dest, !dest.hasPrefix(path + "/"),
                      Tokens.canonicalTopic(d.lastPathComponent.lowercased()) != Tokens.canonicalTopic((dest as NSString).lastPathComponent.lowercased()),
                      words.contains(where: { Rule.mentions(name, $0) }),
                      var item = moveItem(d, into: dest, folderMove: true, by: "rule", why: why) else { continue }
                n += 1; item.id = String(n); plan.items.append(item)
            }
        }
        for i in plan.items.indices { plan.items[i].auto = false }
        return plan
    }
}
