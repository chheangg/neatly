import Foundation

/// One proposed change for one file. Nothing happens until a plan is applied.
public struct PlanItem: Codable, Sendable, Equatable {
    public var id: String              // short, unique within the plan ("1", "2"…)
    public var source: String
    public var destination: String    // full path after rename and/or move
    public var renames: Bool
    public var moves: Bool
    public var newFolder: Bool         // destination folder does not exist yet
    public var category: Category
    public var topic: String?
    public var confidence: Double
    public var decidedBy: String       // "rule:<id>" | "model" | "heuristic"
    public var why: [String]
    /// Whether Neatly would do this on its own (confidence vs earned trust). Agents may apply anyway.
    public var auto: Bool
    /// The item moves a whole folder (regrouping, e.g. Chemistry → School/Chemistry). Never automatic.
    public var folder: Bool? = nil
}

public struct PlanSkip: Codable, Sendable, Equatable {
    public var path: String
    public var reason: String
}

public struct Plan: Codable, Sendable, Equatable {
    public var id: String
    public var created: Date
    public var scope: [String]
    public var brain: String
    public var options: PlanOptions
    public var style: FolderStyle      // the style actually used (auto resolved)
    public var items: [PlanItem]
    public var skipped: [PlanSkip]
    public var applied: Bool
    public var round: Int? = nil        // reorganize: which look this is (1, 2, 3)

    /// A suggestion the person turned down once is never proposed again.
    public static func skipKey(_ i: PlanItem) -> String {
        "skip:" + i.source + "→" + URL(fileURLWithPath: i.destination).deletingLastPathComponent().path
    }
    public func withoutDismissed(_ journal: Journal) -> Plan {
        var p = self; p.items = items.filter { !journal.isDismissed(Self.skipKey($0)) }; return p
    }
}

public final class PlanStore: @unchecked Sendable {
    let dir: URL
    public init(dir: URL) { self.dir = dir }

    public func save(_ p: Plan) throws {
        let e = JSONEncoder(); e.outputFormatting = [.prettyPrinted, .sortedKeys]; e.dateEncodingStrategy = .iso8601
        try e.encode(p).write(to: dir.appendingPathComponent("\(p.id).json"), options: .atomic)
    }

    /// Suggestions collected in the background (steady mode): one plan, id "pending".
    /// Items whose file is gone or already moved are dropped on read.
    public func pending() -> Plan {
        var p = (try? load("pending")) ?? Plan(id: "pending", created: Date(), scope: [], brain: "", options: PlanOptions(),
                                                style: .auto, items: [], skipped: [], applied: false)
        p.items = p.items.filter { FileManager.default.fileExists(atPath: $0.source) && !FileManager.default.fileExists(atPath: $0.destination) }
        for i in p.items.indices { p.items[i].id = String(i + 1) }
        return p
    }

    /// Add suggestions; a newer suggestion for the same file replaces the older one.
    public func addPending(_ items: [PlanItem], brain: String) {
        var p = pending()
        let sources = Set(items.map(\.source))
        p.items.removeAll { sources.contains($0.source) }
        p.items += items
        for i in p.items.indices { p.items[i].id = String(i + 1) }
        p.brain = brain; p.created = Date()
        try? save(p)
    }

    public func removePending(sources: Set<String>) {
        var p = pending()
        p.items.removeAll { sources.contains($0.source) }
        for i in p.items.indices { p.items[i].id = String(i + 1) }
        try? save(p)
    }

    public func load(_ id: String) throws -> Plan {
        guard !id.isEmpty, id.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-") }) else { throw NeatlyError.badArgument("plan id \(id)") }
        let url = dir.appendingPathComponent("\(id).json")
        guard let d = try? Data(contentsOf: url) else { throw NeatlyError.notFound("plan \(id)") }
        let dec = JSONDecoder(); dec.dateDecodingStrategy = .iso8601
        return try dec.decode(Plan.self, from: d)
    }
}

/// Turns files into a plan: judge each file, find its home in the existing hierarchy,
/// make folders only for real clusters, and mark what Neatly may do on its own.
public struct Planner: Sendable {
    public let settings: Settings
    public let brain: Brain
    public let trust: Trust
    public let policy: SafetyPolicy
    /// Called as files are looked at: (done, total). For progress in the app; nil elsewhere.
    public var onProgress: (@Sendable (Int, Int) -> Void)?
    public var presetsDir: URL? = Preset.userDir

    public init(settings: Settings, brain: Brain, trust: Trust) {
        self.settings = settings; self.brain = brain; self.trust = trust
        self.policy = SafetyPolicy(allowedRoots: settings.allowedRoots)
    }

    /// Files directly inside `scope` folders (not recursive: subfolders are already "sorted"), or the files themselves.
    public func candidates(_ scope: [String]) -> (files: [URL], skipped: [PlanSkip]) {
        var files: [URL] = [], skipped: [PlanSkip] = []
        let fm = FileManager.default
        for p in scope {
            let url = URL(fileURLWithPath: expand(p))
            var isDir: ObjCBool = false
            guard fm.fileExists(atPath: url.path, isDirectory: &isDir) else { skipped.append(.init(path: url.path, reason: "missing")); continue }
            let isBundle = isDir.boolValue && SafetyPolicy.bundleExtensions.contains(url.pathExtension.lowercased())
            let children = (isDir.boolValue && !isBundle)
                ? ((try? fm.contentsOfDirectory(at: url, includingPropertiesForKeys: nil, options: [])) ?? [])
                : [url]
            for f in children {
                if let reason = policy.refusal(for: f) {
                    // Offloaded iCloud files can still move within iCloud (checked again per item and by Executor).
                    if reason == SafetyPolicy.cloudOnly, SafetyPolicy.inICloud(f.deletingLastPathComponent()) { files.append(f); continue }
                    if reason != "folder" && reason != "hidden file" { skipped.append(.init(path: f.path, reason: reason)) }
                } else { files.append(f) }
            }
        }
        return (files.sorted { $0.path < $1.path }, skipped)
    }

    var roots: [String] { [settings.documentsDir, settings.downloadsDir, settings.desktopDir, settings.picturesDir, settings.moviesDir, settings.musicDir].map(canonical) }

    /// Does this person keep things flat? Only if there's evidence: plenty of loose files in Documents and
    /// next to no folders. An empty or new Documents is not a preference (a fresh Mac should still get folders).
    public static func prefersFlat(_ map: FolderMap, looseFiles: Int) -> Bool {
        let folders = map.profiles.filter { $0.depth == 1 && $0.fileCount > 0 }.count
        return folders < 2 && looseFiles >= 30
    }

    func depth(of folder: String) -> Int {
        for r in roots where folder == r || folder.hasPrefix(r + "/") {
            return folder.dropFirst(r.count).split(separator: "/").count
        }
        return 99
    }

    public func plan(_ scope: [String], options: PlanOptions = PlanOptions(), folderMap: FolderMap? = nil) async -> Plan {
        let (files, initialSkips) = candidates(scope)
        var skipped = initialSkips
        let map = folderMap ?? FolderMap(roots: roots, policy: policy)
        let preset = Preset.named(settings.preset, dir: presetsDir)
        var style = options.style ?? (settings.style == .auto ? preset.style : settings.style)
        if style == .auto {
            let loose = ((try? FileManager.default.contentsOfDirectory(atPath: settings.documentsDir)) ?? []).filter { !$0.hasPrefix(".") }.count
            style = Self.prefersFlat(map, looseFiles: loose) ? .flat : .nested
        }
        let maxDepth = options.maxDepth ?? settings.maxDepth
        let threshold = options.groupThreshold ?? settings.groupThreshold
        let allowRename = options.rename ?? true
        let into = options.into.map(resolve)

        // 1. Judge every file (rules → model → heuristic).
        var judged: [(FileCard, Judgment)] = []
        for (n, f) in files.enumerated() {
            onProgress?(n, files.count)
            let card = FileInspector.card(for: f)
            var j = await brain.judge(card)
            if let t = preset.topic(for: card, category: j.category) { j.topic = t }
            judged.append((card, j))
        }

        // 1b. Patterns build up over time: loose files already sitting next to these join the clustering
        // (cached judgments are free; a few uncached ones are judged). They never move on their own.
        var siblings = Set<String>()
        if style != .flat && into == nil && (options.siblings ?? true) {
            let batch = Set(judged.map(\.0.path))
            let dirs = Set(judged.map { URL(fileURLWithPath: $0.0.path).deletingLastPathComponent().path })
            // Also the other loose places (Downloads, Desktop, top of Documents), cached judgments only:
            // three chemistry PDFs split between Downloads and Desktop still make a pattern.
            let elsewhere = Set((settings.watchRoots + [settings.documentsDir]).map(canonical)).subtracting(dirs)
            for dir in dirs.sorted() + elsewhere.sorted() {
                let budget = dirs.contains(dir) ? Self.siblingBudget : 0
                let loose = ((try? FileManager.default.contentsOfDirectory(at: URL(fileURLWithPath: dir), includingPropertiesForKeys: [.contentModificationDateKey], options: [.skipsHiddenFiles])) ?? [])
                    .filter { !batch.contains(canonical($0.path)) && policy.refusal(for: $0) == nil }
                    .sorted { ((try? $0.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast)
                            > ((try? $1.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast) }
                var fresh = 0
                for f in loose.prefix(400) {
                    var j: Judgment
                    let cached = brain.cache?.get(f)
                    if cached == nil && fresh >= budget { continue }
                    let card = FileInspector.card(for: f, readContent: cached == nil)
                    if let cached { j = cached } else { fresh += 1; j = await brain.judge(card) }
                    if let t = preset.topic(for: card, category: j.category) { j.topic = t }
                    judged.append((card, j)); siblings.insert(card.path)
                }
            }
        }

        // 2. Existing home from the person's own hierarchy (rules always win; `into` overrides all).
        var homes: [String: PlacementMatch] = [:]
        for (card, j) in judged where !siblings.contains(card.path) {
            if let into {
                homes[card.path] = PlacementMatch(folder: into, score: 1, why: ["asked: into \(URL(fileURLWithPath: into).lastPathComponent)"])
            } else if let rf = j.ruleFolder {
                homes[card.path] = PlacementMatch(folder: resolve(rf), score: 1, why: ["rule"])
            } else if style != .flat, let j0 = Optional(j), let learned = trust.journal.flatMap({
                Corrections(journal: $0).learnedHome(category: j0.category, domain: card.sourceDomain) }) {
                homes[card.path] = PlacementMatch(folder: canonical(learned.folder), score: 0.95,
                                                  why: ["you moved \(learned.count) like this to \(URL(fileURLWithPath: learned.folder).lastPathComponent)"])
            } else if style != .flat, let parked = park(card, j, preset: preset) {
                homes[card.path] = parked
            } else if style != .flat, var m = map.best(card, j) {
                // A year/month folder is not a home; its parent is (the time folder is re-chosen below).
                while Preset.isTimeFolder(URL(fileURLWithPath: m.folder).lastPathComponent) {
                    m.folder = URL(fileURLWithPath: m.folder).deletingLastPathComponent().path
                }
                // Deeper than allowed: file into the nearest allowed ancestor (School/GLHS20/slides_pdf → School/GLHS20).
                while depth(of: m.folder) > maxDepth, depth(of: m.folder) > 1 { m.folder = URL(fileURLWithPath: m.folder).deletingLastPathComponent().path }
                if depth(of: m.folder) <= maxDepth { homes[card.path] = m }
            }
        }

        // Loose neighbours that already have a home don't join a group: a receipt with a Receipts folder is not "6 related files".
        let housed = Set(judged.filter { siblings.contains($0.0.path) && map.best($0.0, $0.1) != nil }.map(\.0.path))

        // 3. Clusters among the homeless: only a real group earns a new folder (never when flat).
        var clusters: [String: [Int]] = [:]
        if style != .flat && into == nil {
            // Only judgments Neatly is fairly sure of form groups: a guess shouldn't drag a file into a folder.
            for (i, (card, j)) in judged.enumerated() where homes[card.path] == nil && !housed.contains(card.path) && j.confidence >= 0.5
                && !(card.textSnippet == nil && card.labels.isEmpty && SafetyPolicy.isCloudOnly(URL(fileURLWithPath: card.path))) {
                if let key = clusterKey(card, j) { clusters[key, default: []].append(i) }
            }
            // A group of PDFs doesn't take a stray photo (same test as misfits).
            for (key, members) in clusters {
                let kinds = Dictionary(grouping: members) { judged[$0].0.kind }
                guard members.count >= 4, let top = kinds.max(by: { $0.value.count < $1.value.count }),
                      Double(top.value.count) / Double(members.count) >= 0.6 else { continue }
                clusters[key] = members.filter { judged[$0].0.kind == top.key || Double(kinds[judged[$0].0.kind]!.count) / Double(members.count) >= 0.35 }
            }
            // Different course codes never share a group: a BIO 101 lab the model called "Chemistry" stays out of CHEM 101.
            for (key, members) in clusters { clusters[key] = Self.sameCourseMembers(members.map { judged[$0] }).map { members[$0] } }
        }
        // Courses too small for their own folder gather by subject: Math 183 + a "Mathematics" file + "Math
        // induction proofs" → Math. A course with enough files keeps its own folder.
        if style != .flat && into == nil {
            var moved: [String: [Int]] = [:]
            let keyed = Set(clusters.values.joined())
            for (key, members) in clusters where members.count < threshold || key == "category:School" {
                let go = members.filter { judged[$0].1.category == .school && Self.subject(judged[$0]) != nil }
                for i in go { moved["subject:" + Self.subject(judged[i])!, default: []].append(i) }
                clusters[key] = members.filter { !go.contains($0) }
            }
            for (i, (card, j)) in judged.enumerated() where homes[card.path] == nil && !housed.contains(card.path) && !keyed.contains(i)
                && j.category == .school && j.confidence >= 0.5 {
                if let sub = Self.subject((card, j)) { moved["subject:" + sub, default: []].append(i) }
            }
            // Money files that read like money (receipts, invoices, tax forms) gather in one Finance folder when
            // each is too few for its own; the money check in Brain.adjust keeps data files out.
            let money: Set<Category> = [.invoices, .receipts, .taxes, .finance]
            for (key, members) in clusters where members.count < threshold && !key.hasPrefix("category:") {
                let go = members.filter { i in money.contains(judged[i].1.category) && judged[i].1.confidence >= 0.7
                    && (judged[i].0.name + " " + (judged[i].0.textSnippet ?? "")).range(of: Vocabulary.moneyPattern, options: .regularExpression) != nil }
                if !go.isEmpty { moved["category:Finance", default: []].append(contentsOf: go); clusters[key] = members.filter { !go.contains($0) } }
            }
            for (k, v) in moved { clusters[k, default: []].append(contentsOf: v) }
            clusters = clusters.filter { !$0.value.isEmpty }
        }
        // Two or more new course/subject folders with no School folder yet: they start one together.
        var newParent: [Category: String] = [:]
        if precedentParent(for: .school) == nil {
            let schoolGroups = clusters.filter { k, m in !k.hasPrefix("category:") && m.count >= threshold && judged[m[0]].1.category == .school }
            if schoolGroups.count >= 2 { newParent[.school] = canonical(settings.documentsDir) + "/School" }
        }
        // A cluster made only of files that were already there is not this plan's business.
        for (key, members) in clusters where members.count >= threshold && members.contains(where: { !siblings.contains(judged[$0].0.path) }) {
            let (card0, j0) = judged[members.first { !siblings.contains(judged[$0].0.path) } ?? members[0]]
            // A group needs something real in common, not just a category the model guessed.
            guard Self.groupAgrees(key: key, members.map { judged[$0] }) else { continue }
            // If the person keeps this kind where it is (e.g. invoices in Downloads), group it there.
            let here = URL(fileURLWithPath: card0.path).deletingLastPathComponent().path
            // Precedent first: an existing "School" / "Schoolwork" / "Personal"… folder is the parent.
            let precedent = precedentParent(for: j0.category) ?? newParent[j0.category]
            let root = Self.keepsHere(j0.category, in: here) ? here : precedent ?? base(for: j0.category, card: card0)
            var folder: String
            let mediaRoots = [canonical(settings.musicDir)]
            if key.hasPrefix("category:"), let precedent, !Self.keepsHere(j0.category, in: here) {
                folder = precedent
            } else if key.hasPrefix("category:"), mediaRoots.contains(canonical(root)) {
                // Songs go in Music, not Music/Music (that is the Music app's library).
                folder = root
            } else {
                let name = key.hasPrefix("topic:") ? NameQuality.folderName(j0.topic ?? folderName(key)) : folderName(key)
                // Reuse a folder that means the same ("Math" when this says "Mathematics").
                let standard = ["Documents", "Downloads", "Desktop", "Pictures", "Movies", "Music"].contains(URL(fileURLWithPath: root).lastPathComponent)
                folder = !standard && Tokens.canonicalTopic(URL(fileURLWithPath: root).lastPathComponent) == Tokens.canonicalTopic(name) ? root   // no "Finance/Finance"
                    : Self.equivalentFolder(in: root, to: name) ?? URL(fileURLWithPath: root).appendingPathComponent(name).path
            }
            while depth(of: folder) > maxDepth, depth(of: folder) > 1 { folder = URL(fileURLWithPath: folder).deletingLastPathComponent().path }
            if depth(of: folder) > maxDepth { continue }
            for i in members {
                homes[judged[i].0.path] = PlacementMatch(folder: folder, score: 0.6, why: ["\(members.count) related files"])
            }
        }

        // 3b. Keepers with no home: Documents by default, unless the person keeps this kind in Downloads.
        if into == nil {
            for (card, j) in judged where homes[card.path] == nil && !siblings.contains(card.path) && preset.keepers.contains(j.category) && j.confidence >= 0.7 {
                let dir = URL(fileURLWithPath: card.path).deletingLastPathComponent().path
                let docs = canonical(settings.documentsDir)
                guard dir != docs, !dir.hasPrefix(docs + "/"), !Self.keepsHere(j.category, in: dir) else { continue }
                // Not sure of the exact home, but a folder with this kind's name is a better guess than loose in Documents.
                if style != .flat, let named = kindFolder(j.category, in: docs, map: map) {
                    homes[card.path] = PlacementMatch(folder: named, score: 0.7, why: ["looks like \(URL(fileURLWithPath: named).lastPathComponent)"], fallback: true)
                } else {
                    homes[card.path] = PlacementMatch(folder: docs, score: 0.7, why: ["\(j.category.rawValue.lowercased()) files belong in Documents"], fallback: true)
                }
            }
        }

        // 3c. Still nowhere to go: with "old files too" on, pictures, videos and archives join their kind.
        var leftovers = Set<String>()
        if into == nil, style != .flat {
            for (i, (card, _)) in judged.enumerated() where homes[card.path] == nil && !siblings.contains(card.path) {
                guard let home = Leftovers.home(for: card, settings: settings, policy: policy), let c = Leftovers.category(card.kind) else { continue }
                homes[card.path] = home; leftovers.insert(card.path)
                judged[i].1.category = c; judged[i].1.title = nil; judged[i].1.confidence = 0.95
            }
        }

        // 4. Build items. A file with no home and a good name is left alone.
        var items: [PlanItem] = []
        var reserved = Set<String>()
        for (card, j) in judged {
            let isSibling = siblings.contains(card.path)
            if isSibling && homes[card.path] == nil { continue }
            let src = URL(fileURLWithPath: card.path)
            let currentDir = src.deletingLastPathComponent().path
            let home = homes[card.path]
            var targetDir = home?.folder ?? currentDir
            if let home, into == nil, style != .flat, !home.why.contains("rule"),
               let b = timeBucket(for: targetDir, category: j.category, preset: preset),
               depth(of: targetDir) >= 1, depth(of: targetDir) + 1 <= maxDepth + 1 { // never a year folder at the top of Documents
                let sub = Preset.bucketName(b, date: card.created ?? card.modified ?? Date())
                if URL(fileURLWithPath: currentDir).lastPathComponent != sub || URL(fileURLWithPath: currentDir).deletingLastPathComponent().path != targetDir {
                    targetDir = URL(fileURLWithPath: targetDir).appendingPathComponent(sub).path
                }
            }
            let newName = (allowRename && !isSibling ? j.title : nil).map { $0 + (card.ext.isEmpty ? "" : ".\(card.ext)") } ?? card.name
            let renames = newName != card.name
            let moves = targetDir != currentDir
            guard renames || moves else { continue }
            var dest = URL(fileURLWithPath: targetDir).appendingPathComponent(newName)
            // The same file is already there: it is a duplicate, not a "Name 2".
            if moves, preset.parkDuplicates, FileManager.default.fileExists(atPath: dest.path),
               let a = Insights.sha256(src), a == Insights.sha256(dest) {
                dest = URL(fileURLWithPath: template("{downloads}/Duplicates", card: card)).appendingPathComponent(card.name)
            }
            // Two different papers, one name ("Lyft Receipt Dec 2026"): the paper's own date tells them apart better than a "2".
            let taken = { (u: URL) in u.path != card.path && (reserved.contains(u.path) || FileManager.default.fileExists(atPath: u.path)) }
            if renames, taken(dest), let t = j.title, let better = PaperDate.tellApart(t, card: card, category: j.category) {
                let dated = dest.deletingLastPathComponent().appendingPathComponent(better + (card.ext.isEmpty ? "" : ".\(card.ext)"))
                if !taken(dated) { dest = dated }
            }
            let clashes = FileManager.default.fileExists(atPath: dest.path) && dest.path != card.path
            dest = SafetyPolicy.freeURL(dest, reserved: reserved)
            reserved.insert(dest.path)
            let newFolder = !FileManager.default.fileExists(atPath: targetDir)
            var why = home?.why ?? []
            if renames { why.insert("name said nothing", at: 0) }
            // Strong evidence from the person's own folders raises confidence; weak evidence caps it.
            let confidence = home.map { h in h.score >= 0.8 ? max(j.confidence, min(0.9, h.score * 0.75)) : min(j.confidence, max(0.5, h.score + 0.3)) } ?? j.confidence
            if clashes { why.append("another “\(dest.lastPathComponent)” is already there") }
            // An offloaded iCloud file may only move within iCloud.
            if SafetyPolicy.isCloudOnly(URL(fileURLWithPath: card.path)), !SafetyPolicy.inICloud(dest.deletingLastPathComponent()) {
                skipped.append(.init(path: card.path, reason: SafetyPolicy.cloudOnly)); continue
            }
            // "Somewhere in Documents" is a guess, not a home: the person decides.
            let auto = !isSibling && !clashes && !(home?.fallback ?? false) && trust.allows(category: j.category, renames: renames, moves: moves, newFolder: newFolder && !leftovers.contains(card.path),
                                    confidence: confidence, level: settings.trust, ruled: j.source.hasPrefix("rule:"))
            items.append(PlanItem(
                id: String(items.count + 1), source: card.path, destination: dest.path,
                renames: renames, moves: moves, newFolder: newFolder, category: j.category, topic: j.topic,
                confidence: (confidence * 100).rounded() / 100, decidedBy: j.source, why: why, auto: auto))
        }
        return Plan(id: "p" + String(UUID().uuidString.prefix(6)).lowercased(), created: Date(), scope: scope,
                    brain: brain.modelName, options: options, style: style, items: items, skipped: skipped, applied: false)
    }

    /// Does this folder already hold several files of this kind (by name)? Then that is where they live.
    static func keepsHere(_ c: Category, in dir: String) -> Bool {
        let word = String(c.rawValue.lowercased().dropLast())   // "invoice", "receipt", "tax"…
        let names = (try? FileManager.default.contentsOfDirectory(atPath: dir)) ?? []
        return names.filter { $0.lowercased().contains(word) }.count >= 3
    }

    /// Preset homes for low-meaning, high-volume files: duplicates, unzipped archives, screenshots, installers.
    func park(_ card: FileCard, _ j: Judgment, preset: Preset) -> PlacementMatch? {
        let url = URL(fileURLWithPath: card.path)
        if preset.parkDuplicates, let original = duplicateOf(url, size: card.size) {
            // Copies in the watched folders get parked in Downloads; copies inside the person's organized
            // folders stay next to the original, in "Older versions".
            let dir = canonical(url.deletingLastPathComponent().path)
            let watched = settings.watchRoots.map(canonical).contains { dir == $0 }
            return PlacementMatch(folder: watched ? template("{downloads}/Duplicates", card: card) : dir + "/" + Self.olderFolder,
                                  score: 1, why: ["same as \(original)"])
        }
        if preset.parkExtractedArchives, card.kind == .archive {
            var isDir: ObjCBool = false
            let unzipped = url.deletingPathExtension().path
            if FileManager.default.fileExists(atPath: unzipped, isDirectory: &isDir), isDir.boolValue {
                return PlacementMatch(folder: template("{downloads}/Archives", card: card), score: 1, why: ["already unzipped"])
            }
        }
        if let t = preset.alwaysHome[j.category] {
            return PlacementMatch(folder: template(t, card: card), score: 1, why: ["\(j.category.rawValue.lowercased()) live together"])
        }
        return nil
    }

    /// An older file next to this one with the same bytes, if any (its name).
    func duplicateOf(_ url: URL, size: Int64) -> String? {
        guard size > 0 else { return nil }
        let fm = FileManager.default
        let dir = url.deletingLastPathComponent()
        let mine = (try? fm.attributesOfItem(atPath: url.path))?[.creationDate] as? Date ?? .distantFuture
        let siblings = (try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: [.fileSizeKey, .creationDateKey], options: [.skipsHiddenFiles])) ?? []
        var myHash: String?
        // A copy has the same kind of file: identical bytes under another type is a coincidence (tiny files).
        for s in siblings where s.lastPathComponent != url.lastPathComponent && s.pathExtension.lowercased() == url.pathExtension.lowercased() {
            guard let v = try? s.resourceValues(forKeys: [.fileSizeKey, .creationDateKey]), Int64(v.fileSize ?? -1) == size else { continue }
            let theirs = v.creationDate ?? .distantPast
            // The older copy (or, on a tie, the shorter name) is the original.
            guard theirs < mine || (theirs == mine && s.lastPathComponent.count < url.lastPathComponent.count) else { continue }
            if myHash == nil { myHash = Insights.sha256(url) }
            if let h = myHash, Insights.sha256(s) == h { return s.lastPathComponent }
        }
        return nil
    }

    func template(_ t: String, card: FileCard) -> String {
        let origin = settings.watchRoots.map(canonical).first { card.path.hasPrefix($0 + "/") }
            ?? URL(fileURLWithPath: card.path).deletingLastPathComponent().path
        let path = t.replacingOccurrences(of: "{origin}", with: origin)
            .replacingOccurrences(of: "{downloads}", with: canonical(settings.downloadsDir))
            .replacingOccurrences(of: "{documents}", with: canonical(settings.documentsDir))
            .replacingOccurrences(of: "{pictures}", with: canonical(settings.picturesDir))
            .replacingOccurrences(of: "{movies}", with: canonical(settings.moviesDir))
        return path.hasPrefix("/") ? path : resolve(path)
    }

    /// Follow the person's own time folders if they have them; otherwise the preset decides.
    func timeBucket(for folder: String, category: Category, preset: Preset) -> TimeBucket? {
        if let existing = Preset.existingBucket(in: folder) { return existing }
        guard let b = preset.timeBuckets[category] else { return nil }
        if preset.bucketAlways.contains(category) { return b }
        let count = (try? FileManager.default.contentsOfDirectory(atPath: folder))?.count ?? 0
        return count >= preset.bucketOver ? b : nil
    }

    static let siblingBudget = 24

    /// "6 finance files" is not a group if they share nothing but the label: an engine manual, an
    /// insurance letter and a CSV. Topic/service/personal groups and media are fine; a bare category
    /// needs a shared name word across half the files, or content read for most of them.
    /// The school subject a file names (by its name, topic or a course code at the top of its text).
    static func subject(_ f: (FileCard, Judgment)) -> String? {
        let (card, j) = f
        return Subjects.of(card.stem + " " + (j.topic ?? "")) ?? FolderMap.codes(String((card.textSnippet ?? "").prefix(200))).lazy.compactMap { Subjects.of($0) }.first
    }

    /// Course codes a file names: in its name, its topic, or at the top of its text.
    static func courseCodes(_ f: (FileCard, Judgment)) -> Set<String> {
        FolderMap.codes(f.0.stem).union(f.1.topic.map(FolderMap.codes) ?? []).union(FolderMap.codes(String((f.0.textSnippet ?? "").prefix(200))))
    }

    /// Indexes of the members that may stay together: files naming a course other than the group's
    /// main one (the code most members name) leave; files naming no course stay.
    static func sameCourseMembers(_ members: [(FileCard, Judgment)]) -> [Int] {
        let codes = members.map(courseCodes)
        var count: [String: Int] = [:]
        for c in codes { for x in c { count[x, default: 0] += 1 } }
        guard let main = count.max(by: { ($0.value, $1.key) < ($1.value, $0.key) })?.key, count[main]! >= 2 else { return Array(members.indices) }
        return members.indices.filter { codes[$0].isEmpty || FolderMap.sameCourse(codes[$0], [main]) }
    }

    static func groupAgrees(key: String, _ members: [(FileCard, Judgment)]) -> Bool {
        guard key.hasPrefix("category:"), key != "category:Personal" else { return true }
        // Money files: every member already showed money in its own text (see the Finance gathering).
        if key == "category:Finance", members.allSatisfy({ (c, j) in [.invoices, .receipts, .taxes, .finance].contains(j.category)
            && (c.name + " " + (c.textSnippet ?? "")).range(of: Vocabulary.strongMoneyPattern, options: .regularExpression) != nil }) { return true }
        if let c = members.first?.1.category, [.photos, .videos, .screenshots, .installers, .archives, .music].contains(c) { return true }
        var counts: [String: Int] = [:]
        for (card, _) in members { for w in Set(Tokens.of(card.stem)) { counts[w, default: 0] += 1 } }
        if (counts.values.max() ?? 0) * 2 >= members.count { return true }
        // Narrow kinds (every invoice is an invoice) may group on what the files say. Broad ones
        // ("finance", "work") need a shared name word: confident-but-unrelated files are a grab bag.
        guard let c = members.first?.1.category, [.invoices, .receipts, .taxes, .travel].contains(c) else { return false }
        let read = members.filter { $0.0.textSnippet != nil && $0.1.confidence >= 0.7 }.count
        return Double(read) / Double(members.count) >= 0.75
    }

    static func equivalentFolder(in root: String, to name: String) -> String? {
        let want = Tokens.canonicalTopic(name)
        let subs = (try? FileManager.default.contentsOfDirectory(atPath: root)) ?? []
        return subs.first { s in
            var d: ObjCBool = false
            return Tokens.canonicalTopic(s) == want && FileManager.default.fileExists(atPath: root + "/" + s, isDirectory: &d) && d.boolValue
        }.map { root + "/" + $0 }
    }

    /// Words people use for a parent folder of each kind. An existing one is precedent.
    static var parentNames: [Category: [String]] { Vocabulary.parentFolders }

    /// An existing top-level folder (in Documents, then Downloads) that already plays this parent role.
    func precedentParent(for c: Category) -> String? {
        guard let names = Self.parentNames[c] else { return nil }
        for root in [settings.documentsDir, settings.downloadsDir].map(canonical) {
            let subs = (try? FileManager.default.contentsOfDirectory(atPath: root)) ?? []
            if let hit = subs.first(where: { names.contains($0.lowercased()) }) {
                var isDir: ObjCBool = false
                let p = root + "/" + hit
                if FileManager.default.fileExists(atPath: p, isDirectory: &isDir), isDir.boolValue { return p }
            }
        }
        return nil
    }

    /// The person's top-level folder named after a kind: "Travel" or "Trips" for travel, "Invoices" (else "Finance") for an invoice.
    /// Only folders the map knows, so left-alone folders and projects never count.
    func kindFolder(_ c: Category, in docs: String, map: FolderMap) -> String? {
        let known = map.profiles.filter { $0.depth == 1 && $0.path.hasPrefix(docs + "/") }.map(\.path).sorted()
        func hit(_ c: Category) -> String? {
            let want = Tokens.canonicalTopic(c.rawValue)
            if let p = known.first(where: { Tokens.canonicalTopic(($0 as NSString).lastPathComponent) == want }) { return p }
            // "Clients" or "Projects" is not where any work file goes; "Resumes" is not where any record goes.
            guard ![.work, .personal].contains(c) else { return nil }
            let names = Vocabulary.parentFolders[c] ?? []
            return known.first { names.contains(($0 as NSString).lastPathComponent.lowercased()) }
        }
        return hit(c) ?? ([.invoices, .receipts, .taxes].contains(c) ? hit(.finance) : nil)
    }

    func clusterKey(_ card: FileCard, _ j: Judgment) -> String? {
        if j.category == .personal { return "category:Personal" }   // personal records belong together, whatever the topic
        if let t = j.topic, !t.isEmpty { return "topic:" + Tokens.canonicalTopic(t) }
        if j.category == .school, let code = FolderMap.codes(card.stem).sorted().first { return "code:" + code }   // "CSE 29 lab" → CSE 29
        if j.category == .other { return nil }
        // A site groups files only if it is about them (Figma invoices), not if it just carried them (Discord, Canvas CDN).
        if let d = card.sourceDomain, !Tokens.isCarrier(d), !Tokens.isCarrier(Tokens.service(d)) { return "service:\(j.category.rawValue):" + Tokens.service(d) }
        return "category:" + j.category.rawValue
    }

    func folderName(_ key: String) -> String {
        let parts = key.split(separator: ":").map(String.init)
        switch parts.first {
        case "topic": return parts[1].split(separator: " ").map { $0.prefix(1).uppercased() + $0.dropFirst() }.joined(separator: " ")
        case "service": return parts[1] + "/" + parts[2].prefix(1).uppercased() + parts[2].dropFirst()
        default: return parts.last ?? "Other"
        }
    }

    /// The Mac's own hierarchy decides the base by type.
    func base(for c: Category, card: FileCard) -> String { canonical(rawBase(for: c, card: card)) }

    func rawBase(for c: Category, card: FileCard) -> String {
        switch c {
        case .photos: return settings.picturesDir
        case .videos: return settings.moviesDir
        case .music: return settings.musicDir
        case .installers, .archives: return settings.downloadsDir
        case .screenshots: return URL(fileURLWithPath: card.path).deletingLastPathComponent().path
        default: return settings.documentsDir
        }
    }

    public func resolve(_ folder: String) -> String {
        if folder.hasPrefix("/") || folder.hasPrefix("~") { return expand(folder) }
        return canonical(URL(fileURLWithPath: settings.documentsDir).appendingPathComponent(folder).path)
    }
}

/// Earned trust per kind of action. No timers: undos make Neatly careful, keeps make it bolder.
public struct Trust: Sendable {
    public let journal: Journal?
    public init(journal: Journal?) { self.journal = journal }

    public static func key(_ c: Category, _ action: String) -> String { "\(action):\(c.rawValue)" }

    public func threshold(category: Category, action: String, level: TrustLevel) -> Double {
        let t = (try? journal?.trust(Self.key(category, action))) ?? nil
        // The last 20 times count, not every undo ever: see Journal.recentUndos.
        let undos = Double(min(t?.undos ?? 0, journal?.recentUndos(category.rawValue, action) ?? 0)), keeps = Double(min(t?.keeps ?? 0, 10))
        return max(0.4, min(0.98, level.baseThreshold + 0.08 * undos - 0.02 * keeps))
    }

    public func allows(category: Category, renames: Bool, moves: Bool, newFolder: Bool,
                       confidence: Double, level: TrustLevel, ruled: Bool) -> Bool {
        if level == .ask { return false }   // "Ask me first" means every time, rules included
        if ruled { return true }
        var needed = 0.0
        if renames { needed = max(needed, threshold(category: category, action: "rename", level: level)) }
        if moves { needed = max(needed, threshold(category: category, action: "move", level: level)) }
        if newFolder {
            // A new kind of folder is proposed first, unless this kind was approved before or the person chose Bold.
            let approved = ((try? journal?.trust(Self.key(category, "folder")))?.keeps ?? 0) > 0
            if !approved && level != .bold { return false }
        }
        return confidence >= needed
    }
}
