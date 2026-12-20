import Foundation
import NeatlyCore

// neatly <tool> [positional…] [--param value …] [--json '{…}'] [--agent name] [--pretty]
// neatly tools | mcp | watch [--interval 15] [--all] [--once] | install | uninstall
// Output is always JSON on stdout; errors are {"error": "..."} with exit code 1.

func fail(_ message: String) -> Never {
    print((try? JSONOut.encode(["error": message])) ?? "{\"error\":\"\(message)\"}")
    exit(1)
}

var argv = Array(CommandLine.arguments.dropFirst())
let pretty = argv.contains("--pretty") || isatty(STDOUT_FILENO) != 0
argv.removeAll { $0 == "--pretty" }

@MainActor func take(_ flag: String) -> String? {
    guard let i = argv.firstIndex(of: flag), i + 1 < argv.count else { return nil }
    let v = argv[i + 1]; argv.removeSubrange(i...(i + 1)); return v
}
@MainActor func takeFlag(_ flag: String) -> Bool {
    guard let i = argv.firstIndex(of: flag) else { return false }
    argv.remove(at: i); return true
}

let agent = take("--agent") ?? "cli"
let command = argv.first ?? "help"
argv = Array(argv.dropFirst())

let engine: Engine
do { engine = try Engine() } catch { fail("\(error)") }

switch command {
case "help", "--help", "-h":
    let lines = engine.tools.map { t in
        let ps = t.params.map { $0.required ? "--\($0.name)" : "[--\($0.name)]" }.joined(separator: " ")
        return "  \(t.name) \(ps)\n      \(t.summary)"
    }
    print("""
    neatly: sorts your files. JSON in, JSON out.

    Special:
      tools            list tools as JSON (same as MCP tools/list)
      mcp              run the MCP server on stdio
      watch            tidy new files in watched folders [--interval 15] [--all] [--once]

    Tools (first positional fills the first param; --json '{…}' passes raw args; --agent names you in the journal):
    \(lines.joined(separator: "\n"))
    """)

case "tools":
    struct T: Encodable { var name: String; var summary: String; var mutates: Bool; var input: JSONValue }
    print(try JSONOut.encode(engine.tools.map { T(name: $0.name, summary: $0.summary, mutates: $0.mutates, input: $0.inputSchema) }, pretty: pretty))

case "mcp":
    await MCPServer(engine: engine).run()

case "install":
    // Start `neatly watch` at login (LaunchAgent). Copies this binary into Neatly's home.
    let service = WatchService(paths: engine.paths)
    let me = URL(fileURLWithPath: CommandLine.arguments[0]).resolvingSymlinksInPath()
    do {
        let p = try service.install(executable: me, interval: Int(take("--interval") ?? "15") ?? 15)
        print(try JSONOut.encode(["installed": tilde(p.path), "binary": tilde(service.binary.path), "log": tilde(service.log.path)], pretty: pretty))
    } catch { fail("\(error)") }

case "uninstall":
    do { try WatchService(paths: engine.paths).uninstall(); print(#"{"installed":false}"#) } catch { fail("\(error)") }

case "watch":
    let interval = Double(take("--interval") ?? "15") ?? 15
    let all = takeFlag("--all")
    let once = takeFlag("--once")
    let w = Watcher(engine: engine, interval: interval, includeExisting: all)
    if once {
        // For agents and tests: one pass now, ignoring the grace period.
        var s = engine.settings; let grace = s.graceSeconds; s.graceSeconds = 0
        try? engine.settingsStore.save(s)
        _ = w.ready()
        let r = await w.tick()
        s.graceSeconds = grace; try? engine.settingsStore.save(s)
        print(try JSONOut.encode(r.map(AnyEncodable.init) ?? AnyEncodable(["done": 0]), pretty: pretty))
    } else {
        await w.run()
    }

default:
    guard let tool = engine.tool(command) else { fail("unknown command '\(command)'. Run `neatly help`.") }
    var args: Args = [:]
    if let raw = take("--json") {
        guard let d = raw.data(using: .utf8), let o = try? JSONDecoder().decode(Args.self, from: d) else { fail("--json is not a JSON object") }
        args = o
    }
    var positionals: [String] = []
    var i = 0
    while i < argv.count {
        let a = argv[i]
        if a.hasPrefix("--") {
            let key = String(a.dropFirst(2)).replacingOccurrences(of: "-", with: "_")
            let param = tool.params.first { $0.name == key }
            if i + 1 < argv.count, !argv[i + 1].hasPrefix("--") {
                let v = argv[i + 1]
                if param?.type == "array", v.hasPrefix("[") || v.hasPrefix("{"),
                   let parsed = try? JSONDecoder().decode(JSONValue.self, from: Data(v.utf8)) {
                    // JSON from the command line: a list, or one object (revise_plan --changes '{"id":"1","drop":true}')
                    if case .array = parsed { args[key] = parsed } else { args[key] = .array((args[key].flatMap { if case .array(let a) = $0 { a } else { nil } } ?? []) + [parsed]) }
                } else if param?.type == "array" {
                    // --paths A B C: every value up to the next flag
                    var list = args[key]?.strings ?? []
                    var j = i + 1
                    while j < argv.count, !argv[j].hasPrefix("--") { list += JSONValue.string(argv[j]).strings ?? []; j += 1 }
                    args[key] = .array(list.map(JSONValue.string))
                    i = j; continue
                } else { args[key] = .string(v) }
                i += 2
            } else { args[key] = .bool(true); i += 1 }
        } else { positionals.append(a); i += 1 }
    }
    if !positionals.isEmpty, let first = tool.params.first, args[first.name] == nil {
        args[first.name] = first.type == "array" ? .array(positionals.map(JSONValue.string)) : .string(positionals.joined(separator: " "))
    }
    do {
        let out = try await engine.call(command, args, actor: agent)
        print(try JSONOut.encode(out, pretty: pretty))
    } catch { fail("\(error)") }
}
