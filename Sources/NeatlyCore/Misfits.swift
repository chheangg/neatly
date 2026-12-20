import Foundation

/// Files that don't belong where they are: a photo in a folder of purchase orders, a screenshot among
/// invoices. Cheap first pass by kind (no model), then the model only judges the outliers to pick a
/// better home. Misfit moves are never automatic: the person organized that folder, so they confirm.
extension Planner {
    /// Folders to check: each path and its subfolders (to `depth`), skipping projects and parked folders.
    func foldersToAudit(_ scope: [String], depth: Int) -> [URL] {
        var out: [URL] = []
        func walk(_ dir: URL, _ d: Int) {
            guard d <= depth, policy.enclosingProject(of: dir) == nil else { return }
            out.append(dir)
            let subs = (try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: [.isDirectoryKey, .isPackageKey], options: [.skipsHiddenFiles])) ?? []
            for s in subs {
                let v = try? s.resourceValues(forKeys: [.isDirectoryKey, .isPackageKey])
                guard v?.isDirectory == true, v?.isPackage != true, !FolderMap.skipFolderNames.contains(s.lastPathComponent) else { continue }
                walk(s, d + 1)
            }
        }
        for p in scope { walk(URL(fileURLWithPath: expand(p)), 0) }
        return out
    }

    /// Outliers by kind: the folder is mostly one kind (≥60%, ≥4 files) and this file is a rare kind (<35%),
    /// or it is a screenshot in a folder that is not about screenshots.
    func outliers(in dir: URL) -> [URL] {
        let files = ((try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles])) ?? [])
            .filter { let r = policy.refusal(for: $0); return r == nil || r == SafetyPolicy.cloudOnly }
        func isShot(_ f: URL) -> Bool {
            f.lastPathComponent.range(of: #"^(screenshot|screen shot|screen recording|cleanshot)"#, options: [.regularExpression, .caseInsensitive]) != nil
        }
        let regular = files.filter { !isShot($0) }   // screenshots don't count toward what the folder is
                guard regular.count >= 4 else { return [] }
        let kinds = Dictionary(grouping: regular) { FileInspector.kind(forExtension: $0.pathExtension.lowercased()) }
        guard let top = kinds.max(by: { $0.value.count < $1.value.count }),
              Double(top.value.count) / Double(regular.count) >= 0.6, top.key != .code else { return [] } // code folders are someone's project
        let folderWords = Set(Tokens.of(dir.lastPathComponent))
        let screenshotFolder = dir.lastPathComponent.lowercased().contains("screen")
        return files.filter { f in
            let k = FileInspector.kind(forExtension: f.pathExtension.lowercased())
            let stem = f.deletingPathExtension().lastPathComponent
            // Named after the folder ("PO-7 photo" in PO): belongs.
            if !folderWords.isDisjoint(with: Tokens.of(stem)) || stem.lowercased().contains(dir.lastPathComponent.lowercased()) { return false }
            if isShot(f) { return !screenshotFolder }
            return k != top.key && Double(kinds[k]?.count ?? 0) / Double(regular.count) < 0.35
        }
    }

    /// One round of reorganizing Documents: tuck subject folders under a parent, take out misfits, and
    /// file the loose files at the top. Everything is proposed (never auto). After the person applies a
    /// round, the next round sees the new structure; rounds end when one finds nothing new (or at 3).
    public func reorganize(_ docs: String, round: Int = 1, download: Bool = true) async -> Plan {
        let root = canonical(docs)
        if download { readyToRead(root) }
        let loose = ((try? FileManager.default.contentsOfDirectory(at: URL(fileURLWithPath: root), includingPropertiesForKeys: [.isRegularFileKey], options: [.skipsHiddenFiles])) ?? [])
            .filter { (try? $0.resourceValues(forKeys: [.isRegularFileKey]))?.isRegularFile == true }
            .map(\.path)
        var p = await plan(loose).merged(with: await misfitPlan([root]))
        // Then the structure itself, each step skipping files something earlier already moves:
        // merge same-meaning siblings, fold Neatly's leftover tiny folders, park older versions, split crowds.
        func add(_ more: [PlanItem]) {
            for var s in more {
                let busy = p.items.contains { $0.source == s.source || s.source.hasPrefix($0.source + "/") || $0.source.hasPrefix(s.source + "/") && s.folder == true }
                if busy { continue }
                s.id = String(p.items.count + 1); p.items.append(s)
            }
        }
        add(mergeItems(root))
        add(foldItems(root))
        add(await splitItems(root))   // groups first; older versions get sorted inside the new folder next round
        add(versionItems(root))
        // A split that lost members to an earlier step is no longer a group: drop it rather than make a 2-file folder.
        let splitSizes = Dictionary(grouping: p.items.filter { $0.decidedBy == "split" }) { URL(fileURLWithPath: $0.destination).deletingLastPathComponent().path }
        let tooSmall = Set(splitSizes.filter { $0.value.count < Self.splitGroup && $0.value.contains(where: \.newFolder) }.keys)
        p.items.removeAll { $0.decidedBy == "split" && tooSmall.contains(URL(fileURLWithPath: $0.destination).deletingLastPathComponent().path) }
        // Loose files that would only move to Documents itself, or get renamed in place, are fine where they are.
        // (Only files already loose there: a file folded out of a tiny folder may well go back to Documents.)
        p.items = p.items.filter { canonical(URL(fileURLWithPath: $0.destination).deletingLastPathComponent().path) != root || $0.folder == true
            || canonical(URL(fileURLWithPath: $0.source).deletingLastPathComponent().path) != root }
        for i in p.items.indices { p.items[i].auto = false }
        if let j = trust.journal { p = p.withoutDismissed(j) }
        p.round = round
        return p
    }

    /// Splitting crowded folders: a folder with `splitMin`+ loose files gets a subfolder for each group
    /// of 3+ files that share a course code, the model's topic, or a word in their names. Cached
    /// judgments only (no model calls). At most 3 new subfolders per folder per round.
    static let splitMin = 10, splitGroup = 3, splitMax = 3
    static var tokenFolderNames: [String: String] { Vocabulary.groupNames }

    static let splitFreshBudget = 40
    static var idPattern: String { Vocabulary.idPattern }

    func splitItems(_ root: String) async -> [PlanItem] {
        let fm = FileManager.default
        var out: [PlanItem] = []
        var fresh = Self.splitFreshBudget
        for dir in foldersToAudit([root], depth: 3) where canonical(dir.path) != canonical(root) {
            let name = dir.lastPathComponent
            guard !Preset.isTimeFolder(name), !FolderMap.skipFolderNames.contains(name), !name.lowercased().contains("screenshot") else { continue }
            let files = ((try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: [.isRegularFileKey], options: [.skipsHiddenFiles])) ?? [])
                .filter { f in (try? f.resourceValues(forKeys: [.isRegularFileKey]))?.isRegularFile == true && { let r = policy.refusal(for: f); return r == nil || r == SafetyPolicy.cloudOnly }() }
            guard files.count >= Self.splitMin else { continue }
            let kinds = files.map { FileInspector.kind(forExtension: $0.pathExtension.lowercased()) }
            if Double(kinds.filter { $0 == .code }.count) / Double(files.count) >= 0.4 { continue }   // someone's project
            let folderPath = dir.path.components(separatedBy: "/").suffix(3).joined(separator: " ")
            let folderWords = Set(Tokens.of(folderPath))
            let folderCodes = FolderMap.codes(folderPath)
            let categoryWords = Set(Category.allCases.map { Tokens.canonicalTopic($0.rawValue) })
            let owner = Owner.names
            var keys: [URL: [(key: String, label: String)]] = [:]
            for f in files {
                let stem = f.deletingPathExtension().lastPathComponent
                var k: [(String, String)] = []
                for c in FolderMap.codes(stem) where !FolderMap.sameCourse([c], folderCodes) { k.append(("code:" + c, c)) }
                if stem.range(of: Self.idPattern, options: .regularExpression) != nil { k.append(("word:IDs & Visas", "IDs & Visas")) }
                var judged = brain.cache?.get(f)
                if judged == nil && fresh > 0 { fresh -= 1; judged = await brain.judge(FileInspector.card(for: f)) }
                if let j = judged, let t = j.topic, !t.isEmpty {
                    let ct = Tokens.canonicalTopic(t)
                    // "Finance", "School"… are categories, not topics; and the folder's own subject is no subfolder.
                    if !categoryWords.contains(ct), !ct.split(separator: " ").allSatisfy({ folderWords.contains(String($0)) }),
                       !FolderMap.sameCourse(FolderMap.codes(t), folderCodes) || FolderMap.codes(t).isEmpty {
                        k.append(("topic:" + ct, NameQuality.folderName(t)))
                    }
                }
                for w in Set(Tokens.of(stem)) where !folderWords.contains(w) && !owner.contains(w) {
                    if let label = Self.tokenFolderNames[w] { k.append(("word:" + label, label)) }
                }
                var seenKeys = Set<String>()
                keys[f] = k.filter { seenKeys.insert($0.0).inserted }
            }
            // Biggest groups first; each file joins one group.
            var counts: [String: (label: String, files: [URL])] = [:]
            for (f, ks) in keys { for (k, label) in ks { counts[k, default: (label, [])].files.append(f) } }
            var taken = Set<URL>(), made = 0
            for (key, g) in counts.sorted(by: { $0.value.files.count > $1.value.files.count }) {
                let members = g.files.filter { !taken.contains($0) }
                guard members.count >= Self.splitGroup, Double(members.count) <= Double(files.count) * 0.8, made < Self.splitMax else { continue }
                // A model topic splits a folder only if the files' own names say it (or it's a course code):
                // "Education" / "Sam Lee" topics on resumes are the model talking, not a group.
                if key.hasPrefix("topic:") && FolderMap.codes(g.label).isEmpty {
                    let tw = Set(Tokens.of(g.label).map { Tokens.canonicalTopic($0) })
                    if !tw.isDisjoint(with: owner) { continue }
                    let said = members.filter { f in !tw.isDisjoint(with: Set(Tokens.of(f.deletingPathExtension().lastPathComponent).map { Tokens.canonicalTopic($0) })) }.count
                    if said * 2 < members.count { continue }
                }
                if Tokens.canonicalTopic(g.label) == Tokens.canonicalTopic(name) { continue }
                let target = Self.equivalentFolder(in: canonical(dir.path), to: g.label) ?? canonical(dir.path) + "/" + g.label
                made += 1
                for f in members.sorted(by: { $0.path < $1.path }) {
                    taken.insert(f)
                    if SafetyPolicy.isCloudOnly(f) && !SafetyPolicy.inICloud(URL(fileURLWithPath: target)) { continue }
                    out.append(PlanItem(id: "", source: canonical(f.path), destination: SafetyPolicy.freeURL(URL(fileURLWithPath: target).appendingPathComponent(f.lastPathComponent)).path,
                                        renames: false, moves: true, newFolder: !fm.fileExists(atPath: target), category: brain.cache?.get(f)?.category ?? .other,
                                        topic: g.label, confidence: 0.7, decidedBy: "split",
                                        why: ["\(members.count) \(g.label) files in \(name)"], auto: false))
                }
            }
        }
        return out
    }

    /// Download the small offloaded documents in Documents (top two levels) so their content can be read.
    static let betterHomeFreshBudget = 60
    static let fetchLimit = 80, fetchMaxBytes: Int64 = 10_000_000
    func readyToRead(_ root: String) {
        let fm = FileManager.default
        let dirs = [URL(fileURLWithPath: root)] + foldersToAudit([root], depth: 2)
        var want: [URL] = []
        for d in dirs {
            for f in (try? fm.contentsOfDirectory(at: d, includingPropertiesForKeys: [.fileSizeKey], options: [.skipsHiddenFiles])) ?? []
            where SafetyPolicy.isCloudOnly(f) && [.document, .spreadsheet, .presentation].contains(FileInspector.kind(forExtension: f.pathExtension.lowercased())) {
                let size = Int64((try? f.resourceValues(forKeys: [.fileSizeKey]))?.fileSize ?? 0)
                if size > 0 && size <= Self.fetchMaxBytes { want.append(f) }
            }
        }
        if !want.isEmpty { FileInspector.fetch(Array(Set(want)).prefix(Self.fetchLimit).map { $0 }) }
    }

    /// Neatly moved this file twice already: it stays (rounds must settle, not bounce).
    func settled(_ f: URL) -> Bool { (trust.journal?.timesMoved(name: f.lastPathComponent) ?? 0) >= 2 }

    public func misfitPlan(_ scope: [String], depth maxLevels: Int = 3) async -> Plan {
        let preset = Preset.named(settings.preset, dir: presetsDir)
        let map = FolderMap(roots: roots, policy: policy)
        var items: [PlanItem] = []
        var reserved = Set<String>()
        let dirs = foldersToAudit(scope, depth: maxLevels)
        for (n, dir) in dirs.enumerated() {
            onProgress?(n, dirs.count)
            let here = canonical(dir.path)
            // A file Neatly itself put here is not a misfit: taking it out would undo Neatly's own decision
            // and the next round would put it back (rounds must settle).
            for f in outliers(in: dir) where !settled(f) {
                let card = FileInspector.card(for: f)
                let j = await brain.judge(card)
                var target: PlacementMatch?
                if j.category == .screenshots {
                    let desk = canonical(settings.desktopDir) + "/Screenshots"
                    target = PlacementMatch(folder: desk, score: 0.8, why: ["screenshots live together"])
                } else if let m = map.rank(card, j, limit: 6).first(where: { $0.folder != here && !$0.folder.hasPrefix(here + "/") && $0.score >= FolderMap.minScore }) {
                    target = m
                } else if SafetyPolicy.isCloudOnly(f), !SafetyPolicy.inICloud(URL(fileURLWithPath: base(for: j.category, card: card))) {
                    // Cloud-only and its natural home (e.g. Pictures) is not in iCloud: keep it in Documents.
                    target = PlacementMatch(folder: canonical(settings.documentsDir) + "/" + j.category.rawValue, score: 0.5, why: ["stays in iCloud"])
                } else {
                    target = PlacementMatch(folder: base(for: j.category, card: card), score: 0.6, why: [])
                }
                guard var t = target, t.folder != here else { continue }
                // Cloud-only files can only move within iCloud Drive (no download).
                if SafetyPolicy.isCloudOnly(f) && !SafetyPolicy.inICloud(URL(fileURLWithPath: t.folder)) { continue }
                if let b = timeBucket(for: t.folder, category: j.category, preset: preset), depth(of: t.folder) >= 1 {
                    t.folder += "/" + Preset.bucketName(b, date: card.created ?? card.modified ?? Date())
                }
                var dest = SafetyPolicy.freeURL(URL(fileURLWithPath: t.folder).appendingPathComponent(card.name))
                while reserved.contains(dest.path) { dest = SafetyPolicy.freeURL(dest.deletingLastPathComponent().appendingPathComponent("2 " + dest.lastPathComponent)) }
                reserved.insert(dest.path)
                items.append(PlanItem(
                    id: String(items.count + 1), source: card.path, destination: dest.path, renames: false, moves: true,
                    newFolder: !FileManager.default.fileExists(atPath: t.folder), category: j.category, topic: j.topic,
                    confidence: (j.confidence * 100).rounded() / 100, decidedBy: j.source,
                    why: ["doesn't fit \(dir.lastPathComponent)"] + t.why, auto: false))
            }
        }
        // Better home: a file that fits another folder far better than its own ("Purchase Order NO. 6" in
        // Finance when there's a PO folder full of purchase orders).
        var fresh = Self.betterHomeFreshBudget
        for dir in dirs {
            let here = canonical(dir.path)
            let files = ((try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles])) ?? [])
                .filter { f in let r = policy.refusal(for: f); return (r == nil || r == SafetyPolicy.cloudOnly) && !items.contains(where: { $0.source == canonical(f.path) }) }
            for f in files where !settled(f) {
                let card = FileInspector.card(for: f)
                let j: Judgment
                if let hit = brain.cache?.get(card) { j = Brain.adjust(hit, card) }
                else if fresh > 0 { fresh -= 1; j = await brain.judge(card) }
                else { continue }
                let ranked = map.without(f).rank(card, j, limit: 8).map { m in var m = m; m.folder = canonical(m.folder); return m }
                let mine = ranked.first { $0.folder == here }?.score ?? 0
                guard let better = ranked.first(where: { $0.folder != here && !$0.folder.hasPrefix(here + "/") && !here.hasPrefix($0.folder + "/") }),
                      better.score >= 0.8, better.score >= mine + 0.3,
                      // Every folder has its own "pfp.png" / "notes.md": a pattern, not a better home.
                      !FileManager.default.fileExists(atPath: better.folder + "/" + card.name) else { continue }
                if SafetyPolicy.isCloudOnly(f) && !SafetyPolicy.inICloud(URL(fileURLWithPath: better.folder)) { continue }
                var dest = SafetyPolicy.freeURL(URL(fileURLWithPath: better.folder).appendingPathComponent(card.name))
                while reserved.contains(dest.path) { dest = SafetyPolicy.freeURL(dest.deletingLastPathComponent().appendingPathComponent("2 " + dest.lastPathComponent)) }
                reserved.insert(dest.path)
                items.append(PlanItem(id: String(items.count + 1), source: card.path, destination: dest.path, renames: false, moves: true,
                                      newFolder: false, category: j.category, topic: j.topic, confidence: min(0.9, better.score * 0.75),
                                      decidedBy: j.source, why: ["fits \(URL(fileURLWithPath: better.folder).lastPathComponent) better"] + better.why, auto: false))
            }
        }
        // Wrong subject: an Anthro syllabus in Computer Science. Goes to a sibling folder for its subject
        // if there is one, otherwise up to the parent (School), where a later round can group it.
        for dir in dirs {
            let here = canonical(dir.path)
            guard let mine = Subjects.of(dir.lastPathComponent) else { continue }
            let parent = (here as NSString).deletingLastPathComponent
            let siblings = (try? FileManager.default.contentsOfDirectory(atPath: parent)) ?? []
            for f in (try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles])) ?? [] {
                guard !items.contains(where: { $0.source == canonical(f.path) }),
                      let theirs = Subjects.of(f.deletingPathExtension().lastPathComponent), theirs != mine else { continue }
                let r = policy.refusal(for: f); guard r == nil || r == SafetyPolicy.cloudOnly else { continue }
                let home = siblings.first { Subjects.of($0) == theirs }.map { parent + "/" + $0 } ?? parent
                var dest = SafetyPolicy.freeURL(URL(fileURLWithPath: home).appendingPathComponent(f.lastPathComponent))
                while reserved.contains(dest.path) { dest = SafetyPolicy.freeURL(dest.deletingLastPathComponent().appendingPathComponent("2 " + dest.lastPathComponent)) }
                reserved.insert(dest.path)
                items.append(PlanItem(id: String(items.count + 1), source: canonical(f.path), destination: dest.path, renames: false, moves: true,
                                      newFolder: false, category: .school, topic: theirs, confidence: 0.75, decidedBy: "subject",
                                      why: ["about \(theirs), not \(mine)"], auto: false))
            }
        }
        for var r in await regroupItems() where !items.contains(where: { $0.source.hasPrefix(r.source + "/") }) {
            r.id = String(items.count + 1); items.append(r)
        }
        return Plan(id: "p" + String(UUID().uuidString.prefix(6)).lowercased(), created: Date(), scope: scope,
                    brain: brain.modelName, options: PlanOptions(), style: .nested, items: items, skipped: [], applied: false)
    }

    /// Folders that grew up at the top of Documents and belong under one parent: Chemistry, Physics → School.
    /// An existing parent (School, Schoolwork, Classes…) is precedent; without one, it takes two or more.
    func regroupItems() async -> [PlanItem] {
        let docs = canonical(settings.documentsDir)
        let fm = FileManager.default
        let tops = ((try? fm.contentsOfDirectory(at: URL(fileURLWithPath: docs), includingPropertiesForKeys: [.isDirectoryKey], options: [.skipsHiddenFiles])) ?? [])
            .filter { (try? $0.resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory == true && policy.folderRefusal($0) == nil }
        let parentWords = Set(Self.parentNames.values.flatMap { $0 })
        var byCategory: [Category: [URL]] = [:]
        for dir in tops where !parentWords.contains(dir.lastPathComponent.lowercased()) && !FolderMap.skipFolderNames.contains(dir.lastPathComponent) {
            let files = ((try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles])) ?? [])
                .filter { let r = policy.refusal(for: $0); return r == nil || r == SafetyPolicy.cloudOnly }
            guard files.count >= 2 else { continue }
            var votes: [Category: Int] = [:]
            for f in files.prefix(5) { votes[await brain.judge(FileInspector.card(for: f)).category, default: 0] += 1 }
            let n = min(files.count, 5)
            // Only subjects and personal records gather under a parent; a company or project folder stands on its own.
            if let top = votes.max(by: { $0.value < $1.value }), [.school, .personal].contains(top.key), Double(top.value) / Double(n) >= 0.6 {
                byCategory[top.key, default: []].append(dir)
            }
        }
        var out: [PlanItem] = []
        for (c, dirs) in byCategory {
            let precedent = precedentParent(for: c).flatMap { $0.hasPrefix(docs + "/") ? $0 : nil }
            guard precedent != nil || dirs.count >= 2 else { continue }
            let parent = precedent ?? docs + "/" + c.rawValue
            let names = dirs.map(\.lastPathComponent).sorted().joined(separator: ", ")
            for d in dirs {
                let dest = SafetyPolicy.freeURL(URL(fileURLWithPath: parent).appendingPathComponent(d.lastPathComponent))
                out.append(PlanItem(id: "", source: canonical(d.path), destination: dest.path, renames: false, moves: true,
                                    newFolder: !fm.fileExists(atPath: parent), category: c, topic: d.lastPathComponent,
                                    confidence: 0.7, decidedBy: "regroup",
                                    why: [precedent != nil ? "you keep \(c.rawValue.lowercased()) in \(URL(fileURLWithPath: parent).lastPathComponent)" : "\(names) are all \(c.rawValue.lowercased())"],
                                    auto: false, folder: true))
            }
        }
        return out
    }
}

extension Plan {
    /// One plan from two (e.g. tidy Downloads + misfits in Documents). Ids are renumbered.
    public func merged(with other: Plan) -> Plan {
        var p = self
        for var i in other.items { i.id = String(p.items.count + 1); p.items.append(i) }
        p.skipped += other.skipped
        p.scope += other.scope
        return p
    }
}


// MARK: - Structure: merge, fold, versions

extension Planner {
    /// Folders Neatly itself created (and didn't undo). Only these are ever folded away.
    func neatlyMadeFolders() -> Set<String> {
        guard let j = trust.journal else { return [] }
        return Set(((try? j.recent(limit: 50_000, includeUndone: false)) ?? []).filter { $0.op == "mkdir" }.map { canonical($0.to) })
    }

    func children(_ dir: String) -> (files: [URL], dirs: [URL]) {
        let all = (try? FileManager.default.contentsOfDirectory(at: URL(fileURLWithPath: dir), includingPropertiesForKeys: [.isDirectoryKey, .isPackageKey], options: [.skipsHiddenFiles])) ?? []
        var files: [URL] = [], dirs: [URL] = []
        for u in all {
            let v = try? u.resourceValues(forKeys: [.isDirectoryKey, .isPackageKey])
            if v?.isDirectory == true && v?.isPackage != true { dirs.append(u) } else { files.append(u) }
        }
        return (files, dirs)
    }

    func moveItem(_ src: URL, into folder: String, folderMove: Bool = false, by: String, why: String) -> PlanItem? {
        let r = folderMove ? policy.folderRefusal(src) : policy.refusal(for: src)
        guard r == nil || r == SafetyPolicy.cloudOnly else { return nil }
        if SafetyPolicy.isCloudOnly(src) && !SafetyPolicy.inICloud(URL(fileURLWithPath: folder)) { return nil }
        return PlanItem(id: "", source: canonical(src.path), destination: SafetyPolicy.freeURL(URL(fileURLWithPath: folder).appendingPathComponent(src.lastPathComponent)).path,
                        renames: false, moves: true, newFolder: !FileManager.default.fileExists(atPath: folder), category: .other, topic: nil,
                        confidence: 0.7, decidedBy: by, why: [why], auto: false, folder: folderMove ? true : nil)
    }

    /// Fold: a folder Neatly made that ended up with 1–2 files goes back into its parent; one that only
    /// holds another folder lets it move up. The person's own folders are never folded.
    func foldItems(_ root: String) -> [PlanItem] {
        let made = neatlyMadeFolders()
        let keep = Set(Self.parentNames.values.flatMap { $0 })
        var out: [PlanItem] = []
        for dir in foldersToAudit([root], depth: 4).map({ canonical($0.path) }) where dir != canonical(root) && made.contains(dir) {
            let name = (dir as NSString).lastPathComponent
            guard !keep.contains(name.lowercased()), !FolderMap.skipFolderNames.contains(name), !Preset.isTimeFolder(name) else { continue }
            let parent = (dir as NSString).deletingLastPathComponent
            let (files, dirs) = children(dir)
            if dirs.isEmpty && (1...2).contains(files.count) {
                out += files.compactMap { moveItem($0, into: parent, by: "fold", why: "only \(files.count) file\(files.count == 1 ? "" : "s") in \(name)") }
            } else if files.isEmpty && dirs.count == 1 {
                if let i = moveItem(dirs[0], into: parent, folderMove: true, by: "fold", why: "\(name) only held \(dirs[0].lastPathComponent)") { out.append(i) }
            }
        }
        return out
    }

    /// Merge: sibling folders that mean the same ("Math" / "Mathematics", "CS 21" / "CSE 21"). The smaller
    /// one's contents move into the bigger one.
    func mergeItems(_ root: String) -> [PlanItem] {
        var out: [PlanItem] = []
        var merged = Set<String>()
        for dir in [URL(fileURLWithPath: root)] + foldersToAudit([root], depth: 3) {
            let subs = children(canonical(dir.path)).dirs.filter { !FolderMap.skipFolderNames.contains($0.lastPathComponent) && policy.folderRefusal($0) == nil }
            for (i, a) in subs.enumerated() {
                for b in subs[(i + 1)...] where !merged.contains(a.path) && !merged.contains(b.path) {
                    let na = a.lastPathComponent, nb = b.lastPathComponent
                    let ca = FolderMap.codes(na), cb = FolderMap.codes(nb)
                    let same = (!ca.isEmpty && !cb.isEmpty) ? FolderMap.sameCourse(ca, cb)
                        : (ca.isEmpty && cb.isEmpty && Tokens.canonicalTopic(na) == Tokens.canonicalTopic(nb) && !Tokens.canonicalTopic(na).isEmpty)
                    guard same else { continue }
                    let (fa, da) = children(a.path), (fb, db) = children(b.path)
                    let (small, big) = fa.count + da.count <= fb.count + db.count ? (a, b) : (b, a)
                    merged.insert(small.path)
                    let (sf, sd) = children(small.path)
                    let why = "\(small.lastPathComponent) and \(big.lastPathComponent) are the same"
                    out += sf.compactMap { moveItem($0, into: canonical(big.path), by: "merge", why: why) }
                    out += sd.compactMap { moveItem($0, into: canonical(big.path), folderMove: true, by: "merge", why: why) }
                }
            }
        }
        return out
    }

    /// Versions: "PO-5", "PO-5-UPDATED", "PO-5-FINALIZED (1)"; "resume_8" … "resume_12". The newest stays,
    /// older ones go to "Older versions" next to it. Nothing is deleted.
    static let olderFolder = "Older versions"
    static var statusWords: Set<String> { Vocabulary.statusWords }
    static var revisedKinds: [String] { Vocabulary.revisedKinds }

    /// The name without copy markers, status words and (for revised document types) version numbers.
    /// Returns nil when nothing version-like was found and the name is too short to trust.
    /// `siblings`: lowercased stems in the same folder. "name 2" is a Finder copy only if "name" exists
    /// ("Homework 2" next to "Homework 7" is not a copy).
    public static func versionBase(_ stem: String, siblings: Set<String> = []) -> (base: String, marked: Bool) {
        var s = stem.lowercased()
        var marked = false
        while true {
            if let r = s.range(of: #"\s*\(\d+\)\s*$"#, options: .regularExpression) { s.removeSubrange(r); marked = true; continue }
            if let r = s.range(of: #"\s+\d$"#, options: .regularExpression), siblings.contains(String(s[..<r.lowerBound])) { s.removeSubrange(r); marked = true; continue }
            break
        }
        var words = s.replacingOccurrences(of: #"[_\-.]+"#, with: " ", options: .regularExpression).split(separator: " ").map(String.init)
        let before = words.count
        words.removeAll { statusWords.contains($0) || $0.range(of: #"^v\d+$|^ver\d*$|^version$"#, options: .regularExpression) != nil }
        if words.count != before { marked = true }
        if revisedKinds.contains(where: { k in words.contains { $0 == k || $0 == k + "s" } }) {   // whole words: "coverage" is not a cover letter
            while let last = words.last, Int(last) != nil { words.removeLast(); marked = true }
        }
        return (words.joined(separator: " "), marked)
    }

    func versionItems(_ root: String) -> [PlanItem] {
        var out: [PlanItem] = []
        for dir in [URL(fileURLWithPath: root)] + foldersToAudit([root], depth: 4) where dir.lastPathComponent != Self.olderFolder {
            let files = children(canonical(dir.path)).files.filter { let r = policy.refusal(for: $0); return r == nil || r == SafetyPolicy.cloudOnly }
            // Someone's code project: its file copies are theirs to manage.
            if files.filter({ FileInspector.kind(forExtension: $0.pathExtension.lowercased()) == .code }).count * 10 >= files.count * 4 { continue }
            let stems = Set(files.map { $0.deletingPathExtension().lastPathComponent.lowercased() })
            func vb(_ f: URL) -> (base: String, marked: Bool) { Self.versionBase(f.deletingPathExtension().lastPathComponent, siblings: stems) }
            let groups = Dictionary(grouping: files) { vb($0).base + "." + $0.pathExtension.lowercased() }
            for (key, members) in groups {
                let letters = key.split(separator: ".").first.map { $0.filter { $0.isLetter || $0.isNumber }.count } ?? 0   // "po 5" counts 3
                let marked = members.contains { vb($0).marked }
                guard letters >= 3, members.count >= (marked ? 2 : 3), marked || members.count >= 3 else { continue }
                // Newest by modification date (the one last worked on).
                let dated = members.map { ($0, (try? $0.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate ?? .distantPast) }
                guard let newest = dated.max(by: { $0.1 < $1.1 })?.0 else { continue }
                let target = canonical(dir.path) + "/" + Self.olderFolder
                for (f, _) in dated where f != newest {
                    if let i = moveItem(f, into: target, by: "versions", why: "older version of \(newest.lastPathComponent)") { out.append(i) }
                }
            }
        }
        return out
    }
}

/// School subjects by name, prefix or course code ("Anthro 5", "CSE29", "Calculus"). Used to spot a file
/// in the wrong subject's folder. Only names that clearly say a subject count; anything else is nil.
public enum Subjects {
    static var table: [(subject: String, words: [String])] { Vocabulary.subjects }

    public static func of(_ name: String) -> String? {
        let s = " " + name.lowercased().replacingOccurrences(of: #"[^a-z]+"#, with: " ", options: .regularExpression) + " "
        let hits = table.filter { $0.words.contains { s.contains(" " + $0 + " ") } }.map(\.subject)
        return hits.count == 1 ? hits[0] : nil   // two subjects in one name: don't guess
    }
}
