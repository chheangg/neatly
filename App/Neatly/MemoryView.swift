import SwiftUI
import AppKit
import NeatlyCore

/// Everything Neatly remembers, shown on the Rules page under the person's own rules (owner's rule: nothing lives only in a file).
/// Trust per kind of move, what it learned from the person's own moves, suggestions they skipped,
/// their own words (vocabulary.json), and where it all lives on disk.
struct MemoryView: View {
    @Environment(Store.self) var store
    @State var trust: [(key: String, keeps: Int, undos: Int)] = []
    @State var skipped: [String] = []
    @State var corrections: [Journal.Correction] = []
    @State var words = Vocabulary.Extra()
    @State var newKind = "subject"
    @State var newName = ""
    @State var newWords = ""
    @State var open: Set<String> = []

    var vocabURL: URL { store.engine.paths.home.appendingPathComponent("vocabulary.json") }

    /// Does the search match anything here? (No empty heading when it doesn't.)
    var found: Bool {
        wordRows.contains { store.matches($0.title, $0.detail) } || corrections.contains { store.matches($0.userPath, $0.neatlyPath) }
            || trust.contains { store.matches(label($0.key)) } || skipped.contains { store.matches($0) }
    }

    var body: some View {
        // Sits inside the Rules page's Form: one section, each part folded, so the page starts with the person's rules.
        if store.filter.isEmpty || found { SwiftUI.Section {
            part("words", "Your words", "Subjects, group names and words to ignore", wordRows.filter { store.matches($0.title, $0.detail) }) { rows in
                ForEach(rows, id: \.id) { r in
                    LabeledContent {
                        Button { remove(r) } label: { Image(systemName: "minus.circle") }.buttonStyle(.borderless).pointerStyle(.link).help("Remove")
                    } label: {
                        Text(r.title)
                        Text(r.detail)
                    }
                }
                HStack {
                    Picker("", selection: $newKind) {
                        Text("Subject").tag("subject"); Text("Group name").tag("group"); Text("Same as").tag("synonym")
                        Text("Download site").tag("carrier"); Text("Ignore word").tag("stopword")
                    }.labelsHidden().frame(width: 130)
                    TextField(newKind == "carrier" ? "site, e.g. canvas" : newKind == "stopword" ? "word" : "name, e.g. Global Health", text: $newName)
                    if ["subject", "group", "synonym"].contains(newKind) {
                        TextField(newKind == "subject" ? "words, e.g. glbh, gh" : newKind == "group" ? "name word, e.g. lab" : "means, e.g. math", text: $newWords)
                    }
                    Button("Add") { add() }.disabled(newName.trimmingCharacters(in: .whitespaces).isEmpty)
                }
                Text("Subjects gather files into one folder (“glbh” → Global Health). Group names split crowded folders (“lab” → Labs). Download sites like Canvas or Discord only carry files, so they never decide a folder.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            part("moves", "Your moves", "Move a file Neatly placed, twice alike, and it changes its mind", corrections.filter { store.matches($0.userPath, $0.neatlyPath) }) { rows in
                ForEach(Array(rows.prefix(30).enumerated()), id: \.offset) { _, c in
                    LabeledContent {
                        Text(c.time, format: .relative(presentation: .named)).foregroundStyle(.secondary)
                    } label: {
                        Text(URL(fileURLWithPath: c.userPath).lastPathComponent)
                        Text("You moved it to \(Store.pathBar(c.userPath)), from \(URL(fileURLWithPath: c.neatlyPath).deletingLastPathComponent().lastPathComponent)")
                    }
                }
            }
            part("trust", "What it does by itself", "Keeping a change makes it bolder; undoing makes it ask first", trust.filter { store.matches(label($0.key)) }) { rows in
                ForEach(rows, id: \.key) { t in
                    LabeledContent {
                        HStack(spacing: 10) {
                            Text(status(t)).foregroundStyle(.secondary)
                            Button("Reset") { store.engine.journal.resetTrust(t.key); reload() }
                                .buttonStyle(.bordered).controlSize(.small).pointerStyle(.link)
                                .help("Forget what Neatly learned about this, so it asks first again")
                        }
                    } label: {
                        Text(label(t.key))
                        Text("kept \(t.keeps) · undone \(t.undos)")
                    }
                }
            }
            part("skipped", "Suggestions you skipped", "Unchecked once, never offered again", skipped.filter { store.matches($0) }) { rows in
                ForEach(rows, id: \.self) { k in
                    let (src, folder) = parseSkip(k)
                    LabeledContent {
                        Button("Suggest Again") { store.engine.journal.undismiss(k); reload() }.buttonStyle(.bordered).controlSize(.small).pointerStyle(.link)
                    } label: {
                        Text(URL(fileURLWithPath: src).lastPathComponent)
                        Text("Not to \(Store.folderBar(folder))")
                    }
                }
            }
            if store.filter.isEmpty {
                LabeledContent("Files it has read", value: "\(store.engine.journal.judgmentCount())")
                LabeledContent("Kept in") {
                    Button(tilde(store.engine.paths.home.path)) { NSWorkspace.shared.activateFileViewerSelecting([store.engine.paths.home]) }.buttonStyle(.link)
                }
            }
        } header: { Text("What Neatly learned") }
        .onAppear(perform: reload) }
    }

    /// One folded part: its name, what it's for, how many. While searching, parts with a match open and the rest go away.
    @ViewBuilder func part<T, C: View>(_ id: String, _ title: String, _ detail: String, _ rows: [T], @ViewBuilder content: @escaping ([T]) -> C) -> some View {
        let searching = !store.filter.isEmpty
        if !searching || !rows.isEmpty {
            DisclosureGroup(isExpanded: Binding(get: { searching || open.contains(id) }, set: { on in if on { open.insert(id) } else { open.remove(id) } })) {
                content(rows)
            } label: {
                LabeledContent {
                    Text(rows.isEmpty ? "None yet" : "\(rows.count)").foregroundStyle(.secondary).monospacedDigit()
                } label: { Text(title); Text(detail) }
            }
        }
    }

    // MARK: data

    func reload() {
        let j = store.engine.journal
        trust = j.allTrust()
        skipped = j.dismissedKeys().filter { $0.hasPrefix("skip:") }.sorted()
        corrections = j.corrections(limit: 100)
        words = (try? JSONDecoder().decode(Vocabulary.Extra.self, from: Data(contentsOf: vocabURL))) ?? Vocabulary.Extra()
    }

    func label(_ key: String) -> String {
        let parts = key.split(separator: ":", maxSplits: 1).map(String.init)
        guard parts.count == 2 else { return key }
        switch parts[0] {
        case "move": return "Move \(parts[1].lowercased())"
        case "rename": return "Rename \(parts[1].lowercased())"
        case "folder": return "New \(parts[1].lowercased()) folders"
        default: return key
        }
    }

    func status(_ t: (key: String, keeps: Int, undos: Int)) -> String {
        if store.settings.trust == .ask { return "Always asks" }
        if t.key.hasPrefix("folder:") { return t.keeps > 0 || store.settings.trust == .bold ? "Makes them alone" : "Asks first" }
        let base = store.settings.trust.baseThreshold
        let need = max(0.4, min(0.98, base + 0.08 * Double(t.undos) - 0.02 * Double(min(t.keeps, 10))))
        return "Acts alone when \(Int(need * 100))% sure"
    }

    func parseSkip(_ k: String) -> (String, String) {
        let body = String(k.dropFirst("skip:".count))
        let parts = body.components(separatedBy: "→")
        return (parts.first ?? body, parts.count > 1 ? parts[1] : "")
    }

    struct WordRow { let id: String; let kind: String; let key: String; let title: String; let detail: String }
    var wordRows: [WordRow] {
        var out: [WordRow] = []
        for (k, v) in (words.subjects ?? [:]).sorted(by: { $0.key < $1.key }) { out.append(WordRow(id: "s" + k, kind: "subject", key: k, title: k, detail: "Subject · " + v.joined(separator: ", "))) }
        for (k, v) in (words.groupNames ?? [:]).sorted(by: { $0.key < $1.key }) { out.append(WordRow(id: "g" + k, kind: "group", key: k, title: v, detail: "Group · files named “\(k)”")) }
        for (k, v) in (words.synonyms ?? [:]).sorted(by: { $0.key < $1.key }) { out.append(WordRow(id: "y" + k, kind: "synonym", key: k, title: k, detail: "Same as “\(v)”")) }
        for (k, v) in (words.abbreviations ?? [:]).sorted(by: { $0.key < $1.key }) { out.append(WordRow(id: "a" + k, kind: "abbreviation", key: k, title: k, detail: "Short for “\(v.joined(separator: " "))”")) }
        for k in (words.carriers ?? []).sorted() { out.append(WordRow(id: "c" + k, kind: "carrier", key: k, title: k, detail: "Download site, never decides a folder")) }
        for k in (words.stopwords ?? []).sorted() { out.append(WordRow(id: "w" + k, kind: "stopword", key: k, title: k, detail: "Ignored word")) }
        return out
    }

    func split(_ s: String) -> [String] { s.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces).lowercased() }.filter { !$0.isEmpty } }

    func add() {
        let name = newName.trimmingCharacters(in: .whitespaces), ws = split(newWords)
        switch newKind {
        case "subject": words.subjects = (words.subjects ?? [:]).merging([name: ws.isEmpty ? [name.lowercased()] : ws]) { $1 }
        case "group": words.groupNames = (words.groupNames ?? [:]).merging([(ws.first ?? name.lowercased()): name]) { $1 }
        case "synonym": if let m = ws.first { words.synonyms = (words.synonyms ?? [:]).merging([name.lowercased(): m]) { $1 } }
        case "carrier": words.carriers = Array(Set((words.carriers ?? []) + [name.lowercased()]))
        default: words.stopwords = Array(Set((words.stopwords ?? []) + [name.lowercased()]))
        }
        newName = ""; newWords = ""; save()
    }

    func remove(_ r: WordRow) {
        switch r.kind {
        case "subject": words.subjects?[r.key] = nil
        case "group": words.groupNames?[r.key] = nil
        case "synonym": words.synonyms?[r.key] = nil
        case "abbreviation": words.abbreviations?[r.key] = nil
        case "carrier": words.carriers?.removeAll { $0 == r.key }
        default: words.stopwords?.removeAll { $0 == r.key }
        }
        save()
    }

    /// Same file and format the `vocabulary` tool and agents use; Neatly reloads it live.
    func save() {
        let enc = JSONEncoder(); enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        if let d = try? enc.encode(words) { try? d.write(to: vocabURL, options: .atomic) }
        Vocabulary.load(from: vocabURL)
    }
}

/// How sure Neatly can be depends on reading files with Apple Intelligence: recommended, and says so.
struct AIRecommended: View {
    var on: Bool { ModelDecider.availability == "available" }
    var body: some View {
        HStack(spacing: 6) {
            Image(systemName: on ? "apple.intelligence" : "exclamationmark.circle").foregroundStyle(on ? Color.accentColor : .orange)
            if on {
                Text("Apple Intelligence on").foregroundStyle(.secondary)
            } else {
                Text("Apple Intelligence off (recommended: Neatly reads files with it)").foregroundStyle(.secondary)
                Button("Turn On…") { NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.Siri-Settings.extension")!) }
                    .buttonStyle(.link).pointerStyle(.link)
            }
        }
        .font(.callout)
    }
}

/// Any of this can be changed by saying it to a connected AI. One quiet row, at the end of Rules.
struct AIEditRow: View {
    @Environment(Store.self) var store
    var body: some View {
        LabeledContent {
            Button("Connect AI") { store.showConnect = true }.pointerStyle(.link)
        } label: {
            Text("Rather just say it?")
            Text("A connected AI like Claude can change everything on this page. So can Tell Neatly.")
        }
        AIRecommended()
    }
}
