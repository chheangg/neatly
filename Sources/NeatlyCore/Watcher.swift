import Foundation
import CoreServices

/// Watches the top level of watched folders and tidies files once they have rested.
/// Polling (default every 15 s) instead of FSEvents: simpler, robust, cheap at top level.
/// Only files added after `Settings.watchSince` are touched ("only new files"), even across restarts.
/// Files already decided once are remembered in `watched.json` and not re-planned.
public final class Watcher: @unchecked Sendable {
    let engine: Engine
    let interval: TimeInterval
    var seen: [String: (first: Date, size: Int64)] = [:]
    var baseline: Set<String> = []
    public var log: (String) -> Void = { FileHandle.standardError.write(Data(($0 + "\n").utf8)) }

    public init(engine: Engine, interval: TimeInterval = 15, includeExisting: Bool = false) {
        self.engine = engine
        self.interval = interval
        if !includeExisting {
            var s = engine.settings
            if s.watchSince == nil { s.watchSince = Date(); try? engine.settingsStore.save(s) }
            let since = s.watchSince ?? Date()
            baseline = Set(listing().filter { Self.added($0) < since }.map(\.path))
            baseline.formUnion(decided)
        }
    }

    var decidedURL: URL { engine.paths.home.appendingPathComponent("watched.json") }
    var decided: Set<String> {
        get { (try? JSONDecoder().decode(Set<String>.self, from: Data(contentsOf: decidedURL))) ?? [] }
        set { try? JSONEncoder().encode(newValue).write(to: decidedURL) }
    }

    /// When the file arrived in its folder (Finder's "Date Added"), else its creation date.
    static func added(_ url: URL) -> Date {
        let v = try? url.resourceValues(forKeys: [.addedToDirectoryDateKey, .creationDateKey])
        return v?.addedToDirectoryDate ?? v?.creationDate ?? .distantPast
    }

    /// Files that were already there before Neatly started watching are the person's to decide:
    /// look and steady mode only propose them (new arrivals are done when sure), unless `sortOld` says do those too.
    /// A file whose move the person undid is never moved alone again, whatever the settings.
    func holdingOldFiles(_ plan: Plan) -> Plan {
        let s = engine.settings, since = s.watchSince ?? .distantFuture
        var p = plan
        for i in p.items.indices where p.items[i].auto {
            let src = p.items[i].source
            if engine.journal.wasUndone(src) || (!s.sortOld && Self.added(URL(fileURLWithPath: src)) < since) { p.items[i].auto = false }
        }
        return p
    }

    /// Loose files at the top of Documents that nobody has touched for a week, when `sortOld` is on. Something being
    /// worked on stays put. A few a day, so Documents never changes all at once.
    static let documentsPerDay = 10
    func quietDocuments(now: Date) -> [URL] {
        let s = engine.settings
        guard s.sortOld, !s.watchRoots.map(canonical).contains(canonical(s.documentsDir)) else { return [] }
        if !Calendar.current.isDate(documentsDay, inSameDayAs: now) { documentsDay = now; documentsToday = 0 }
        guard documentsToday < Self.documentsPerDay else { return [] }
        let files = (try? FileManager.default.contentsOfDirectory(at: URL(fileURLWithPath: s.documentsDir), includingPropertiesForKeys: nil, options: [.skipsHiddenFiles])) ?? []
        return files.filter { u in
            let changed = (try? u.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate ?? now
            // Finder's "Last opened", not the disk's access date: Neatly reading a file changes that one.
            let used = MDItemCreateWithURL(nil, u as CFURL).flatMap { MDItemCopyAttribute($0, kMDItemLastUsedDate) as? Date } ?? .distantPast
            return [changed, Self.added(u), used].allSatisfy { now.timeIntervalSince($0) >= 7 * 24 * 3600 }
        }
    }
    var documentsDay = Date.distantPast, documentsToday = 0

    /// Rested: unchanged for the folder's rest time, and in the folder at least that long.
    func hasRested(_ u: URL, now: Date, preset: Preset) -> Bool {
        let rest = engine.settings.restSeconds(for: u.deletingLastPathComponent().path, preset: preset)
        let m = (try? u.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? now
        return now.timeIntervalSince(m) >= rest && now.timeIntervalSince(Self.added(u)) >= rest
    }

    /// Every loose file `decided` may remember: the watched folders and the top of Documents.
    func loosePaths() -> Set<String> {
        let docs = (try? FileManager.default.contentsOfDirectory(at: URL(fileURLWithPath: engine.settings.documentsDir), includingPropertiesForKeys: nil, options: [.skipsHiddenFiles])) ?? []
        return Set((listing() + docs).map(\.path))
    }

    func listing() -> [URL] {
        let fm = FileManager.default
        return engine.settings.watchRoots.flatMap { root in
            (try? fm.contentsOfDirectory(at: URL(fileURLWithPath: root), includingPropertiesForKeys: nil, options: [.skipsHiddenFiles])) ?? []
        }
    }

    /// Files that have rested: unchanged size, older than the grace period since first seen and since modified.
    public func ready(now: Date = Date()) -> [URL] {
        let s = engine.settings
        let preset = Preset.named(s.preset, dir: engine.presetsDir)
        let rest = Dictionary(uniqueKeysWithValues: Set(s.watchRoots.map(canonical)).map { ($0, s.restSeconds(for: $0, preset: preset)) })
        var out: [URL] = []
        var present = Set<String>()
        for url in listing() where !baseline.contains(url.path) {
            // Files only: folders (including Neatly's own Duplicates / Archives / Screenshots) are never "new arrivals".
            var isDir: ObjCBool = false
            if FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir), isDir.boolValue,
               !SafetyPolicy.bundleExtensions.contains(url.pathExtension.lowercased()) { continue }
            present.insert(url.path)
            let attrs = try? FileManager.default.attributesOfItem(atPath: url.path)
            let size = (attrs?[.size] as? NSNumber)?.int64Value ?? 0
            let modified = attrs?[.modificationDate] as? Date ?? now
            let grace = rest[canonical(url.deletingLastPathComponent().path)] ?? s.graceSeconds
            if let s = seen[url.path], s.size == size {
                if now.timeIntervalSince(s.first) >= grace && now.timeIntervalSince(modified) >= grace { out.append(url) }
            } else {
                seen[url.path] = (seen[url.path]?.first ?? now, size)
            }
        }
        seen = seen.filter { present.contains($0.key) }
        return out
    }

    /// One pass: plan the rested files and apply what Neatly may do on its own.
    @discardableResult
    public func tick(now: Date = Date()) async -> ApplyResult? {
        guard !engine.settings.paused else { return nil }
        let files = ready(now: now)
        guard !files.isEmpty else { return nil }
        let plan = await engine.planner().plan(files.map(\.path))
        try? engine.plans.save(plan)
        let result = engine.executor().apply(plan, autoOnly: true, actor: "watch")
        for f in files { baseline.insert(f.path); seen[f.path] = nil } // decided once; leftovers are not retried every tick
        decided = decided.union(files.map(\.path)).union(result.done.map(\.to)).intersection(loosePaths())
        for d in result.done { log("tidied → \(tilde(d.to))") }
        let doneIds = Set(result.done.map(\.item))
        let held = plan.items.filter { !doneIds.contains($0.id) }
        if !held.isEmpty { engine.plans.addPending(held, brain: plan.brain); log("\(held.count) suggestion(s) added to pending") }
        return result
    }

    var ticks = 0

    /// Quiet-time work: notice files the person moved after Neatly placed them, keep the judgment
    /// cache warm (so patterns are seen across many files without a burst of model calls), prune it.
    public func upkeep() async {
        Vocabulary.load(from: engine.paths.home.appendingPathComponent("vocabulary.json"))
        ticks += 1
        if await whenFullStep() != nil { return }
        let corrections = Corrections(journal: engine.journal)
        if ticks % 20 == 1 {
            for c in corrections.check() { log("you moved \(tilde(c.neatlyPath)) → \(tilde(c.userPath)); noted") }
        }
        if ticks % 240 == 1 { engine.judgments.prune() }
        if await lookIfDue() != nil { return }
        if engine.settings.steady { await steadyStep() }
        else if ticks % 4 == 0 { await warm(budget: Self.warmBudget) }   // learning only: ~6 files a minute
    }

    static let warmBudget = 6

    /// The scheduled look, when `lookHours` have passed since the last one (idle, not paused, not in Low Power Mode).
    @discardableResult
    public func lookIfDue(now: Date = Date()) async -> LookSummary? {
        let h = engine.settings.lookHours
        guard h > 0, !engine.settings.paused, !ProcessInfo.processInfo.isLowPowerModeEnabled else { return nil }
        if engine.settings.lookOnlyCharging && !Power.onCharger { return nil }   // waits for the charger; still due then
        if let last = LookSummary.last(engine), now.timeIntervalSince(last.time) < h * 3600 { return nil }
        return await Power.stayAwake("Neatly is taking a full look at your folders") { await look(now: now) }
    }

    /// A full look: every rested loose file in the watched folders is planned again, so rules added
    /// since and trust earned since apply. Sure things are done; the rest refresh the pending suggestions
    /// (never re-proposing what the person unchecked). Folders and Documents are left to the person.
    public func look(now: Date = Date(), limit: Int = 150) async -> LookSummary {
        let s = engine.settings
        let policy = SafetyPolicy(allowedRoots: s.allowedRoots)
        let preset = Preset.named(s.preset, dir: engine.presetsDir)
        let files = listing()
            .filter { u in
                var d: ObjCBool = false
                guard FileManager.default.fileExists(atPath: u.path, isDirectory: &d) else { return false }
                if d.boolValue && !SafetyPolicy.bundleExtensions.contains(u.pathExtension.lowercased()) { return false }
                return policy.refusal(for: u) == nil && hasRested(u, now: now, preset: preset)
            }
            .map { ($0, (try? $0.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast) }
            .sorted { $0.1 > $1.1 }.prefix(limit).map(\.0)
        var tidied = 0
        if !files.isEmpty {
            let plan = holdingOldFiles(await engine.planner().plan(files.map(\.path)).withoutDismissed(engine.journal))
            try? engine.plans.save(plan)
            let result = engine.executor().apply(plan, autoOnly: true, actor: "watch")
            tidied = result.done.count
            for d in result.done { log("tidied → \(tilde(d.to))") }
            let doneIds = Set(result.done.map(\.item))
            let held = plan.items.filter { !doneIds.contains($0.id) && !$0.auto }
            if !held.isEmpty { engine.plans.addPending(held, brain: plan.brain) }
            engine.plans.removePending(sources: Set(plan.items.filter { doneIds.contains($0.id) }.map(\.source)))
            decided = decided.union(files.map(\.path)).intersection(loosePaths())
        }
        let summary = LookSummary(time: now, looked: files.count, tidied: tidied, waiting: engine.plans.pending().items.count)
        summary.save(engine)
        log("looked at \(files.count): tidied \(tidied), \(summary.waiting) waiting")
        return summary
    }

    /// Steady mode: one older loose file per idle tick, newest first. Done if sure (same trust as new
    /// files); otherwise its suggestions join the pending plan that the app's Tidy opens instantly.
    /// Never touches Documents' folders or moves folders: that stays in Tidy, with the person.
    @discardableResult
    public func steadyStep(now: Date = Date()) async -> String? {
        guard !ProcessInfo.processInfo.isLowPowerModeEnabled, !engine.settings.paused else { return nil }
        let s = engine.settings
        let policy = SafetyPolicy(allowedRoots: s.allowedRoots)
        let preset = Preset.named(s.preset, dir: engine.presetsDir)
        let done = decided
        // Rested files only: a file that just arrived waits its folder's rest time (Desktop 60 min), like any new file.
        let quiet = quietDocuments(now: now)
        let next = (listing() + quiet)
            .filter { !done.contains($0.path) && policy.refusal(for: $0) == nil && hasRested($0, now: now, preset: preset) }
            .map { ($0, (try? $0.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast) }
            .max { $0.1 < $1.1 }?.0
        guard let file = next else { return nil }
        let plan = holdingOldFiles(await engine.planner().plan([file.path]).withoutDismissed(engine.journal))
        try? engine.plans.save(plan)
        let result = engine.executor().apply(plan, autoOnly: true, actor: "watch")
        for d in result.done { log("tidied → \(tilde(d.to))") }
        let doneIds = Set(result.done.map(\.item))
        let held = plan.items.filter { !doneIds.contains($0.id) && !$0.auto }
        if !held.isEmpty { engine.plans.addPending(held, brain: plan.brain) }
        engine.plans.removePending(sources: Set(plan.items.filter { doneIds.contains($0.id) }.map(\.source)))
        if quiet.contains(where: { $0.path == file.path }) { documentsToday += 1 }
        var d = done; d.insert(file.path)
        decided = d.intersection(loosePaths())
        return file.path
    }

    /// Files each when-full rule last sorted: it fires again only when a file not in this set arrives.
    var whenFullFired: [String: Set<String>] = [:]

    /// The person's "when a folder fills up" rules: once more than `over` new matching files sit loose in
    /// the folder, sort them all (see `WhenFull`). Runs even on battery; it's the person's own rule.
    @discardableResult
    public func whenFullStep(now: Date = Date()) async -> ApplyResult? {
        let s = engine.settings
        guard !s.paused else { return nil }
        let since = s.watchSince ?? .distantFuture
        let policy = SafetyPolicy(allowedRoots: s.allowedRoots)
        let fm = FileManager.default
        for rule in s.whenFull where rule.enabled && rule.over >= 0 {
            let folder = URL(fileURLWithPath: expand(rule.folder))
            let files = ((try? fm.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles])) ?? []).filter { u in
                var d: ObjCBool = false
                guard fm.fileExists(atPath: u.path, isDirectory: &d), !d.boolValue || SafetyPolicy.bundleExtensions.contains(u.pathExtension.lowercased()) else { return false }
                // Unchanged for a minute, so a download still being written isn't taken mid-way.
                let m = (try? u.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? now
                return rule.matches(u) && Self.added(u) >= since && now.timeIntervalSince(m) >= 60 && policy.refusal(for: u) == nil
            }
            let paths = Set(files.map(\.path))
            guard paths.count > rule.over, !paths.isSubset(of: whenFullFired[rule.id] ?? []) else { continue }
            whenFullFired[rule.id] = paths
            let batch = files.sorted { Self.added($0) < Self.added($1) }.prefix(200).map(\.path)
            var plan = await engine.planner().plan(batch).withoutDismissed(engine.journal)
            let mine = Set(batch.map(canonical))   // only these files: never older neighbours clustering found
            plan.items = plan.items.filter { mine.contains(canonical($0.source)) }
            try? engine.plans.save(plan)
            let result = engine.executor().apply(plan, actor: "when-full")
            log("\(rule.sentence): \(paths.count) files, sorted \(result.done.count)")
            engine.plans.removePending(sources: Set(plan.items.filter { i in result.done.contains { $0.item == i.id } }.map(\.source)))
            decided = decided.union(batch).union(result.done.map(\.to)).intersection(loosePaths())
            baseline.formUnion(batch)
            return result
        }
        return nil
    }

    /// Judge a few loose files that have no judgment yet, newest first. Skipped in Low Power Mode.
    public func warm(budget: Int) async {
        guard budget > 0, !ProcessInfo.processInfo.isLowPowerModeEnabled, !engine.settings.paused else { return }
        let s = engine.settings
        let policy = SafetyPolicy(allowedRoots: s.allowedRoots)
        let brain = engine.brain()
        var loose: [(URL, Date)] = []
        for root in Set((s.watchRoots + [s.documentsDir]).map(canonical)) {
            let items = (try? FileManager.default.contentsOfDirectory(at: URL(fileURLWithPath: root), includingPropertiesForKeys: [.contentModificationDateKey], options: [.skipsHiddenFiles])) ?? []
            for f in items where policy.refusal(for: f) == nil && brain.cache?.get(f) == nil {
                loose.append((f, (try? f.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast))
            }
        }
        for (f, _) in loose.sorted(by: { $0.1 > $1.1 }).prefix(budget) { _ = await brain.judge(FileInspector.card(for: f)) }
    }

    public func run() async {
        let st = engine.settings, preset = Preset.named(st.preset, dir: engine.presetsDir)
        log("watching " + st.watchRoots.map { "\(tilde($0)) (rest \(Int(st.restSeconds(for: $0, preset: preset) / 60))m)" }.joined(separator: ", ") + " every \(Int(interval))s")
        while true {
            if await tick() == nil { await upkeep() }
            try? await Task.sleep(for: .seconds(interval))
        }
    }
}

/// What the last scheduled look did (`<home>/look.json`); the app turns a new one into a notification.
public struct LookSummary: Codable, Sendable, Equatable {
    public var time: Date
    public var looked: Int
    public var tidied: Int
    public var waiting: Int
    static func url(_ e: Engine) -> URL { e.paths.home.appendingPathComponent("look.json") }
    public static func last(_ e: Engine) -> LookSummary? {
        let d = JSONDecoder(); d.dateDecodingStrategy = .iso8601
        return (try? Data(contentsOf: url(e))).flatMap { try? d.decode(LookSummary.self, from: $0) }
    }
    func save(_ e: Engine) {
        let enc = JSONEncoder(); enc.dateEncodingStrategy = .iso8601
        try? enc.encode(self).write(to: Self.url(e), options: .atomic)
    }
}
