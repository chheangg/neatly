import Foundation

/// The "Tell Neatly" box: one sentence, one answer, at most one button. Rules are the main thing
/// people say; the rest are the few other things a person wants from a file helper:
/// find a file, ask why something moved, undo, tidy a folder now, or keep Neatly out of a folder.
/// Shapes are matched here (exact and free); anything else is a rule (`Tell`, which may ask the model).
/// Nothing changes from the chat by itself: undo / leave alone come back with a button, tidy with a plan to review.
public enum ChatIntent: Equatable, Sendable {
    case rule
    case find(String)         // "where's my lease", "find the w-2"
    case why(String)          // "why did you move scan0007", "where did my resume go"
    case undo                 // "undo", "put it back"
    case tidy(String)         // "clean up my Desktop"
    case leaveAlone(String)   // "don't touch my Projects folder"

    public static func of(_ text: String) -> ChatIntent {
        let t = text.trimmingCharacters(in: .whitespacesAndNewlines).trimmingCharacters(in: CharacterSet(charactersIn: ".!?"))
        func m(_ p: String) -> String? {
            guard let re = try? NSRegularExpression(pattern: "(?i)^" + p + "$"),
                  let r = re.firstMatch(in: t, range: NSRange(t.startIndex..., in: t)) else { return nil }
            guard r.numberOfRanges > 1, let g = Range(r.range(at: r.numberOfRanges - 1), in: t) else { return "" }
            return clean(String(t[g]))
        }
        if m(#"(?:please\s+)?(?:undo|revert|reverse)(?:\s+(?:that|it|this|the last (?:thing|change|move)|what you (?:just )?did))?(?:\s+please)?"#) != nil
            || m(#"(?:please\s+)?put (?:it|that|them|those|everything) back(?: please)?"#) != nil { return .undo }
        if let x = m(#"why (?:did|was|were|is|has) (?:you |neatly |it )?(?:move|moved|rename|renamed|put|file|filed)?\s*(?:my |the )?(.+?)(?: moved| renamed| there| here)?"#), !x.isEmpty { return .why(x) }
        if let x = m(#"where (?:did|has|have) (?:my |the )?(.+?) (?:go|gone|end up|ended up)"#), !x.isEmpty { return .why(x) }
        if let x = m(#"(?:please\s+)?(?:don'?t|do not|never) (?:ever )?(?:touch|move|sort|tidy|organi[sz]e|mess with|change)(?: anything in| files in| anything inside)? (?:my |the )?(.+?)(?: folder)?(?: please)?"#), !x.isEmpty { return .leaveAlone(x) }
        if let x = m(#"(?:please\s+)?(?:leave|ignore|skip) (?:my |the )?(.+?)(?: folder)?(?: alone)?(?: please)?"#), !x.isEmpty, !x.contains(" in ") { return .leaveAlone(x) }
        if let x = m(#"(?:please\s+)?(?:tidy|clean|sort|organi[sz]e|declutter|neaten)(?: up)? (?:my |the )?(.+?)(?: folder)?(?: up)?(?: now)?(?: please)?"#), !x.isEmpty,
           !x.contains(" into "), !x.contains(" in "), !x.contains(" by ") { return .tidy(x) }
        if let x = m(#"(?:where(?:'s| is| are)|find|look for|search for|show me|have i got|do i have) (?:my |the |a |an |that |all )?(?:my )?(.+?)(?: file| files)?"#), !x.isEmpty { return .find(x) }
        return .rule
    }

    static func clean(_ s: String) -> String {
        s.trimmingCharacters(in: .whitespaces).trimmingCharacters(in: CharacterSet(charactersIn: "\"“”'‘’"))
    }
}

/// One answer in the chat. `button` is the one thing the person can do next (nil = nothing to do).
public struct ChatOut: Codable, Sendable, Equatable {
    public var kind: String          // rule | find | why | undo | tidy | leave_alone | none
    public var text: String
    public var paths: [String]? = nil     // files to reveal (find / why)
    public var button: String? = nil      // "Undo", "Leave It Alone", "Review 4", "Save & Review 4"
    public var undoId: String? = nil      // what Undo undoes
    public var target: String? = nil      // what Leave It Alone tags
    public var planId: String? = nil      // tidy: a saved plan to review
    public var tell: TellOut? = nil       // rule: the draft (save with `tell save=true`)
}

extension Engine {
    /// Answer one chat sentence. Changes nothing (a tidy plan is only saved for review).
    func chat(_ text: String, actor: String) async throws -> ChatOut {
        let s = settings
        switch ChatIntent.of(text) {
        case .undo:
            guard let last = try journal.recent(limit: 50).first(where: { !$0.undone && $0.op != "mkdir" }) else {
                return ChatOut(kind: "undo", text: "Nothing to undo.")
            }
            let group = last.planId.flatMap { try? journal.recent(limit: 10_000, planId: $0) }?.filter { $0.op != "mkdir" } ?? [last]
            let what = group.count > 1 ? "\(group.count) changes (the last was \(Chat.sentence(last)))" : Chat.sentence(last)
            return ChatOut(kind: "undo", text: "Last time: \(what).", button: "Undo", undoId: last.planId ?? last.id)

        case .why(let name):
            let want = Rule.normalize(name)
            let rows = try journal.recent(limit: 2000, includeUndone: false)
            guard let hit = rows.first(where: { r in [r.from, r.to].contains { Rule.normalize(($0 as NSString).lastPathComponent).contains(want) } }) else {
                return ChatOut(kind: "why", text: "I haven't moved anything called “\(name)”. Try “where's \(name)” to find it.")
            }
            let when = RelativeDateTimeFormatter().localizedString(for: hit.time, relativeTo: Date())
            let who = ["neatly", "watch"].contains(hit.actor) ? "I" : hit.actor == "you" ? "You" : hit.actor
            let reason = hit.why.map { " Why: \($0)." } ?? ""
            return ChatOut(kind: "why", text: "\(who) \(Chat.sentence(hit)) \(when).\(reason)", paths: [tilde(hit.to)], button: "Undo", undoId: hit.id)

        case .find(let q):
            // Content matches for the whole question, plus files NAMED after any of its words
            // ("the malaria paper" finds "Malaria control….pdf" even if it never says "paper").
            let words = Rule.normalize(q).split(separator: " ").map(String.init)
                .filter { $0.count >= 3 && !Vocabulary.stopwords.contains($0) }
            var seen = Set<String>()
            var found = (Insights.search(q, in: s.allowedRoots, limit: 40)
                         + ([q] + words).flatMap { Insights.search($0, in: s.allowedRoots, limit: 40, byName: true) })
                .filter { p in seen.insert(p).inserted && !p.split(separator: "/").contains { $0.hasPrefix(".") } && !p.contains("/Library/") }
            // Spotlight off or a folder excluded from it: look at the names ourselves.
            if found.isEmpty { found = Chat.namesMatching([Rule.normalize(q)] + words, in: [s.documentsDir, s.downloadsDir, s.desktopDir, s.picturesDir].map(expand)) }
            // Names first: the more of the question's words a file's name holds, the higher it ranks;
            // a file called "lease" beats one that mentions it on page 9.
            func nameScore(_ p: String) -> Int {
                let name = Rule.normalize((p as NSString).lastPathComponent)
                // The whole phrase in the name ("W-9", too short to be a word) counts most.
                return words.filter { Rule.mentions(name, $0) }.count + (name.contains(Rule.normalize(q)) ? 10 : 0)
            }
            let ranked = found.map { ($0, nameScore($0)) }
                .sorted { $0.1 != $1.1 ? $0.1 > $1.1 : $0.0.count < $1.0.count }.map(\.0)
            guard !ranked.isEmpty else { return ChatOut(kind: "find", text: "I couldn't find “\(q)”.") }
            let top = Array(ranked.prefix(5)).map(tilde)
            return ChatOut(kind: "find", text: ranked.count == 1 ? "Here it is:" : "Found \(ranked.count). The closest:", paths: top)

        case .tidy(let place):
            guard let dir = Chat.folder(place, settings: s) else {
                return ChatOut(kind: "tidy", text: "Which folder? Try “tidy my Desktop”.")
            }
            let plan = await planner().plan([dir])
            guard !plan.items.isEmpty else { return ChatOut(kind: "tidy", text: "\(tilde(dir)) already looks tidy.") }
            try plans.save(plan)
            let n = plan.items.count
            return ChatOut(kind: "tidy", text: "\(n) thing\(n == 1 ? "" : "s") to tidy in \(tilde(dir)). Nothing moves until you check.", button: "Review \(n)", planId: plan.id)

        case .leaveAlone(let place):
            guard let dir = Chat.folder(place, settings: s) else {
                return ChatOut(kind: "leave_alone", text: "I couldn't find a folder called “\(place)”.")
            }
            if s.allowedRoots.map(canonical).contains(canonical(dir)) {
                return ChatOut(kind: "leave_alone", text: "To keep me out of \(tilde(dir)), stop watching it in the sidebar (right-click → Stop Watching).")
            }
            return ChatOut(kind: "leave_alone", text: "I'll never move anything in \(tilde(dir)). It gets a “neatly-ignore” tag you can see in Finder.",
                           button: "Leave It Alone", target: tilde(dir))

        case .rule:
            let raw = try await call("tell", ["text": .string(text)], actor: actor)
            let out = try JSONDecoder().decode(TellOut.self, from: JSONEncoder().encode(raw))
            let more = out.matchCount == 0 ? "Nothing to move right now. New files will follow it."
                : "\(out.matchCount) to move now: " + out.matchesNow.prefix(3).map { ($0 as NSString).lastPathComponent }.joined(separator: ", ") + (out.matchCount > 3 ? "…" : "")
            return ChatOut(kind: "rule", text: out.understood + ".\n" + more, button: out.matchCount > 0 ? "Save & Review \(out.matchCount)" : "Save Rule", tell: out)
        }
    }
}

enum Chat {
    /// "moved scan0007.pdf to ~/Documents/Lease" / "renamed IMG_1.jpg to Beach.jpg"
    static func sentence(_ e: JournalEntry) -> String {
        let name = (e.from as NSString).lastPathComponent
        if e.op == "rename" { return "renamed \(name) to \((e.to as NSString).lastPathComponent)" }
        return "moved \(name) to \(tilde((e.to as NSString).deletingLastPathComponent))"
    }

    /// A folder the person named: "Desktop", "my downloads", "Documents/School", "~/x".
    static func folder(_ said: String, settings: Settings) -> String? {
        var name = said.trimmingCharacters(in: .whitespaces)
        for w in ["my ", "the "] where name.lowercased().hasPrefix(w) { name = String(name.dropFirst(w.count)) }
        if name.lowercased().hasSuffix(" folder") { name = String(name.dropLast(7)) }
        guard !name.isEmpty else { return nil }
        let (p, exists) = Tell.resolve(name, words: [], subject: nil, settings: settings, exact: true)
        return exists ? p : nil
    }
}

extension Chat {
    /// Files whose names hold the phrase or any of its words, walking the person's main folders
    /// (hidden files, packages and Library skipped; capped so a huge disk stays quick).
    static func namesMatching(_ terms: [String], in roots: [String], cap: Int = 30_000) -> [String] {
        let terms = terms.filter { !$0.isEmpty }
        var out: [String] = [], seen = 0
        for root in roots {
            guard let walk = FileManager.default.enumerator(at: URL(fileURLWithPath: root), includingPropertiesForKeys: nil,
                                                            options: [.skipsHiddenFiles, .skipsPackageDescendants]) else { continue }
            for case let url as URL in walk {
                seen += 1; if seen > cap || out.count >= 40 { return out }
                if url.path.contains("/Library/") { walk.skipDescendants(); continue }
                let name = Rule.normalize(url.lastPathComponent)
                if terms.contains(where: { Rule.mentions(name, $0) }) { out.append(url.path) }
            }
        }
        return out
    }
}

