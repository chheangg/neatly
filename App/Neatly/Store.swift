import Foundation
import AppKit
import Observation
import NeatlyCore
import UserNotifications

/// Everything the app shows. Thin: it reads Neatly's state (journal, settings, rules) and calls
/// the same Engine the CLI and MCP use, so the app, agents and the watcher always agree.
@MainActor @Observable
final class Store {
    let engine: Engine
    var entries: [JournalEntry] = []
    var settings: Settings
    var rules: [Rule] = []
    var suggestions: [Corrections.Suggestion] = []
    var pendingCount = 0
    var pending: Plan?
    var olderLeft = 0
    var leftByRoot: [String: Int] = [:]
    var space: Insights.SpaceReport?
    var spaceLoading = false
    var plan: Plan?
    var planning = false
    var progress: (done: Int, total: Int, stage: String) = (0, 0, "")
    var serviceRunning = false
    var error: String?
    /// The search box. NEATLY_FILTER fills it at launch (screenshots).
    var filter = ProcessInfo.processInfo.environment["NEATLY_FILTER"] ?? ""
    /// Show only what one actor did ("watch" = Neatly, "you", or an agent's name). nil = everyone.
    var actorFilter: String?

    init() {
        do { engine = try Engine() } catch {
            // Say why instead of vanishing at launch.
            let a = NSAlert()
            a.messageText = "Neatly can't open its data"
            a.informativeText = "\(error)\n\nIt lives in ~/Library/Application Support/Neatly. Check that the folder exists and isn't locked, then open Neatly again."
            a.runModal()
            exit(1)
        }
        settings = engine.settings
        refresh()
        // Pick up what the watcher and agents do while the window is open.
        Timer.scheduledTimer(withTimeInterval: 4, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.refresh() }
        }
    }

    var isFirstRun: Bool { settings.watchSince == nil && entries.isEmpty }

    func refresh() {
        entries = ((try? engine.journal.recent(limit: 300)) ?? []).filter { $0.op != "mkdir" }
        settings = engine.settings
        rules = engine.rules.all()
        suggestions = Corrections(journal: engine.journal).suggestions(existing: rules)
        let p = engine.plans.pending()
        if p.items != pending?.items { pending = p }
        pendingCount = p.items.count
        let charging = Power.onCharger
        if charging != onCharger { onCharger = charging }
        let look = LookSummary.last(engine)
        if look != lastLook { lastLook = look; if let look { notify(look) } }
        // The slow parts (asking launchd, listing every watched folder) run off the main thread,
        // so a big Downloads folder never makes the window stutter every few seconds.
        guard !refreshingSlow else { return }
        refreshingSlow = true
        let engine = engine
        Task.detached(priority: .utility) {
            let running = WatchService(paths: engine.paths).isRunning
            let left = Store.leftByRoot(engine)
            let blocked = Set(engine.settings.watchRoots.filter { Store.cantRead($0) })
            await MainActor.run {
                if blocked != self.blockedRoots { self.blockedRoots = blocked }
                self.serviceRunning = running
                if left != self.leftByRoot { self.leftByRoot = left }
                self.olderLeft = left.values.reduce(0, +)
                self.refreshingSlow = false
            }
        }
    }
    private var refreshingSlow = false
    /// Watched folders macOS hasn't let Neatly into.
    var blockedRoots: Set<String> = []
    /// Plugged in? Read each refresh, so the sidebar can say a due look is waiting for the charger.
    var onCharger = true

    // MARK: Watched folders (the person's list; the preset only suggests)

    func addWatchedFolder() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true; panel.canChooseFiles = false; panel.allowsMultipleSelection = false
        panel.prompt = "Watch"
        panel.message = "Neatly will tidy new files that land in this folder."
        panel.directoryURL = FileManager.default.homeDirectoryForCurrentUser
        guard panel.runModal() == .OK, let url = panel.url else { return }
        if let why = Settings.watchRefusal(url.path) { error = "Can't watch \(url.lastPathComponent): \(why)."; return }
        guard !settings.watchRoots.map(canonical).contains(canonical(url.path)) else { return }
        update { $0.watchRoots.append(url.path) }
        restartWatcher()
    }

    func removeWatchedFolder(_ root: String) {
        update { $0.watchRoots.removeAll { canonical($0) == canonical(root) } }
        restartWatcher()
    }

    /// The background watcher reads its folder list at start.
    func restartWatcher() {
        guard serviceRunning else { return }
        setStartAtLogin(true)
    }

    // MARK: Scheduled look

    var lastLook: LookSummary?
    var looking = false
    func lookNow() {
        guard !looking else { return }
        looking = true
        let engine = engine
        Task.detached {
            _ = try? await engine.call("look", [:], actor: "you")
            await MainActor.run { self.looking = false; self.refresh() }
        }
    }

    /// One quiet notification per look that did something: "Tidied 9 · 3 waiting for you".
    func notify(_ l: LookSummary) {
        let key = "notifiedLook"
        let last = UserDefaults.standard.double(forKey: key)
        guard l.time.timeIntervalSince1970 > last, l.tidied > 0 || l.waiting > 0,
              Date().timeIntervalSince(l.time) < 3600 else { return }
        UserDefaults.standard.set(l.time.timeIntervalSince1970, forKey: key)
        let c = UNUserNotificationCenter.current()
        c.requestAuthorization(options: [.alert]) { ok, _ in
            guard ok else { return }
            let n = UNMutableNotificationContent()
            n.title = l.tidied > 0 ? "Tidied \(l.tidied) file\(l.tidied == 1 ? "" : "s")" : "Neatly took a look"
            n.body = l.waiting > 0 ? "\(l.waiting) waiting for you in Suggestions" : "Nothing needs you."
            c.add(UNNotificationRequest(identifier: "look-\(l.time.timeIntervalSince1970)", content: n, trigger: nil))
        }
    }

    // MARK: Tell Neatly (the floating chat)

    struct TellMsg: Identifiable, Equatable {
        let id = UUID()
        var mine: Bool
        var text: String
        var sentence: String? = nil     // what the person said, kept on Neatly's reply so Save can use it
        var reply: ChatOut? = nil       // the answer: file links and the one button
        var open = false                // its button is still offered
    }
    var chat: [TellMsg] = [TellMsg(mine: false, text: "Tell me where things go, like “receipts go in Finance”. You can also ask “where’s my lease?”, “why did you move that?”, “undo”, “tidy my Desktop” or “don’t touch my Projects folder”.")]
    var tellText = ""
    var telling = false

    func tellSend() {
        let text = tellText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, !telling else { return }
        tellText = ""
        for i in chat.indices { chat[i].open = false }
        chat.append(TellMsg(mine: true, text: text))
        telling = true
        let engine = engine
        Task.detached {
            do {
                let raw = try await engine.call("chat", ["text": .string(text)], actor: "you")
                let out = try JSONDecoder().decode(ChatOut.self, from: JSONEncoder().encode(raw))
                await MainActor.run {
                    self.telling = false
                    self.chat.append(TellMsg(mine: false, text: out.text, sentence: text, reply: out, open: out.button != nil))
                }
            } catch {
                let e = "\(error)".replacingOccurrences(of: "badArgument(\"", with: "").replacingOccurrences(of: "\")", with: "")
                await MainActor.run { self.telling = false; self.chat.append(TellMsg(mine: false, text: e)) }
            }
        }
    }

    /// The reply's one button.
    func tellAct(_ msg: TellMsg) {
        guard let r = msg.reply, !telling else { return }
        if let i = chat.firstIndex(where: { $0.id == msg.id }) { chat[i].open = false }
        if r.kind == "rule" { return tellSave(msg) }
        telling = true
        let engine = engine
        Task.detached {
            var say = "Done."
            var plan: Plan? = nil
            do {
                if let id = r.undoId {
                    _ = try await engine.call("undo", ["id": .string(id)], actor: "you"); say = "Undone. It's back where it was."
                } else if let t = r.target {
                    _ = try await engine.call("leave_alone", ["path": .string(t)], actor: "you")
                    say = "Okay, I'll leave \((t as NSString).lastPathComponent) alone. Remove its “neatly-ignore” tag in Finder to let me back in."
                } else if let p = r.planId {
                    plan = try? engine.plans.load(p); say = "Here it is: check it and tidy."
                }
            } catch { say = "Couldn't do that: \(error)" }
            await MainActor.run {
                self.telling = false
                self.chat.append(TellMsg(mine: false, text: say))
                if let plan { self.plan = plan }
                self.refresh()
            }
        }
    }

    func tellSave(_ msg: TellMsg) {
        guard let sentence = msg.sentence else { return }
        if let i = chat.firstIndex(where: { $0.id == msg.id }) { chat[i].open = false }
        telling = true
        let engine = engine
        Task.detached {
            let out = try? await Self.callTell(engine, sentence, save: true)
            let plan = out?.planId.flatMap { try? engine.plans.load($0) }
            await MainActor.run {
                self.telling = false
                self.chat.append(TellMsg(mine: false, text: out == nil ? "Couldn't save that." : plan == nil ? "Saved. New files will follow it." : "Saved. Here's what moves now: check it and tidy."))
                self.plan = plan
                self.refresh()
            }
        }
    }

    func tellNotQuite(_ msg: TellMsg) {
        if let i = chat.firstIndex(where: { $0.id == msg.id }) { chat[i].open = false }
        chat.append(TellMsg(mine: false, text: "Okay. Try naming the folder exactly, like “Work/Clients”, or a word the files share, like “invoice”."))
    }

    nonisolated static func callTell(_ engine: Engine, _ text: String, save: Bool) async throws -> TellOut {
        let raw = try await engine.call("tell", ["text": .string(text), "save": .bool(save)], actor: "you")
        return try JSONDecoder().decode(TellOut.self, from: JSONEncoder().encode(raw))
    }

    var visibleEntries: [JournalEntry] {
        var out = entries
        if let a = actorFilter { out = out.filter { Self.who($0.actor) == a } }
        guard !filter.isEmpty else { return out }
        return out.filter { $0.to.localizedCaseInsensitiveContains(filter) || $0.from.localizedCaseInsensitiveContains(filter) }
    }

    // MARK: Activity batches

    /// One change the person can understand and undo as a whole: a plan, a watcher pass, or a set of
    /// files the person moved themselves.
    struct Batch: Identifiable {
        var id: String
        var actor: String
        var time: Date
        var entries: [JournalEntry]
        var isCorrection: Bool { entries.allSatisfy(\.isCorrection) }
        var allUndone: Bool { entries.allSatisfy(\.undone) }
        var undoable: Int { entries.filter { !$0.undone && !$0.isCorrection }.count }
        var who: String { entries.first?.who ?? actor }
        var symbol: String { isCorrection ? "hand.point.up.left.fill" : allUndone ? "arrow.uturn.backward" : who == "Neatly" ? "sparkles" : who == "You" ? "checkmark" : "cpu" }
        enum Tone { case neatly, you, agent, correction, undone }
        var tone: Tone { isCorrection ? .correction : allUndone ? .undone : who == "Neatly" ? .neatly : who == "You" ? .you : .agent }

        var title: String {
            let n = entries.count, files = "\(n) file\(n == 1 ? "" : "s")"
            if isCorrection { return "You moved \(files) Neatly had placed" }
            if allUndone { return "Undid \(files)" }
            switch who {
            case "Neatly": return "Neatly tidied \(files)"
            case "You": return "You approved \(n) change\(n == 1 ? "" : "s")"
            default: return "\(who) moved \(files)"
            }
        }
        var subtitle: String {
            if isCorrection { return "Neatly learns from this: it asks before doing those again" }
            let live = entries.filter { !$0.undone }
            // Lead with the best part: a name that said nothing and what it became.
            if let r = live.first(where: \.renamed) {
                return "\(r.oldName) → \(r.name)" + (entries.count > 1 ? ", and \(entries.count - 1) more" : "")
            }
            let folders = Dictionary(grouping: live.filter(\.moved), by: \.folder).sorted { $0.value.count > $1.value.count }.map(\.key)
            var parts: [String] = []
            if !folders.isEmpty { parts.append("into " + folders.prefix(3).joined(separator: ", ") + (folders.count > 3 ? " +\(folders.count - 3) more" : "")) }
            if live.count < entries.count { parts.append("\(entries.count - live.count) undone") }
            return parts.isEmpty ? "Nothing left to undo" : parts.joined(separator: " · ")
        }
    }

    var batches: [Batch] {
        var out: [Batch] = []
        for e in visibleEntries {
            // Same plan = same batch; otherwise same actor and kind within 10 minutes (watcher passes, your own moves).
            if var last = out.last,
               (e.planId != nil && e.planId == last.entries.last?.planId) ||
               (e.planId == nil && last.entries.last?.planId == nil && last.actor == e.actor && last.isCorrection == e.isCorrection
                && last.entries.last!.time.timeIntervalSince(e.time) < 600) ||
               // Neatly works one file at a time, each its own plan: what it did within the hour reads as one line.
               (Self.who(e.actor) == "watch" && Self.who(last.actor) == "watch" && last.isCorrection == e.isCorrection
                && last.entries.allSatisfy(\.undone) == e.undone && last.entries.last!.time.timeIntervalSince(e.time) < 3600) {
                last.entries.append(e); out[out.count - 1] = last
            } else {
                out.append(Batch(id: e.planId.map { "\($0)-\(e.id)" } ?? e.id, actor: e.actor, time: e.time, entries: [e]))
            }
        }
        return out
    }

    func undoBatch(_ b: Batch) {
        let todo = b.entries.filter { !$0.undone && !$0.isCorrection }
        let plans = Set(todo.compactMap(\.planId))
        if plans.count == 1, let id = plans.first, todo.allSatisfy({ $0.planId == id }) { undoPlan(id) }
        else { for e in todo { undo(e) } }
    }

    /// "~/Documents/School/CS 21/x.pdf" → "Documents › School › CS 21"
    /// Where Space starts: the home folder, or NEATLY_SPACE_ROOT (demos and recordings).
    static var spaceHome: String { ProcessInfo.processInfo.environment["NEATLY_SPACE_ROOT"] ?? FileManager.default.homeDirectoryForCurrentUser.path }

    /// A folder as a path bar: "Home", "Documents › School".
    static func folderBar(_ dir: String) -> String {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        if dir == home || dir == spaceHome { return "Home" }
        let rel = dir.hasPrefix(home + "/") ? String(dir.dropFirst(home.count)) : dir
        return rel.split(separator: "/").joined(separator: " › ")
    }

    static func pathBar(_ path: String) -> String {
        let dir = (path as NSString).deletingLastPathComponent
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        let rel = dir.hasPrefix(home) ? String(dir.dropFirst(home.count)) : dir
        return rel.split(separator: "/").joined(separator: " › ")
    }

    /// The most recent plan that moved more than one file (a Tidy, a round, a batch of suggestions).
    var lastRound: (id: String, count: Int, who: String, time: Date)? {
        guard let last = entries.first(where: { $0.planId != nil && !$0.undone && $0.op != "corrected" }),
              let id = last.planId else { return nil }
        let same = entries.filter { $0.planId == id && !$0.undone && ["move", "rename", "move-folder"].contains($0.op) }
        guard same.count > 1, last.time > Date().addingTimeInterval(-3 * 86400) else { return nil }
        return (id, same.count, last.who, last.time)
    }

    /// Self-test result on the person's folders (Rules page).
    var evalResult: PlacementEval.Report?
    var evalRunning = false
    func runEval() {
        guard !evalRunning else { return }
        evalRunning = true
        let engine = engine
        Task.detached {
            let s = engine.settings
            let r = await PlacementEval(planner: engine.planner()).run(roots: [s.documentsDir, s.downloadsDir], perFolder: 6, limit: 400)
            if let d = try? JSONEncoder().encode(r) { try? d.write(to: engine.paths.home.appendingPathComponent("eval-last.json")) }
            await MainActor.run { self.evalResult = r; self.evalRunning = false }
        }
    }
    /// Shareable summary: counts only. No names, paths or words from the person's files.
    func copyEvalSummary(_ r: PlacementEval.Report) {
        let v = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "?"
        let by = r.byOccupancy.sorted { $0.key < $1.key }.map { k, o in "\(k): " + o.sorted { $0.key < $1.key }.map { "\($0.key) \($0.value)" }.joined(separator: ", ") }
        let text = """
        Neatly \(v) self-test
        precision \(Int((r.precision * 100).rounded()))% · right \(r.right) · near \(r.near) · wrong \(r.wrong) · left alone \(r.abstain) · of \(r.files)
        brain: \(ModelDecider.availability) · preset: \(settings.preset)
        by folder size: \(by.joined(separator: " | "))
        """
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }

    func loadEval() {
        if evalResult == nil, let d = try? Data(contentsOf: engine.paths.home.appendingPathComponent("eval-last.json")) {
            evalResult = try? JSONDecoder().decode(PlacementEval.Report.self, from: d)
        }
    }

    /// One name per someone: "cli"/"app" are the person, and every connection of one AI app
    /// ("claude-ai", "claude-code", a test client…) is that app, so Activity shows one "Claude".
    nonisolated static func who(_ actor: String) -> String {
        let a = actor.lowercased()
        if a == "cli" || a == "you" || a == "app" { return "you" }
        if a == "watch" || a == "when-full" { return "watch" }
        return ["claude", "cursor", "copilot", "codex", "chatgpt", "zed", "windsurf"].first { a.contains($0) } ?? actor
    }
    /// How a someone reads on screen.
    nonisolated static func whoName(_ actor: String) -> String {
        switch who(actor) { case "watch": "Neatly"; case "you": "You"; case "chatgpt": "ChatGPT"; case let x: x.capitalized }
    }

    /// Who did things recently ("watch" = Neatly itself, otherwise the agent or person).
    var recentActors: [(actor: String, count: Int, last: Date)] {
        let today = entries.filter { $0.time > Date().addingTimeInterval(-7 * 86400) && !$0.undone }
        return Dictionary(grouping: today, by: { Self.who($0.actor) })
            .map { ($0.key, $0.value.count, $0.value.map(\.time).max() ?? .distantPast) }
            .sorted { $0.last > $1.last }
    }

    // MARK: Actions

    func undo(_ e: JournalEntry) {
        run { _ = try self.engine.executor().undo(e.id) }
    }

    func undoPlan(_ id: String) {
        run { _ = try self.engine.executor().undo(id) }
    }

    func reveal(_ path: String) {
        NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: path)])
    }

    func open(_ path: String) { NSWorkspace.shared.open(URL(fileURLWithPath: path)) }

    /// "Always do this": a rule for files from the same place, so no model is needed next time.
    func alwaysDoThis(_ e: JournalEntry) {
        guard let domain = FileInspector.whereFroms(URL(fileURLWithPath: e.to)).first.flatMap(FileInspector.domain(of:)) else { return }
        let folder = URL(fileURLWithPath: e.to).deletingLastPathComponent().path
        Task {
            do {
                _ = try await engine.call("add_rule", [
                    "description": .string("Files from \(domain) go to \(tilde(folder))"),
                    "source_contains": .string(domain),
                    "to_folder": .string(folder),
                ], actor: "you")
                refresh()
            } catch { self.error = "\(error)" }
        }
    }

    func canAlwaysDo(_ e: JournalEntry) -> Bool {
        FileInspector.whereFroms(URL(fileURLWithPath: e.to)).first != nil
    }

    func accept(_ s: Corrections.Suggestion) {
        Task {
            do {
                _ = try await engine.call("add_rule", ["description": .string(s.description), "source_contains": .string(s.sourceContains),
                                                      "to_folder": .string(s.toFolder)], actor: "you")
                refresh()
            } catch { self.error = "\(error)" }
        }
    }

    func dismiss(_ s: Corrections.Suggestion) { run { self.engine.journal.dismiss(s.id) } }

    func removeRule(_ r: Rule) { run { _ = try self.engine.rules.remove(id: r.id) } }

    /// Loose files in the watched folders steady mode hasn't looked at yet.
    static func openFilesPrivacy() {
        NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_FilesAndFolders")!)
    }

    /// macOS hasn't let Neatly into this folder (the person said Don't Allow, or never answered).
    nonisolated static func cantRead(_ root: String) -> Bool {
        do { _ = try FileManager.default.contentsOfDirectory(atPath: root); return false }
        catch { return (error as NSError).code == NSFileReadNoPermissionError }
    }

    nonisolated static func leftByRoot(_ engine: Engine) -> [String: Int] {
        let s = engine.settings
        let decided = (try? JSONDecoder().decode(Set<String>.self, from: Data(contentsOf: engine.paths.home.appendingPathComponent("watched.json")))) ?? []
        let policy = SafetyPolicy(allowedRoots: s.allowedRoots)
        var out: [String: Int] = [:]
        for root in s.watchRoots {
            out[root] = ((try? FileManager.default.contentsOfDirectory(at: URL(fileURLWithPath: root), includingPropertiesForKeys: nil, options: [.skipsHiddenFiles])) ?? [])
                .filter { !decided.contains($0.path) && policy.refusal(for: $0) == nil }.count
        }
        return out
    }

    /// "just now", "8 minutes ago". Seconds are noise, and go stale between refreshes.
    static func ago(_ d: Date, now: Date = Date()) -> String {
        now.timeIntervalSince(d) < 60 ? "just now" : d.formatted(.relative(presentation: .named))
    }

    /// Does the search box match any of these?
    func matches(_ texts: String?...) -> Bool {
        filter.isEmpty || texts.contains { $0?.localizedCaseInsensitiveContains(filter) == true }
    }

    /// Tidy: the background suggestions open instantly; a full look only when there are none (or asked).
    func tidy() {
        let p = engine.plans.pending()
        if !p.items.isEmpty { plan = p } else { makePlan() }
    }

    func makePlan(onlyNew: Bool = false) {
        guard !planning else { return }
        planning = true
        let engine = engine
        Task.detached {
            var planner = engine.planner()
            planner.onProgress = { d, t in Task { @MainActor in self.progress = (d, t, "files") } }
            let tidy = await planner.plan(engine.settings.watchRoots)
            planner.onProgress = { d, t in Task { @MainActor in self.progress = (d, t, "folders") } }
            var p = tidy.merged(with: await planner.reorganize(engine.settings.documentsDir))
            p.round = 1
            try? engine.plans.save(p)
            await MainActor.run { self.plan = p; self.planning = false }
        }
    }

    func apply(_ plan: Plan, only: Set<String>? = nil) {
        let engine = engine
        Task.detached {
            let r = engine.applyPlan(plan, only: only, actor: "you")
            await MainActor.run { self.plan = nil; self.refresh() }
            // Look again: the new structure can make more sense possible. Stops when a round finds nothing, or at 3.
            guard let round = plan.round, round < 5, !r.done.isEmpty else { return }
            await MainActor.run { self.planning = true; self.progress = (0, 0, "looking again") }
            let next = await engine.planner().reorganize(engine.settings.documentsDir, round: round + 1)
            try? engine.plans.save(next)
            await MainActor.run { self.planning = false; if !next.items.isEmpty { self.plan = next } }
        }
    }

    /// The folder Space looks at (Downloads by default; any folder the person picks or clicks into).
    var spaceRoot: String?
    /// The Connect AI sheet (opened from the sidebar card and from the "best with AI" banners).
    var showConnect = false

    /// When the shown Space report was measured (it's remembered per folder, so opening Space is instant).
    var spaceMeasured: Date?

    /// Show the folder's last measurement right away; measure only when there is none or `recheck`.
    func loadSpace(_ root: String? = nil, recheck: Bool = false) {
        if let root { spaceRoot = root; space = nil; spaceMeasured = nil }
        let target = spaceRoot ?? Self.spaceHome   // everything, then drill down
        let file = spaceCacheFile(target)
        if !recheck, space == nil, let d = try? Data(contentsOf: file),
           let c = try? JSONDecoder().decode(SpaceCache.self, from: d) {
            space = c.report; spaceMeasured = c.measured
            return
        }
        guard !spaceLoading else { return }
        spaceLoading = true
        let engine = engine
        Task.detached {
            let s = engine.settings
            let r = Insights.space(target, policy: SafetyPolicy(allowedRoots: s.allowedRoots))
            let now = Date()
            try? FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try? JSONEncoder().encode(SpaceCache(report: r, measured: now)).write(to: file, options: .atomic)
            await MainActor.run {
                self.spaceLoading = false
                // Only show it if the person is still looking at this folder; otherwise measure the one they picked.
                if (self.spaceRoot ?? Self.spaceHome) == target { self.space = r; self.spaceMeasured = now }
                else if self.space == nil { self.loadSpace() }
            }
        }
    }

    struct SpaceCache: Codable { var report: Insights.SpaceReport; var measured: Date }
    func spaceCacheFile(_ root: String) -> URL {
        let key = canonical(root).replacingOccurrences(of: "/", with: "_")
        return engine.paths.home.appendingPathComponent("space-cache/\(key).json")
    }

    /// Disk free / total, from the volume holding the home folder.
    var disk: (free: Int64, total: Int64)? {
        let v = try? FileManager.default.homeDirectoryForCurrentUser.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey, .volumeTotalCapacityKey])
        guard let free = v?.volumeAvailableCapacityForImportantUsage, let total = v?.volumeTotalCapacity else { return nil }
        return (free, Int64(total))
    }

    func update(_ change: (inout Settings) -> Void) {
        var s = engine.settings
        change(&s)
        run { try self.engine.settingsStore.save(s) }
    }

    func setStartAtLogin(_ on: Bool) {
        let service = WatchService(paths: engine.paths)
        run {
            if on {
                guard let cli = Store.cli else { throw NeatlyError.notFound("bundled neatly tool") }
                if self.engine.settings.watchSince == nil { self.update { $0.watchSince = Date() } }
                try service.install(executable: cli)
            } else {
                try service.uninstall()
            }
        }
    }

    /// The CLI shipped inside the app (Contents/Helpers/neatly): runs the watcher and the MCP server.
    static var cli: URL? {
        let u = Bundle.main.bundleURL.appendingPathComponent("Contents/Helpers/neatly")
        guard FileManager.default.isExecutableFile(atPath: u.path) else { return nil }
        WatchService.clearQuarantine(u)   // the app was opened, so its tool may run too (AI apps launch it directly)
        return u
    }

    private func run(_ body: @escaping () throws -> Void) {
        do { try body(); error = nil } catch { self.error = "\(error)" }
        refresh()
    }
}

extension JournalEntry: @retroactive Identifiable {}

extension JournalEntry {
    var name: String { URL(fileURLWithPath: to).lastPathComponent }
    /// The folder it went to, by a name that means something ("Screenshots", not "2026-12").
    var folder: String {
        var d = URL(fileURLWithPath: to).deletingLastPathComponent()
        while Preset.isTimeFolder(d.lastPathComponent), d.pathComponents.count > 2 { d = d.deletingLastPathComponent() }
        return d.lastPathComponent
    }
    var oldName: String { URL(fileURLWithPath: from).lastPathComponent }
    var oldFolder: String { URL(fileURLWithPath: from).deletingLastPathComponent().lastPathComponent }
    /// Git-style change: renamed (name differs) and/or moved (folder differs).
    var renamed: Bool { oldName != name }
    var moved: Bool { URL(fileURLWithPath: from).deletingLastPathComponent().path != URL(fileURLWithPath: to).deletingLastPathComponent().path }
    var who: String { Store.whoName(actor) }
    /// The person moved it after Neatly placed it: shown, never undoable.
    var isCorrection: Bool { op == "corrected" }
}
