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

    var vocabURL: URL { store.engine.paths.home.appendingPathComponent("vocabulary.json") }

    var body: some View {
        // Sits inside the Rules page's Form: what Neatly learned, below the rules people wrote.
        Group {
            SwiftUI.Section {
                ForEach(wordRows, id: \.id) { r in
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
            } header: { Text("Your words") } footer: {
                Text("Subjects gather files into one folder (“glbh” → Global Health). Group names split crowded folders (“lab” → Labs). Download sites like Canvas or Discord only carry files, so they never decide a folder.").foregroundStyle(.secondary)
            }

            SwiftUI.Section("Learned from your moves") {
                if corrections.isEmpty { Text("When you move a file Neatly placed, it shows up here. Two alike and Neatly changes its mind.").foregroundStyle(.secondary) }
                ForEach(Array(corrections.prefix(30).enumerated()), id: \.offset) { _, c in
                    LabeledContent {
                        Text(c.time, format: .relative(presentation: .named)).foregroundStyle(.secondary)
                    } label: {
                        Text(URL(fileURLWithPath: c.userPath).lastPathComponent)
                        Text("You moved it to \(Store.pathBar(c.userPath)), from \(URL(fileURLWithPath: c.neatlyPath).deletingLastPathComponent().lastPathComponent)")
                    }
                }
            }

            SwiftUI.Section {
                if trust.isEmpty { Text("Nothing yet. Each time you keep or undo what Neatly did, it learns here.").foregroundStyle(.secondary) }
                ForEach(trust, id: \.key) { t in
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
            } header: { Text("What Neatly does by itself") } footer: {
                Text("Keeping what Neatly did makes it bolder for that kind of file; undoing makes it ask first.").foregroundStyle(.secondary)
            }

            SwiftUI.Section {
                if skipped.isEmpty { Text("Suggestions you uncheck are never offered again. None yet.").foregroundStyle(.secondary) }
                ForEach(skipped, id: \.self) { k in
                    let (src, folder) = parseSkip(k)
                    LabeledContent {
                        Button("Suggest Again") { store.engine.journal.undismiss(k); reload() }.buttonStyle(.bordered).controlSize(.small).pointerStyle(.link)
                    } label: {
                        Text(URL(fileURLWithPath: src).lastPathComponent)
                        Text("Not to \(Store.folderBar(folder))")
                    }
                }
            } header: { Text("Suggestions you skipped") }

            SwiftUI.Section("Files") {
                LabeledContent("Neatly keeps everything in") {
                    Button(tilde(store.engine.paths.home.path)) { NSWorkspace.shared.activateFileViewerSelecting([store.engine.paths.home]) }.buttonStyle(.link)
                }
                LabeledContent("Files it has read", value: "\(store.engine.journal.judgmentCount())")
            }

        }
        .onAppear(perform: reload)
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
        if t.key.hasPrefix("folder:") { return t.keeps > 0 ? "Makes them alone" : "Asks first" }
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

/// The best way to change Neatly is to say it to an AI: a connected one (Claude, Cursor…) sees every rule,
/// word and preset and can edit them all; Tell Neatly turns a sentence into a rule. Shown on top of Rules and Memory.
struct AIEditBanner: View {
    @Environment(Store.self) var store
    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .top, spacing: 10) {
                Image(systemName: "sparkles").font(.title2).foregroundStyle(Color.accentColor).frame(width: 28)
                VStack(alignment: .leading, spacing: 3) {
                    Text("Best way to change this: ask an AI").font(.headline)
                    Text("A connected AI like Claude can read and edit everything here (rules, your words, presets) from one sentence, like “keep tax forms by year”. Or use Tell Neatly. Editing by hand works too.")
                        .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                }
            }
            HStack(spacing: 8) {
                Button { store.showConnect = true } label: { Label("Connect AI", systemImage: "link") }
                    .buttonStyle(.glassProminent).pointerStyle(.link)
                Spacer()
                AIRecommended()
            }
            .padding(.leading, 38)
        }
        .padding(.vertical, 4)
    }
}
