import Foundation

/// The single entry point. CLI, MCP and (later) the app all call `engine.call(tool, args)`.
/// To add a capability: add one `Tool` in `Tools.swift`. It shows up in the CLI and MCP automatically.
public final class Engine: @unchecked Sendable {
    public let paths: AppPaths
    public let settingsStore: SettingsStore
    public let rules: RuleStore
    public let plans: PlanStore
    public let journal: Journal
    /// Inject a decider in tests; nil means "pick from settings.brain".
    let deciderOverride: Decider??

    public init(paths: AppPaths = AppPaths(), decider: Decider?? = nil) throws {
        self.paths = paths
        Vocabulary.load(from: paths.home.appendingPathComponent("vocabulary.json"))
        if Preset.userDir == nil { Preset.userDir = paths.home.appendingPathComponent("presets") }  // the app's one engine
        settingsStore = SettingsStore(url: paths.settings)
        rules = RuleStore(url: paths.rules)
        plans = PlanStore(dir: paths.plansDir)
        journal = try Journal(url: paths.journal)
        deciderOverride = decider
    }

    public var settings: Settings { settingsStore.load() }

    public lazy var judgments = JudgmentCache(journal: journal)
    /// Tests with an injected decider opt in to the cache with this.
    public var cacheJudgments = false

    public func brain() -> Brain {
        var b = deciderOverride.map { Brain(rules: rules, model: $0) } ?? Brain(rules: rules, mode: settings.brain)
        if deciderOverride == nil || cacheJudgments { b.cache = judgments }   // tests stay uncached unless they ask
        return b
    }

    public var presetsDir: URL { paths.home.appendingPathComponent("presets") }
    public func planner() -> Planner { var p = Planner(settings: settings, brain: brain(), trust: Trust(journal: journal)); p.presetsDir = presetsDir; return p }
    public func executor() -> Executor { Executor(policy: SafetyPolicy(allowedRoots: settings.allowedRoots), journal: journal) }

    public lazy var tools: [Tool] = Tools.all(self)

    public func tool(_ name: String) -> Tool? { tools.first { $0.name == name } }

    /// Run a tool by name. `actor` is who asked (CLI --agent, MCP client name) and is written to the journal.
    public func call(_ name: String, _ args: Args, actor: String = "cli") async throws -> AnyEncodable {
        guard let t = tool(name) else {
            throw NeatlyError.badArgument("unknown tool '\(name)'. Tools: \(tools.map(\.name).joined(separator: ", "))")
        }
        return try await t.run(try Self.checked(args, for: t), actor)
    }

    /// Arguments as the tool declared them, or a clear error: unknown names (a typo must not silently
    /// change what a call does), wrong types, values outside an enum, numbers that aren't sane counts.
    /// Tools can then read what they declared without crashing the server.
    static func checked(_ args: Args, for t: Tool) throws -> Args {
        var out: Args = [:]
        for (k, v) in args {
            guard let p = t.params.first(where: { $0.name == k }) else {
                throw NeatlyError.badArgument("\(t.name) has no '\(k)'. It takes: \(t.params.map(\.name).joined(separator: ", "))")
            }
            if case .null = v { continue }   // null = not given
            switch p.type {
            case "integer", "number":
                guard let d = v.double else { throw NeatlyError.badArgument("\(t.name) '\(k)' must be a number") }
                guard d >= 0, d <= 1_000_000 else { throw NeatlyError.badArgument("\(t.name) '\(k)' must be between 0 and 1000000") }
                out[k] = .number(p.type == "integer" ? d.rounded() : d)
            case "string":
                guard let s = v.string else { throw NeatlyError.badArgument("\(t.name) '\(k)' must be a string") }
                if let opts = p.options, !opts.contains(s) {
                    throw NeatlyError.badArgument("\(t.name) '\(k)' must be one of: \(opts.joined(separator: ", "))")
                }
                out[k] = .string(s)
            case "boolean":
                guard let b = v.bool else { throw NeatlyError.badArgument("\(t.name) '\(k)' must be true or false") }
                out[k] = .bool(b)
            case "array":
                switch v {
                case .array(let a):
                    if p.items == "string", a.contains(where: { $0.string == nil }) { throw NeatlyError.badArgument("\(t.name) '\(k)' must be a list of strings") }
                    if p.items == "object", a.contains(where: { if case .object = $0 { return false }; return true }) {
                        throw NeatlyError.badArgument("\(t.name) '\(k)' must be a list of objects")
                    }
                    out[k] = v
                case .string where p.items != "object": out[k] = v     // "a, b" from the CLI
                default: throw NeatlyError.badArgument("\(t.name) '\(k)' must be a list")
                }
            default: out[k] = v
            }
        }
        for p in t.params where p.required && out[p.name] == nil {
            throw NeatlyError.badArgument("\(t.name) needs '\(p.name)': \(p.help)")
        }
        return out
    }
}

public struct ToolParam: Sendable {
    public var name: String
    public var type: String          // JSON schema type: string | number | integer | boolean | array
    public var required: Bool
    public var help: String
    public var items: String?        // element type for arrays
    public var options: [String]?    // enum values

    public init(_ name: String, _ type: String, required: Bool = false, _ help: String, items: String? = nil, options: [String]? = nil) {
        self.name = name; self.type = type; self.required = required; self.help = help; self.items = items; self.options = options
    }
}

public struct Tool: Sendable {
    public var name: String
    public var summary: String
    public var params: [ToolParam]
    /// Changes files or state. Read-only tools are safe to call freely.
    public var mutates: Bool
    public var run: @Sendable (Args, String) async throws -> AnyEncodable

    /// JSON schema for MCP `inputSchema`.
    public var inputSchema: JSONValue {
        var props: [String: JSONValue] = [:]
        for p in params {
            var o: [String: JSONValue] = ["type": .string(p.type), "description": .string(p.help)]
            if let i = p.items { o["items"] = .object(["type": .string(i)]) }
            if let opts = p.options { o["enum"] = .array(opts.map { .string($0) }) }
            props[p.name] = .object(o)
        }
        return .object([
            "type": .string("object"),
            "properties": .object(props),
            "required": .array(params.filter(\.required).map { .string($0.name) }),
        ])
    }
}

/// Shorten paths for output: "/Users/x/Documents/a.pdf" → "~/Documents/a.pdf". Saves agent tokens.
public func tilde(_ path: String) -> String {
    let home = FileManager.default.homeDirectoryForCurrentUser.path
    return path.hasPrefix(home + "/") ? "~" + path.dropFirst(home.count) : path
}

public func expand(_ path: String) -> String {
    canonical((path as NSString).expandingTildeInPath)
}

/// One spelling per location: symlinks resolved (/var → /private/var), "..", "." removed.
/// Every path Neatly compares goes through this.
public func canonical(_ path: String) -> String {
    URL(fileURLWithPath: path).standardizedFileURL.resolvingSymlinksInPath().path
}
