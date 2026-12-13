import AppCore
import Foundation
import Synchronization

/// The MCP side of `pankapture-mcp` (AG-1, ADR-52): JSON-RPC 2.0 messages,
/// one per line, answered by hand like the AI clients (ADR-10).
///
/// It serves both protocol eras on one stdio stream:
/// - **Modern** (2026-07-28): stateless; every request names its version in
///   `_meta`, `server/discover` describes the server, results carry
///   `resultType`.
/// - **Legacy** (2025-03-26 to 2025-11-25): an `initialize` handshake first.
///
/// Tool calls go to `call`, which blocks until the app answers; `run` moves
/// each call off the reading thread so several can be in flight.
public final class MCPSession: Sendable {
    public typealias Caller = @Sendable (AgentCall, _ progress: @escaping @Sendable (AgentProgress) -> Void) -> AgentToolResult

    public static let modernVersions = ["2026-07-28"]
    public static let legacyVersions = ["2025-11-25", "2025-06-18", "2025-03-26"]
    static let versionKey = "io.modelcontextprotocol/protocolVersion"

    let serverName: String
    let serverVersion: String
    let tools: [AgentTool]
    let call: Caller
    let write: @Sendable (JSONValue) -> Void
    let run: @Sendable (@escaping @Sendable () -> Void) -> Void
    private let legacyVersion = Mutex<String?>(nil)

    public init(
        serverVersion: String,
        tools: [AgentTool] = AgentToolCatalog.all,
        call: @escaping Caller,
        write: @escaping @Sendable (JSONValue) -> Void,
        run: @escaping @Sendable (@escaping @Sendable () -> Void) -> Void = { work in DispatchQueue.global(qos: .userInitiated).async(execute: work) }
    ) {
        self.serverName = "pankapture"
        self.serverVersion = serverVersion
        self.tools = tools
        self.call = call
        self.write = write
        self.run = run
    }

    /// The version a legacy client agreed on in `initialize`, if any.
    public var negotiatedLegacyVersion: String? { legacyVersion.withLock { $0 } }

    /// Handles one line from the client.
    public func receive(_ line: Data) {
        guard let message = try? JSONValue.parse(line) else {
            write(Self.error(id: .null, code: -32700, message: "Parse error"))
            return
        }
        guard message.objectValue != nil else {
            write(Self.error(id: .null, code: -32600, message: "Invalid request: send one JSON-RPC object per line"))
            return
        }
        // Responses (we send no requests) and notifications need no answer.
        guard let method = message["method"]?.stringValue, let id = message["id"] else { return }
        let params = message["params"] ?? [:]

        let requested = params["_meta"]?[Self.versionKey]?.stringValue
        if let requested, !Self.modernVersions.contains(requested) {
            write(Self.error(id: id, code: -32022, message: "Unsupported protocol version",
                             data: ["supported": .array(Self.modernVersions.map(JSONValue.string)), "requested": .string(requested)]))
            return
        }
        let isModern = requested != nil || method == "server/discover"

        switch method {
        case "server/discover":
            respond(id, modern: true, [
                "supportedVersions": .array(Self.modernVersions.map(JSONValue.string)),
                "capabilities": ["tools": [:]],
                "_meta": ["io.modelcontextprotocol/serverInfo": serverInfo],
                "instructions": .string(AgentToolCatalog.instructions),
                "ttlMs": 3_600_000,
                "cacheScope": "public",
            ])
        case "initialize":
            let offered = params["protocolVersion"]?.stringValue ?? ""
            let version = Self.legacyVersions.contains(offered) ? offered : Self.legacyVersions[0]
            legacyVersion.withLock { $0 = version }
            respond(id, modern: false, [
                "protocolVersion": .string(version),
                "capabilities": ["tools": ["listChanged": false]],
                "serverInfo": serverInfo,
                "instructions": .string(AgentToolCatalog.instructions),
            ])
        case "ping":
            respond(id, modern: isModern, [:])
        case "tools/list":
            respond(id, modern: isModern, ["tools": .array(tools.map(\.definition))])
        case "tools/call":
            callTool(id: id, params: params, modern: isModern)
        default:
            write(Self.error(id: id, code: -32601, message: "Method not found: \(method)"))
        }
    }

    private var serverInfo: JSONValue {
        ["name": .string(serverName), "title": "Pankapture", "version": .string(serverVersion)]
    }

    private func callTool(id: JSONValue, params: JSONValue, modern: Bool) {
        guard let name = params["name"]?.stringValue, let tool = tools.first(where: { $0.name == name }) else {
            write(Self.error(id: id, code: -32602, message: "Unknown tool: \(params["name"]?.stringValue ?? "(none)")"))
            return
        }
        let arguments: AgentArguments
        do {
            arguments = try AgentArguments.checked(params["arguments"] ?? [:], for: tool)
        } catch let error as AgentError {
            respond(id, modern: modern, Self.callResult(AgentToolResult(error: error)))
            return
        } catch {
            respond(id, modern: modern, Self.callResult(AgentToolResult(error: AgentError(.invalidArgument, error.localizedDescription))))
            return
        }

        let token = params["_meta"]?["progressToken"]
        let request = AgentCall(tool: name, arguments: arguments.json, wantsProgress: token != nil)
        let last = Mutex(-Double.infinity)
        let write = write
        let progress: @Sendable (AgentProgress) -> Void = { update in
            guard let token else { return }
            // Progress must increase from one notification to the next.
            let isNewer = last.withLock { last in
                guard update.progress > last else { return false }
                last = update.progress
                return true
            }
            guard isNewer else { return }
            var params: JSONValue = ["progressToken": token, "progress": .number(update.progress)]
            if let total = update.total { params = params.setting("total", to: .number(total)) }
            if let message = update.message { params = params.setting("message", to: .string(message)) }
            write(["jsonrpc": "2.0", "method": "notifications/progress", "params": params])
        }
        let call = call
        run { [self] in
            let result = call(request, progress)
            respond(id, modern: modern, Self.callResult(result))
        }
    }

    private func respond(_ id: JSONValue, modern: Bool, _ result: JSONValue) {
        let body = modern ? JSONValue.object([("resultType", "complete")] + (result.objectValue ?? [])) : result
        write(["jsonrpc": "2.0", "id": id, "result": body])
    }

    /// A `CallToolResult`: the summary (with the structured data as JSON text
    /// for clients that show only `content`), images, and the error flag.
    static func callResult(_ result: AgentToolResult) -> JSONValue {
        var text = result.summary
        if !result.isError, let structured = result.structured { text += "\n\n" + structured.serialized() }
        var content: [JSONValue] = [["type": "text", "text": .string(text)]]
        content += result.images.map { ["type": "image", "data": .string($0.data.base64EncodedString()), "mimeType": .string($0.mimeType)] }
        var value: JSONValue = ["content": .array(content)]
        if let structured = result.structured, structured.objectValue != nil {
            value = value.setting("structuredContent", to: structured)
        }
        return value.setting("isError", to: .bool(result.isError))
    }

    static func error(id: JSONValue, code: Int, message: String, data: JSONValue? = nil) -> JSONValue {
        var error: JSONValue = ["code": .number(Double(code)), "message": .string(message)]
        if let data { error = error.setting("data", to: data) }
        return ["jsonrpc": "2.0", "id": id, "error": error]
    }
}
