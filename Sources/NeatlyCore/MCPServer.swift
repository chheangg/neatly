import Foundation

/// Minimal MCP server over stdio (newline-delimited JSON-RPC 2.0).
/// Tools come straight from `Engine.tools`; nothing here needs editing to add a tool.
public final class MCPServer: @unchecked Sendable {
    let engine: Engine
    var clientName = "mcp"
    public static let version = "0.1.0"

    public static let instructions = """
    Neatly sorts files on this Mac (renames bad names, files things where similar files already live, \
    groups real clusters). Typical flow: `status` → `plan` (changes nothing) → optionally `revise_plan` \
    → `apply` → `undo` if wrong. To remember a decision forever without spending tokens next time, \
    `add_rule`. Use `tree` to learn how the person organizes, `describe` for one file, `space` for disk usage. \
    Paths are shortened with ~. Neatly never deletes or overwrites files.
    """

    public init(engine: Engine) { self.engine = engine }

    public func run() async {
        while let line = readLine(strippingNewline: true) {
            guard !line.trimmingCharacters(in: .whitespaces).isEmpty else { continue }
            if let reply = await handle(line) { write(reply) }
        }
    }

    func write(_ s: String) {
        FileHandle.standardOutput.write(Data((s + "\n").utf8))
    }

    /// Returns the JSON reply, or nil for notifications.
    public func handle(_ line: String) async -> String? {
        guard let data = line.data(using: .utf8),
              let msg = try? JSONDecoder().decode([String: JSONValue].self, from: data) else {
            return encode(["jsonrpc": .string("2.0"), "id": .null, "error": .object(["code": .number(-32700), "message": .string("parse error")])])
        }
        let id = msg["id"]
        let method = msg["method"]?.string ?? ""
        let params: [String: JSONValue] = { if case .object(let o)? = msg["params"] { return o }; return [:] }()
        if id == nil { return nil } // notification (e.g. notifications/initialized)

        func ok(_ result: JSONValue) -> String { encode(["jsonrpc": .string("2.0"), "id": id!, "result": result]) }
        func fail(_ code: Int, _ message: String) -> String {
            encode(["jsonrpc": .string("2.0"), "id": id!, "error": .object(["code": .number(Double(code)), "message": .string(message)])])
        }

        switch method {
        case "initialize":
            if case .object(let info)? = params["clientInfo"], let n = info["name"]?.string { clientName = n }
            return ok(.object([
                "protocolVersion": params["protocolVersion"] ?? .string("2025-06-18"),
                "capabilities": .object(["tools": .object([:])]),
                "serverInfo": .object(["name": .string("neatly"), "version": .string(Self.version)]),
                "instructions": .string(Self.instructions),
            ]))
        case "ping":
            return ok(.object([:]))
        case "tools/list":
            return ok(.object(["tools": .array(engine.tools.map { t in
                .object([
                    "name": .string(t.name),
                    "description": .string(t.summary),
                    "inputSchema": t.inputSchema,
                    "annotations": .object(["readOnlyHint": .bool(!t.mutates), "destructiveHint": .bool(false), "idempotentHint": .bool(!t.mutates)]),
                ])
            })]))
        case "tools/call":
            guard let name = params["name"]?.string else { return fail(-32602, "missing tool name") }
            let args: Args = { if case .object(let o)? = params["arguments"] { return o }; return [:] }()
            do {
                let out = try await engine.call(name, args, actor: clientName)
                let text = try JSONOut.encode(out)
                return ok(.object(["content": .array([.object(["type": .string("text"), "text": .string(text)])]), "isError": .bool(false)]))
            } catch {
                return ok(.object(["content": .array([.object(["type": .string("text"), "text": .string("\(error)")])]), "isError": .bool(true)]))
            }
        default:
            return fail(-32601, "method not found: \(method)")
        }
    }

    func encode(_ v: [String: JSONValue]) -> String { (try? JSONOut.encode(v)) ?? "{}" }
}
