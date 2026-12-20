import Foundation

/// Leave-one-out placement test on the person's own folders: take a file they already filed, pretend
/// it just arrived, and see whether Neatly would put it back. Read-only. Scored by how full the folder
/// is (occupancy: placement is hardest in nearly empty folders) — see "The Occupancy Curve" (2026).
///
/// Outcomes per file: right (same folder, or a time folder of it), near (parent/child of the right
/// folder), abstain (no home: the file would stay put; safe), wrong (a different folder: the costly one).
public struct PlacementEval: Sendable {
    public struct Case: Codable, Sendable { public var file, expected: String; public var got: String?; public var outcome: String
        public var score: Double?; public var why: [String]; public var occupancy: Int }
    public struct Report: Codable, Sendable {
        public var files: Int, right: Int, near: Int, abstain: Int, wrong: Int
        public var accuracy: Double            // right / files
        public var precision: Double           // right / (right + near + wrong): when it acts, how often it's right
        public var byOccupancy: [String: [String: Int]]
        public var mistakes: [Case]
        public var seconds: Double
    }

    let planner: Planner

    public init(planner: Planner) { self.planner = planner }

    /// Replay: every file Neatly moved out of `from` (still where it landed) is decided again as if it
    /// had just arrived, and compared with where it is now.
    public func replay(from: String, journal: Journal, roots: [String], limit: Int = 400) async -> Report {
        let base = canonical(from)
        var seen = Set<String>()
        let files = ((try? journal.recent(limit: 20_000)) ?? []).filter { $0.op == "move" && !$0.undone && $0.from.hasPrefix(base + "/") }
            .map { URL(fileURLWithPath: $0.to) }
            .filter { FileManager.default.fileExists(atPath: $0.path) && seen.insert($0.path).inserted && !$0.path.hasPrefix(base + "/Duplicates/") }
        let map = FolderMap(roots: roots.map(canonical), policy: planner.policy)
        let picks = files.prefix(limit).compactMap { f -> (URL, FolderProfile)? in
            let dir = canonical(f.deletingLastPathComponent().path)
            return map.profiles.first { $0.path == dir }.map { (f, $0) }
        }
        return await score(picks, map: map, roots: roots, start: Date())
    }

    public func run(roots: [String], perFolder: Int = 3, limit: Int = 200, minFolderFiles: Int = 2) async -> Report {
        let start = Date()
        let map = FolderMap(roots: roots.map(canonical), policy: planner.policy)
        // Sample a few files from every organized folder (not time folders, not parked ones).
        var picks: [(URL, FolderProfile)] = []
        for p in map.profiles where p.fileCount >= minFolderFiles && !Preset.isTimeFolder(URL(fileURLWithPath: p.path).lastPathComponent) {
            let files = ((try? FileManager.default.contentsOfDirectory(at: URL(fileURLWithPath: p.path), includingPropertiesForKeys: nil, options: [.skipsHiddenFiles])) ?? [])
                .filter { let r = planner.policy.refusal(for: $0); return r == nil || r == SafetyPolicy.cloudOnly }
                .sorted { $0.lastPathComponent < $1.lastPathComponent }
            // Spread picks across the folder rather than the first few names.
            let step = max(1, files.count / perFolder)
            for i in stride(from: 0, to: files.count, by: step).prefix(perFolder) { picks.append((files[i], p)) }
        }
        picks = Array(picks.prefix(limit))
        return await score(picks, map: map, roots: roots, start: start)
    }

    func score(_ picks: [(URL, FolderProfile)], map: FolderMap, roots: [String], start: Date) async -> Report {
        var cases: [Case] = []
        for (file, profile) in picks {
            let card = FileInspector.card(for: file, readContent: planner.brain.cache?.get(file) == nil)
            let j = await planner.brain.judge(card)
            let expected = profile.path
            var got = map.without(file).best(card, j)
            if var g = got { while Preset.isTimeFolder(URL(fileURLWithPath: g.folder).lastPathComponent) { g.folder = URL(fileURLWithPath: g.folder).deletingLastPathComponent().path }; got = g }
            let outcome: String
            if let g = got?.folder {
                if g == expected { outcome = "right" }
                else if g.hasPrefix(expected + "/") || expected.hasPrefix(g + "/") { outcome = "near" }
                // Sibling folders under the same project ("GLHS20/docs" vs "GLHS20/readings"): close, not lost.
                else if (g as NSString).deletingLastPathComponent == (expected as NSString).deletingLastPathComponent,
                        !roots.map(canonical).contains((expected as NSString).deletingLastPathComponent) { outcome = "near" }
                else { outcome = "wrong" }
            } else { outcome = "abstain" }
            cases.append(Case(file: tilde(file.path), expected: tilde(expected), got: got.map { tilde($0.folder) }, outcome: outcome,
                              score: got?.score, why: got?.why ?? [], occupancy: profile.fileCount - 1))
        }
        func bucket(_ n: Int) -> String { n <= 2 ? "1-2" : n <= 5 ? "3-5" : n <= 20 ? "6-20" : "21+" }
        var by: [String: [String: Int]] = [:]
        for c in cases { by[bucket(c.occupancy), default: [:]][c.outcome, default: 0] += 1 }
        let count = { (o: String) in cases.filter { $0.outcome == o }.count }
        let r = count("right"), n = count("near"), a = count("abstain"), w = count("wrong")
        return Report(files: cases.count, right: r, near: n, abstain: a, wrong: w,
                      accuracy: cases.isEmpty ? 0 : (Double(r) / Double(cases.count) * 1000).rounded() / 1000,
                      precision: r + n + w == 0 ? 0 : (Double(r) / Double(r + n + w) * 1000).rounded() / 1000,
                      byOccupancy: by, mistakes: Array(cases.filter { $0.outcome == "wrong" }.sorted { ($0.score ?? 0) > ($1.score ?? 0) }.prefix(40)),
                      seconds: (Date().timeIntervalSince(start) * 10).rounded() / 10)
    }
}
