import Foundation

/// Every capability, in one list. CLI subcommands and MCP tools are generated from this.
/// Keep outputs compact: short paths (~), ids, counts. Agents pay for every token.
enum Tools {
    static func all(_ e: Engine) -> [Tool] {
        [
            Tool(name: "status", summary: "What Neatly is doing: model, paused, watched folders, style, recent counts.", params: [], mutates: false) { _, _ in
                let s = e.settings
                let recent = (try? e.journal.recent(limit: 500)) ?? []
                let today = recent.filter { Calendar.current.isDateInToday($0.time) && !$0.undone && $0.op != "mkdir" }
                return AnyEncodable(StatusOut(
                    model: ModelDecider.availability, brain: e.brain().modelName, paused: s.paused,
                    watching: s.watchRoots.map(tilde), style: s.style.rawValue, trust: s.trust.rawValue, preset: s.preset,
                    rules: e.rules.all().count, tidiedToday: today.count, home: tilde(e.paths.home.path),
                    service: { let w = WatchService(paths: e.paths); return w.isRunning ? "running" : w.isInstalled ? "installed" : "off" }()))
            },

            Tool(name: "describe", summary: "Inspect one file: its summary card, what Neatly thinks it is, and the best existing folders for it.",
                 params: [ToolParam("path", "string", required: true, "File path")], mutates: false) { a, _ in
                let url = URL(fileURLWithPath: expand(a["path"]!.string!))
                guard FileManager.default.fileExists(atPath: url.path) else { throw NeatlyError.notFound(url.path) }
                let card = FileInspector.card(for: url)
                let j = await e.brain().judge(card)
                let p = e.planner()
                let map = FolderMap(roots: p.roots, policy: p.policy)
                var c = card; c.path = tilde(c.path)
                // Neatly is not a way to read files outside the person's folders.
                if !p.policy.isInsideAllowedRoot(canonical(url.path)) { c.textSnippet = nil }
                return AnyEncodable(DescribeOut(card: c, judgment: j,
                    homes: map.rank(card, j).map { PlacementMatch(folder: tilde($0.folder), score: $0.score, why: $0.why) },
                    untouchable: p.policy.refusal(for: url)))
            },

            Tool(name: "plan", summary: "Propose renames/moves for files or folders. Changes nothing. Review, optionally revise_plan, then apply.",
                 params: [
                    ToolParam("paths", "array", "Files or folders (default: watched folders)", items: "string"),
                    ToolParam("style", "string", "auto (mirror the person), flat (no subfolders), nested (group clusters)", options: FolderStyle.allCases.map(\.rawValue)),
                    ToolParam("into", "string", "Put everything into this one folder (~/…, absolute, or relative to Documents)"),
                    ToolParam("max_depth", "integer", "Deepest folder level to create or file into (default from settings)"),
                    ToolParam("group_threshold", "integer", "Files needed before a new folder is made"),
                    ToolParam("rename", "boolean", "false keeps every name as is"),
                 ], mutates: false) { a, _ in
                let scope = a["paths"]?.strings ?? e.settings.watchRoots
                let opts = PlanOptions(
                    style: a["style"]?.string.flatMap(FolderStyle.init(rawValue:)),
                    maxDepth: a["max_depth"]?.double.map(Int.init),
                    groupThreshold: a["group_threshold"]?.double.map(Int.init),
                    into: a["into"]?.string, rename: a["rename"]?.bool)
                let plan = await e.planner().plan(scope.map(expand), options: opts)
                try e.plans.save(plan)
                return AnyEncodable(PlanOut(plan))
            },

            Tool(name: "tell", summary: "Turn a plain sentence into a rule, e.g. 'receipts go in Finance'. Without save: shows what Neatly understood and the files it would match. With save: saves the rule and returns a plan (plan_id) of what it would move now, folders included; apply it to move them.",
                 params: [ToolParam("text", "string", required: true, "What the person said"),
                          ToolParam("save", "boolean", "Save the rule (default false: preview only)")], mutates: true) { a, actor in
                let draft = try await Tell.draft(a["text"]!.string!, settings: e.settings, useModel: e.settings.brain != "heuristic", actor: actor)
                let plan = e.planner().tidy(for: draft.rule)
                var out = TellOut(understood: draft.understood, words: draft.words, folder: draft.folder, folderExists: draft.folderExists,
                                  matchCount: plan.items.count, matchesNow: plan.items.prefix(10).map { tilde($0.source) }, saved: nil, planId: nil)
                if a["save"]?.bool == true {
                    try e.rules.add(draft.rule)
                    out.saved = draft.rule.id
                    if !plan.items.isEmpty { try e.plans.save(plan); out.planId = plan.id }
                }
                return AnyEncodable(out)
            },

            Tool(name: "chat", summary: "What the app's Tell Neatly box does with one sentence: a rule ('receipts go in Finance'), find ('where's my lease'), why ('why did you move scan0007'), undo ('undo that'), tidy ('clean up my Desktop'), or leave alone ('don't touch my Projects folder'). Changes nothing: returns the answer and the one button to offer (undo_id → undo, target → leave_alone, plan_id → apply, tell → tell save=true).",
                 params: [ToolParam("text", "string", required: true, "What the person said")], mutates: false) { a, actor in
                AnyEncodable(try await e.chat(a["text"]!.string!, actor: actor))
            },

            Tool(name: "leave_alone", summary: "Keep Neatly out of a folder or file: tags it neatly-ignore (visible in Finder), so nothing in it is ever moved or renamed. on=false removes the tag.",
                 params: [ToolParam("path", "string", required: true, "Folder or file (~/… or absolute)"),
                          ToolParam("on", "boolean", "false to let Neatly back in (default true)")], mutates: true) { a, _ in
                let path = canonical(expand(a["path"]!.string!))
                guard SafetyPolicy(allowedRoots: e.settings.allowedRoots).isInsideAllowedRoot(path), FileManager.default.fileExists(atPath: path) else { throw NeatlyError.badArgument("not one of your folders: \(tilde(path))") }
                let on = a["on"]?.bool ?? true
                try SafetyPolicy.setIgnored(URL(fileURLWithPath: path), on)
                return AnyEncodable(["path": tilde(path), "ignored": on ? "yes" : "no"])
            },

            Tool(name: "look", summary: "Take a full look at the watched folders now (the same as the scheduled look every `lookHours`): does what it is sure of, refreshes pending suggestions. Returns counts.",
                 params: [], mutates: true) { _, _ in
                AnyEncodable(await Watcher(engine: e).look())
            },

            Tool(name: "vocabulary", summary: "The person's own words, merged over Neatly's defaults: subjects (name → words/course prefixes), groupNames (name word → subfolder), synonyms, abbreviations, carriers (sites that only carry files), stopwords. Pass json to replace it.",
                 params: [ToolParam("json", "string", "New vocabulary as JSON, e.g. {\"subjects\": {\"Global Health\": [\"glhs\"]}}. Omit to read.")], mutates: true) { a, _ in
                let url = e.paths.home.appendingPathComponent("vocabulary.json")
                if let j = a["json"]?.string {
                    _ = try JSONDecoder().decode(Vocabulary.Extra.self, from: Data(j.utf8))   // refuse what wouldn't load
                    try Data(j.utf8).write(to: url, options: .atomic)
                    Vocabulary.load(from: url)
                }
                let current = (try? JSONDecoder().decode(Vocabulary.Extra.self, from: Data(contentsOf: url))) ?? Vocabulary.Extra()
                return AnyEncodable(current)
            },

            Tool(name: "presets", summary: "List presets (the defaults Neatly follows): built-in, edited, or the person's own; which is active.",
                 params: [], mutates: false) { _, _ in
                AnyEncodable(Preset.all(dir: e.presetsDir).map { PresetOut(name: $0.name, summary: $0.summary, builtIn: Preset.isBuiltIn($0.name),
                                                          edited: Preset.isEdited($0.name, dir: e.presetsDir), active: $0.name == e.settings.preset) })
            },

            Tool(name: "preset", summary: "Show one preset in full, as the JSON that save_preset takes. Edit it and save it back to change how Neatly decides.",
                 params: [ToolParam("name", "string", required: true, "Preset name")], mutates: false) { a, _ in
                AnyEncodable(Preset.named(a["name"]?.string ?? "", dir: e.presetsDir))
            },

            Tool(name: "save_preset", summary: "Save a preset from JSON (same shape as `preset`). Same name as a built-in = an edited copy (reset_preset restores it). Set active=true to use it now.",
                 params: [ToolParam("json", "string", required: true, "The preset as a JSON string"),
                          ToolParam("active", "boolean", "Switch to it")], mutates: true) { a, _ in
                let p = try PresetStore.decode(Data((a["json"]?.string ?? "").utf8))
                let url = try PresetStore.save(p, dir: e.presetsDir)
                if a["active"]?.bool == true { var s = e.settings; s.preset = p.name; try e.settingsStore.save(s) }
                return AnyEncodable(["saved": p.name, "file": tilde(url.path)])
            },

            Tool(name: "import_preset", summary: "Import a preset from a .json file (e.g. one someone shared). Set active=true to use it now.",
                 params: [ToolParam("path", "string", required: true, "Path to the .json file"),
                          ToolParam("active", "boolean", "Switch to it")], mutates: true) { a, _ in
                let from = URL(fileURLWithPath: expand(a["path"]?.string ?? ""))
                guard from.pathExtension.lowercased() == "json" else { throw NeatlyError.badArgument("path must be a .json file") }
                let p: Preset
                do { p = try PresetStore.importFile(from, dir: e.presetsDir) }
                catch let err as NeatlyError { throw err }
                catch { throw NeatlyError.badArgument("not a Neatly preset") }
                if a["active"]?.bool == true { var s = e.settings; s.preset = p.name; try e.settingsStore.save(s) }
                return AnyEncodable(["imported": p.name])
            },

            Tool(name: "export_preset", summary: "Write a preset to a .json file to share it.",
                 params: [ToolParam("name", "string", required: true, "Preset name"), ToolParam("path", "string", required: true, "Where to write the new .json (never an existing file)")], mutates: true) { a, _ in
                let to = URL(fileURLWithPath: expand(a["path"]?.string ?? ""))
                guard to.pathExtension.lowercased() == "json" else { throw NeatlyError.badArgument("path must end in .json") }
                try SafetyPolicy(allowedRoots: e.settings.allowedRoots).checkDestination(to)   // inside their folders, never overwriting
                try PresetStore.export(a["name"]?.string ?? "", to: to, dir: e.presetsDir)
                return AnyEncodable(["exported": tilde(to.path)])
            },

            Tool(name: "reset_preset", summary: "Undo edits to a built-in preset, or delete one of the person's own (falls back to default if it was active).",
                 params: [ToolParam("name", "string", required: true, "Preset name")], mutates: true) { a, _ in
                let name = a["name"]?.string ?? ""
                try PresetStore.reset(name, dir: e.presetsDir)
                if !Preset.all(dir: e.presetsDir).contains(where: { $0.name == e.settings.preset }) { var s = e.settings; s.preset = "default"; try e.settingsStore.save(s) }
                return AnyEncodable(["reset": name])
            },

            Tool(name: "reorganize", summary: "One round of reorganizing Documents (proposed, never auto): tuck subject folders under a parent, take out misfits, file loose top-level files. Apply it, then call again with round+1 to see what the new structure makes possible; stop when it returns no items or at round 5. Unchecked items (apply with ids) are never proposed again.",
                 params: [ToolParam("round", "integer", "Which round this is (default 1)")], mutates: false) { a, _ in
                let p = await e.planner().reorganize(e.settings.documentsDir, round: a["round"]?.double.map(Int.init) ?? 1)
                try e.plans.save(p)
                return AnyEncodable(PlanOut(p))
            },

            Tool(name: "eval", summary: "Measure placement on the person's own folders (read-only): take files they already filed, pretend each just arrived, check whether Neatly would put it back. Returns accuracy, precision (when it acts, how often right), results by folder fullness, and the worst mistakes.",
                 params: [ToolParam("paths", "array", "Roots to test (default: Documents and Downloads)", items: "string"),
                          ToolParam("per_folder", "integer", "Files sampled per folder (default 3)"),
                          ToolParam("limit", "integer", "Max files (default 200)"),
                          ToolParam("replay", "boolean", "Instead: re-decide every file Neatly moved out of Downloads and compare with where it is now")], mutates: false) { a, _ in
                let s = e.settings
                let roots = (a["paths"]?.strings ?? [s.documentsDir, s.downloadsDir]).map(expand)
                if a["replay"]?.bool == true {
                    return AnyEncodable(await PlacementEval(planner: e.planner()).replay(from: s.downloadsDir, journal: e.journal,
                        roots: roots + [s.picturesDir, s.moviesDir, s.musicDir, s.desktopDir].map(expand), limit: a["limit"]?.double.map(Int.init) ?? 400))
                }
                return AnyEncodable(await PlacementEval(planner: e.planner()).run(roots: roots,
                    perFolder: a["per_folder"]?.double.map(Int.init) ?? 3, limit: a["limit"]?.double.map(Int.init) ?? 200))
            },

            Tool(name: "tune", summary: "Start here to fine-tune Neatly to this person (for a capable agent): returns the playbook. Learn their folders, measure with eval, then write their words (vocabulary), rules (add_rule) and preset (save_preset), fix and apply a plan, measure again, report. Read-only itself.",
                 params: [], mutates: false) { _, _ in
                let s = e.settings
                return AnyEncodable(TuneOut(
                    now: "preset \(s.preset), \(e.rules.all().count) rules, trust \(s.trust.rawValue), watching \(s.watchRoots.map(tilde).joined(separator: ", "))",
                    playbook: [
                        "1 Learn them: status, rules, vocabulary, learned (their own corrections), tree path=~/Documents depth=2, tree path=~/Downloads depth=1. Note what they are: courses, jobs, clients, projects, and the folder names they use for each.",
                        "2 Measure: eval limit=120. Write down precision and read every mistake: each one is a preference Neatly hasn't learned.",
                        "3 Words: vocabulary json=… adds their subjects (course codes, project names, topic words), synonyms and group names. Merge with what vocabulary returns; never drop their words.",
                        "4 Rules: add_rule for each pattern that keeps coming back (a client, a document type, a course). Point to_folder at a folder they ALREADY have; prefer text_contains or name_matches; write the description in their words.",
                        "5 Preset: preset name=<active> returns its JSON. Change only fields that exist, set \"name\" to \"Mine\" and \"summary\" to what you changed, then save_preset json=<that JSON> active=true.",
                        "6 Propose: plan paths=[~/Downloads] and reorganize round=1. Read every item and its why. revise_plan: drop guesses, wrong homes and anything private you are unsure of; redirect with to. Never move files into Downloads or out of their projects.",
                        "7 Show the person the list (from → to) and apply only with their yes; apply plan_id=… only=[…] (unchecked items are never proposed again).",
                        "8 Measure again: eval limit=120. If precision dropped, remove_rule or revert the vocabulary change that caused it.",
                        "9 Report: words added, rules added, preset changes, moves made, precision before → after. Remind them every move is in activity and undo reverses it.",
                    ],
                    limits: "You cannot delete or overwrite; every move is journaled under your name and undoable. Stay inside their folders; skip code projects, hidden files and anything tagged neatly-ignore (leave_alone)."))
            },

            Tool(name: "pending", summary: "Suggestions Neatly collected in the background (things it wasn't sure enough to do alone). Apply with apply plan_id=pending (all or `only`), or edit with revise_plan plan_id=pending.",
                 params: [], mutates: false) { _, _ in AnyEncodable(PlanOut(e.plans.pending())) },

            Tool(name: "misfits", summary: "Find files that don't belong in the folder they're in (a photo among purchase orders) and plan moves to a better home. Changes nothing; never automatic. Then `apply`.",
                 params: [ToolParam("paths", "array", "Folders to check, with subfolders (default: Documents)", items: "string"),
                          ToolParam("depth", "integer", "How deep to look (default 3)")], mutates: false) { a, _ in
                let scope = a["paths"]?.strings ?? [e.settings.documentsDir]
                let plan = await e.planner().misfitPlan(scope.map(expand), depth: a["depth"]?.double.map(Int.init) ?? 3)
                try e.plans.save(plan)
                return AnyEncodable(PlanOut(plan))
            },

            Tool(name: "revise_plan", summary: "Change a plan before applying: per item set a new folder ('to'), a new file name ('name'), or drop it.",
                 params: [
                    ToolParam("plan_id", "string", required: true, "Plan id from plan"),
                    ToolParam("changes", "array", required: true, "List of {id, to?, name?, drop?}", items: "object"),
                 ], mutates: false) { a, _ in
                var plan = a["plan_id"]!.string! == "pending" ? e.plans.pending() : try e.plans.load(a["plan_id"]!.string!)
                guard case .array(let changes)? = a["changes"] else { throw NeatlyError.badArgument("changes must be a list") }
                var unknown: [String] = []
                for case .object(let c) in changes {
                    guard let id = c["id"]?.string, let i = plan.items.firstIndex(where: { $0.id == id }) else { unknown.append(c["id"]?.string ?? "?"); continue }
                    if c["drop"]?.bool == true { plan.items.remove(at: i); continue }
                    var item = plan.items[i]
                    var dest = URL(fileURLWithPath: item.destination)
                    if let to = c["to"]?.string {
                        let folder = e.planner().resolve(to)
                        dest = URL(fileURLWithPath: folder).appendingPathComponent(dest.lastPathComponent)
                    }
                    if let name = c["name"]?.string {
                        var n = NameQuality.sanitize(name)
                        guard !n.isEmpty, !n.hasPrefix(".") else { throw NeatlyError.badArgument("item \(id): '\(name)' isn't a usable name") }
                        let ext = URL(fileURLWithPath: item.source).pathExtension
                        if !ext.isEmpty && !n.lowercased().hasSuffix("." + ext.lowercased()) { n += "." + ext }
                        dest = dest.deletingLastPathComponent().appendingPathComponent(n)
                    }
                    let src = URL(fileURLWithPath: item.source)
                    item.destination = dest.path
                    item.renames = dest.lastPathComponent != src.lastPathComponent
                    item.moves = dest.deletingLastPathComponent().path != src.deletingLastPathComponent().path
                    item.newFolder = !FileManager.default.fileExists(atPath: dest.deletingLastPathComponent().path)
                    item.why.append("revised")
                    item.decidedBy = "agent"
                    plan.items[i] = item
                }
                if !unknown.isEmpty { throw NeatlyError.badArgument("no item \(unknown.joined(separator: ", ")) in plan \(plan.id); nothing changed") }
                try e.plans.save(plan)
                return AnyEncodable(PlanOut(plan))
            },

            Tool(name: "apply", summary: "Apply a plan (all items, or only some ids). Every action is journaled and undoable.",
                 params: [
                    ToolParam("plan_id", "string", required: true, "Plan id"),
                    ToolParam("only", "array", "Item ids to apply (default all)", items: "string"),
                    ToolParam("auto_only", "boolean", "Only items Neatly would do on its own"),
                 ], mutates: true) { a, actor in
                let plan = a["plan_id"]!.string! == "pending" ? e.plans.pending() : try e.plans.load(a["plan_id"]!.string!)
                let r = e.applyPlan(plan, only: a["only"]?.strings.map(Set.init), autoOnly: a["auto_only"]?.bool ?? false, actor: actor)
                return AnyEncodable(ApplyResult(planId: r.planId, done: r.done.map { .init(item: $0.item, action: $0.action, to: tilde($0.to)) }, failed: r.failed))
            },

            Tool(name: "rename", summary: "Rename one file in place.",
                 params: [ToolParam("path", "string", required: true, "File"), ToolParam("name", "string", required: true, "New name (extension kept if omitted)")],
                 mutates: true) { a, actor in
                let src = URL(fileURLWithPath: expand(a["path"]!.string!))
                var n = NameQuality.sanitize(a["name"]!.string!)
                guard !n.isEmpty, !n.hasPrefix(".") else { throw NeatlyError.badArgument("'\(a["name"]!.string!)' isn't a usable name") }
                if !src.pathExtension.isEmpty && !n.lowercased().hasSuffix("." + src.pathExtension.lowercased()) { n += "." + src.pathExtension }
                let entry = try e.executor().move(src, to: src.deletingLastPathComponent().appendingPathComponent(n), op: "rename", actor: actor)
                return AnyEncodable(ActionOut(id: entry.id, from: tilde(entry.from), to: tilde(entry.to)))
            },

            Tool(name: "move", summary: "Move one file into a folder (created if needed). Never overwrites.",
                 params: [ToolParam("path", "string", required: true, "File"), ToolParam("to", "string", required: true, "Destination folder")],
                 mutates: true) { a, actor in
                let src = URL(fileURLWithPath: expand(a["path"]!.string!))
                let dest = SafetyPolicy.freeURL(URL(fileURLWithPath: expand(a["to"]!.string!)).appendingPathComponent(src.lastPathComponent))
                let entry = try e.executor().move(src, to: dest, op: "move", actor: actor)
                return AnyEncodable(ActionOut(id: entry.id, from: tilde(entry.from), to: tilde(entry.to)))
            },

            Tool(name: "undo", summary: "Undo an action id, a whole plan id, or (no id) the most recent change.",
                 params: [ToolParam("id", "string", "Action id (a…) or plan id (p…)")], mutates: true) { a, _ in
                AnyEncodable(try e.executor().undo(a["id"]?.string))
            },

            Tool(name: "activity", summary: "Recent changes, newest first, with who did them.",
                 params: [ToolParam("limit", "integer", "Default 20")], mutates: false) { a, _ in
                let rows = try e.journal.recent(limit: Int(a["limit"]?.double ?? 20))
                return AnyEncodable(rows.map { ActivityOut(id: $0.id, plan: $0.planId, op: $0.op, from: tilde($0.from), to: tilde($0.to), by: $0.actor, time: $0.time, undone: $0.undone) })
            },

            Tool(name: "learned", summary: "What Neatly learned from the person: files they moved or renamed after Neatly placed them (corrections), and rules worth adding because of them. Accept one with add_rule; dismiss with dismiss_suggestion.",
                 params: [ToolParam("check", "boolean", "Look for new corrections first (default true; records them)")], mutates: true) { a, _ in
                let c = Corrections(journal: e.journal)
                if a["check"]?.bool ?? true { c.check() }
                let recent = e.journal.corrections(limit: 20).map { ["from": tilde($0.neatlyPath), "to": tilde($0.userPath), "category": $0.category ?? ""] }
                return AnyEncodable(LearnedOut(corrections: recent, suggestions: c.suggestions(existing: e.rules.all()),
                                               judgmentsCached: e.judgments.count))
            },

            Tool(name: "dismiss_suggestion", summary: "Never suggest this rule again.",
                 params: [ToolParam("id", "string", required: true, "Suggestion id from `learned`")], mutates: true) { a, _ in
                e.journal.dismiss(a["id"]!.string!)
                return AnyEncodable(["dismissed": a["id"]!.string!])
            },

            Tool(name: "rules", summary: "List rules. Rules run before the model, so they are free and instant.", params: [], mutates: false) { _, _ in
                AnyEncodable(e.rules.all())
            },

            Tool(name: "add_rule", summary: "Save a rule. Give at least one condition. Returns files in watched folders it would match right now.",
                 params: [
                    ToolParam("description", "string", required: true, "Plain sentence, e.g. 'Figma invoices go to Invoices/Figma'"),
                    ToolParam("source_contains", "string", "Download URL contains, e.g. 'figma.com'"),
                    ToolParam("name_matches", "string", "Regex on the file name"),
                    ToolParam("extensions", "array", "e.g. [\"pdf\"]", items: "string"),
                    ToolParam("text_contains", "array", "Any of these words in the text", items: "string"),
                    ToolParam("kind", "string", "File kind", options: ["document", "image", "video", "audio", "archive", "installer", "code", "spreadsheet", "presentation", "other"]),
                    ToolParam("from_folder", "string", "Only files already inside this folder (~/… or absolute), e.g. everything in ~/Documents/photo"),
                    ToolParam("to_folder", "string", "Destination (~/…, absolute, or relative to Documents)"),
                    ToolParam("rename_to", "string", "Template: {stem} {date} {month} {domain}"),
                 ], mutates: true) { a, actor in
                let rule = Rule(id: "r" + String(UUID().uuidString.prefix(5)).lowercased(), description: a["description"]!.string!,
                                sourceContains: a["source_contains"]?.string, nameMatches: a["name_matches"]?.string,
                                extensions: a["extensions"]?.strings, textContains: a["text_contains"]?.strings,
                                kind: a["kind"]?.string.flatMap(FileKind.init(rawValue:)),
                                fromFolder: a["from_folder"]?.string,
                                toFolder: a["to_folder"]?.string, renameTo: a["rename_to"]?.string,
                                enabled: true, createdBy: actor, created: Date())
                if rule.sourceContains == nil && rule.nameMatches == nil && rule.extensions == nil && rule.textContains == nil && rule.kind == nil && rule.fromFolder == nil {
                    throw NeatlyError.badArgument("a rule needs at least one condition")
                }
                if rule.toFolder == nil && rule.renameTo == nil { throw NeatlyError.badArgument("a rule needs to_folder or rename_to") }
                if let r = rule.nameMatches, let why = Rule.safePattern(r) { throw NeatlyError.badArgument("name_matches \(why)") }
                try e.rules.add(rule)
                let p = e.planner()
                let matches = p.candidates(e.settings.watchRoots).files.filter { rule.matches(FileInspector.card(for: $0)) }
                return AnyEncodable(RuleOut(rule: rule, matchesNow: matches.prefix(10).map { tilde($0.path) }, matchCount: matches.count))
            },

            Tool(name: "remove_rule", summary: "Delete a rule by id.", params: [ToolParam("id", "string", required: true, "Rule id")], mutates: true) { a, _ in
                AnyEncodable(["removed": try e.rules.remove(id: a["id"]!.string!)])
            },

            Tool(name: "space", summary: "What's taking space under a folder: totals by kind, and reclaimable buckets (large, untouched 90d, installers, duplicates).",
                 params: [ToolParam("path", "string", "Folder (default: home)")], mutates: false) { a, _ in
                let root = expand(a["path"]?.string ?? "~")
                let home = canonical(FileManager.default.homeDirectoryForCurrentUser.path)
                guard root == home || root.hasPrefix(home + "/") else { throw NeatlyError.unsafe("space looks inside the home folder only") }
                var r = Insights.space(root, policy: SafetyPolicy(allowedRoots: e.settings.allowedRoots))
                r.path = tilde(r.path)
                r.reclaimable = r.reclaimable.map { b in var b = b; b.top = b.top.map { .init(path: tilde($0.path), bytes: $0.bytes) }; return b }
                return AnyEncodable(r)
            },

            Tool(name: "search", summary: "Find files by name or content (Spotlight) in Neatly's folders.",
                 params: [ToolParam("query", "string", required: true, "Words to find"), ToolParam("limit", "integer", "Default 20")], mutates: false) { a, _ in
                AnyEncodable(Insights.search(a["query"]!.string!, in: e.settings.allowedRoots, limit: Int(a["limit"]?.double ?? 20)).map(tilde))
            },

            Tool(name: "tree", summary: "Folder outline with file counts and a few sample names. Use it to learn how the person organizes.",
                 params: [ToolParam("path", "string", "Folder (default: Documents)"), ToolParam("depth", "integer", "Default 2")], mutates: false) { a, _ in
                let root = expand(a["path"]?.string ?? e.settings.documentsDir)
                guard SafetyPolicy(allowedRoots: e.settings.allowedRoots).isInsideAllowedRoot(root) else { throw NeatlyError.unsafe("tree looks inside Neatly's folders only") }
                return AnyEncodable(Insights.tree(root, depth: min(Int(a["depth"]?.double ?? 2), 6)))
            },

            Tool(name: "settings", summary: "Read settings.", params: [], mutates: false) { _, _ in AnyEncodable(e.settings) },

            Tool(name: "when_full", summary: "The person's 'when a folder fills up' rules: once a folder has more than `over` new loose files (any, a kind, or extensions), Neatly sorts them all at once. None by default. No arguments lists them; folder+over adds one; remove=id deletes; id+enabled turns one on or off.",
                 params: [
                    ToolParam("folder", "string", "A watched folder, e.g. ~/Downloads"),
                    ToolParam("over", "integer", "Sort once there are more than this many new files (1 or more)"),
                    ToolParam("kind", "string", "Only this kind of file (default: any)", options: ["document", "image", "video", "audio", "archive", "installer", "code", "spreadsheet", "presentation", "other"]),
                    ToolParam("extensions", "array", "Only these extensions, e.g. [pdf]", items: "string"),
                    ToolParam("id", "string", "A rule's id, with enabled"),
                    ToolParam("enabled", "boolean", "Turn the rule with this id on or off"),
                    ToolParam("remove", "string", "Id of a rule to delete"),
                 ], mutates: true) { a, _ in
                var s = e.settings
                if let id = a["remove"]?.string {
                    guard s.whenFull.contains(where: { $0.id == id }) else { throw NeatlyError.badArgument("no when_full rule \(id)") }
                    s.whenFull.removeAll { $0.id == id }
                } else if let id = a["id"]?.string, let on = a["enabled"]?.bool {
                    guard let i = s.whenFull.firstIndex(where: { $0.id == id }) else { throw NeatlyError.badArgument("no when_full rule \(id)") }
                    s.whenFull[i].enabled = on
                } else if let f = a["folder"]?.string {
                    guard let n = a["over"]?.double, n >= 1 else { throw NeatlyError.badArgument("over: 1 or more") }
                    let folder = canonical(expand(f))
                    guard s.watchRoots.map(canonical).contains(folder) else { throw NeatlyError.badArgument("\(f) isn't a watched folder (watching \(s.watchRoots.map(tilde).joined(separator: ", ")))") }
                    let exts = a["extensions"]?.strings.map { $0.map { $0.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: ". ")) }.filter { !$0.isEmpty } }
                    s.whenFull.append(WhenFull(folder: folder, over: Int(n), kind: a["kind"]?.string.flatMap(FileKind.init(rawValue:)), extensions: exts?.isEmpty == true ? nil : exts))
                } else if a["over"] != nil || a["kind"] != nil || a["extensions"] != nil || a["enabled"] != nil || a["id"] != nil {
                    throw NeatlyError.badArgument("adding needs folder and over; enabled needs id")
                }
                if s != e.settings { try e.settingsStore.save(s) }
                return AnyEncodable(s.whenFull.map { WhenFullOut(id: $0.id, rule: $0.sentence, folder: tilde($0.folder), over: $0.over, enabled: $0.enabled) })
            },

            Tool(name: "set", summary: "Change settings: trust (careful|balanced|bold), style (auto|flat|nested), max_depth, group_threshold, grace_seconds, brain (auto|heuristic), paused, look_hours.",
                 params: [
                    ToolParam("trust", "string", "How bold", options: TrustLevel.allCases.map(\.rawValue)),
                    ToolParam("style", "string", "Folder style", options: FolderStyle.allCases.map(\.rawValue)),
                    ToolParam("max_depth", "integer", "Deepest folder level"),
                    ToolParam("group_threshold", "integer", "Files before a new folder"),
                    ToolParam("grace_seconds", "number", "Rest time before touching new files"),
                    ToolParam("brain", "string", "auto or heuristic", options: ["auto", "heuristic"]),
                    ToolParam("paused", "boolean", "Pause watching"),
                    ToolParam("watch", "array", "Folders to watch", items: "string"),
                    ToolParam("steady", "boolean", "Tidy older loose files one at a time while idle"),
                    ToolParam("preset", "string", "Defaults bundle: a name from the presets tool"),
                    ToolParam("look_hours", "number", "Hours between full looks at the watched folders (0 = never)"),
                    ToolParam("look_only_charging", "boolean", "Full looks wait until the Mac is plugged in"),
                    ToolParam("sort_old", "boolean", "Also move old files without asking: files from before Neatly, loose Documents files, and leftover pictures, videos and archives"),
                 ], mutates: true) { a, _ in
                var s = e.settings
                if let v = a["trust"]?.string { guard let t = TrustLevel(rawValue: v) else { throw NeatlyError.badArgument("trust") }; s.trust = t }
                if let v = a["style"]?.string { guard let t = FolderStyle(rawValue: v) else { throw NeatlyError.badArgument("style") }; s.style = t }
                if let v = a["max_depth"]?.double { s.maxDepth = max(0, Int(v)) }
                if let v = a["group_threshold"]?.double { s.groupThreshold = max(2, Int(v)) }
                if let v = a["grace_seconds"]?.double { s.graceSeconds = max(0, v) }
                if let v = a["brain"]?.string { s.brain = v }
                if let v = a["paused"]?.bool { s.paused = v }
                if let v = a["watch"]?.strings {
                    for p in v { if let r = Settings.watchRefusal(p) { throw NeatlyError.badArgument("can't watch \(p): \(r)") } }
                    s.watchRoots = v.map(expand)
                }
                if let v = a["steady"]?.bool { s.steady = v }
                if let v = a["look_hours"]?.double { s.lookHours = max(0, v) }
                if let v = a["look_only_charging"]?.bool { s.lookOnlyCharging = v }
                if let v = a["sort_old"]?.bool { s.sortOld = v }
                if let v = a["preset"]?.string { guard Preset.all(dir: e.presetsDir).contains(where: { $0.name == v }) else { throw NeatlyError.badArgument("preset") }; s.preset = v }
                try e.settingsStore.save(s)
                return AnyEncodable(s)
            },
        ]
    }
}

// MARK: - Output shapes (compact on purpose)

struct WhenFullOut: Encodable { var id, rule, folder: String; var over: Int; var enabled: Bool }

struct StatusOut: Encodable {
    var model, brain: String; var paused: Bool; var watching: [String]; var style, trust, preset: String
    var rules, tidiedToday: Int; var home: String; var service: String
}

struct DescribeOut: Encodable { var card: FileCard; var judgment: Judgment; var homes: [PlacementMatch]; var untouchable: String? }

struct ActionOut: Encodable { var id, from, to: String }

struct ActivityOut: Encodable { var id: String; var plan: String?; var op, from, to, by: String; var time: Date; var undone: Bool }

struct LearnedOut: Encodable { var corrections: [[String: String]]; var suggestions: [Corrections.Suggestion]; var judgmentsCached: Int }

struct RuleOut: Encodable { var rule: Rule; var matchesNow: [String]; var matchCount: Int }

struct PlanOut: Encodable {
    var id: String; var brain: String; var style: String
    var items: [Item]; var skipped: Int; var skippedReasons: [String: Int]
    struct Item: Encodable {
        var id: String; var from: String; var to: String
        var confidence: Double; var auto: Bool; var by: String; var why: String
    }
    init(_ p: Plan) {
        id = p.id; brain = p.brain; style = p.style.rawValue
        items = p.items.map {
            Item(id: $0.id, from: tilde($0.source), to: tilde($0.destination), confidence: $0.confidence,
                 auto: $0.auto, by: $0.decidedBy, why: $0.why.joined(separator: "; "))
        }
        skipped = p.skipped.count
        skippedReasons = Dictionary(grouping: p.skipped, by: \.reason).mapValues(\.count)
    }
}


public struct PresetOut: Codable, Sendable { public var name, summary: String; public var builtIn, edited, active: Bool }


extension Engine {
    /// Apply a plan and keep the plan store straight. For the pending list, what was done and what the
    /// person left unchecked (now dismissed) both leave the list.
    public func applyPlan(_ plan: Plan, only: Set<String>? = nil, autoOnly: Bool = false, actor: String) -> NeatlyCore.ApplyResult {
        let r = executor().apply(plan, only: only, autoOnly: autoOnly, actor: actor)
        if plan.id == "pending" {
            let done = Set(r.done.compactMap { d in plan.items.first { $0.id == d.item }?.source })
            let declined = only.map { o in Set(plan.items.filter { !o.contains($0.id) }.map(\.source)) } ?? []
            plans.removePending(sources: done.union(autoOnly ? [] : declined))
        } else {
            var p = plan; p.applied = true; try? plans.save(p)
        }
        return r
    }
}

public struct TellOut: Codable, Sendable, Equatable {
    public var understood: String
    public var words: [String]
    public var folder: String
    public var folderExists: Bool
    public var matchCount: Int
    public var matchesNow: [String]
    public var saved: String?
    public var planId: String?
}

struct TuneOut: Encodable { let now: String; let playbook: [String]; let limits: String }

