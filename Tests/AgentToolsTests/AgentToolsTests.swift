import AppCore
import Foundation
import Synchronization
import Testing
@testable import AgentTools

@Suite("Agent tool catalog and inputs")
struct AgentToolCatalogTests {
    @Test func toolsAreUniqueAndWellFormed() throws {
        let names = AgentToolCatalog.all.map(\.name)
        #expect(Set(names).count == names.count)
        for tool in AgentToolCatalog.all {
            #expect(tool.inputSchema["type"]?.stringValue == "object", "\(tool.name)")
            #expect(tool.inputSchema["additionalProperties"] == .bool(false), "\(tool.name)")
            #expect(!tool.description.isEmpty)
            // Every tool but the finder works on one recording.
            #expect(tool.needsRecording == (tool.name != "list_recordings"), "\(tool.name)")
            let definition = try JSONValue.parse(tool.definition.data())
            #expect(definition["name"]?.stringValue == tool.name)
        }
    }

    private func check(_ tool: String, _ arguments: JSONValue) throws -> AgentArguments {
        try AgentArguments.checked(arguments, for: #require(AgentToolCatalog.tool(named: tool)))
    }

    private func refusal(_ tool: String, _ arguments: JSONValue) -> AgentError? {
        do {
            _ = try check(tool, arguments)
            return nil
        } catch {
            return error as? AgentError
        }
    }

    @Test func goodInputPasses() throws {
        let arguments = try check("add_zoom", ["id": "abc", "range": ["start": 1, "end": 2.5], "mode": "manual",
                                               "center": ["x": 0.5, "y": 0.25], "scale": 2])
        #expect(try arguments.range("range")?.end == 2.5)
        #expect(arguments.point("center") == CGPoint(x: 0.5, y: 0.25))
        #expect(arguments.string("mode") == "manual")
    }

    @Test func refusalsNameTheField() {
        #expect(refusal("add_zoom", ["range": ["start": 1, "end": 2]])?.message == "id: is required.")
        #expect(refusal("add_zoom", ["id": "a", "range": ["start": 1]])?.message == "range.end: is required.")
        #expect(refusal("add_zoom", ["id": "a", "range": ["start": 1, "end": 2], "zoom": 3])?.message.hasPrefix("zoom: isn't an option here") == true)
        #expect(refusal("add_zoom", ["id": "a", "range": ["start": 1, "end": 2], "mode": "follow"])?.message == "mode: “follow” isn't one of auto, manual.")
        let tooBig = refusal("set_speed", ["id": "a", "range": ["start": 1, "end": 2], "rate": 12])
        #expect(tooBig?.code == .outOfRange)
        #expect(tooBig?.message == "rate: 12 is above the maximum, 8.")
        #expect(refusal("undo", ["id": "a", "steps": 1.5])?.message == "steps: must be a whole number.")
        #expect(refusal("cut", ["id": "a", "word_ranges": [["from_word": 1]]])?.message == "word_ranges[0].to_word: is required.")
        #expect(refusal("set_captions", ["id": "a", "enabled": "yes"])?.message == "enabled: must be true or false.")
    }

    @Test func rangesMustRunForward() throws {
        let arguments = try check("restore", ["id": "a", "range": ["start": 5, "end": 3]])
        #expect(throws: AgentError.self) { try arguments.range("range") }
    }

    @Test func colorsAreHex() throws {
        let arguments = try check("set_background", ["id": "a", "fill": ["kind": "color", "color": "#FF8000"]])
        let fill = try #require(arguments.object("fill"))
        let color = try #require(try fill.color("color"))
        #expect(color.red == 1 && abs(color.green - 128.0 / 255) < 1e-9 && color.blue == 0)
    }

    @Test func messagesSurviveTheWire() throws {
        let messages: [AgentMessage] = [
            .call(AgentCall(tool: "get_frame", arguments: ["id": "x", "time": 3.5], wantsProgress: true)),
            .progress(AgentProgress(progress: 0.5, total: 1, message: "Exporting")),
            .result(AgentToolResult("Frame at 0:03", structured: ["time": 3.5], images: [AgentImage(png: Data([1, 2, 3]))])),
            .result(AgentToolResult(error: AgentError(.stopped, "Stopped in the editor."))),
        ]
        for message in messages {
            #expect(try AgentMessage(json: JSONValue.parse(message.json.data())) == message)
        }
    }

    @Test func timesReadLikeTheEditor() {
        #expect(298.4.clockText == "4:58")
        #expect(3723.0.clockText == "1:02:03")
        #expect(12.34567.agentText == "12.346")
        #expect(4.0.agentText == "4")
    }

    /// An agent can send any number; formatting or converting it must not trap.
    @Test func hugeNumbersDontCrash() {
        #expect(1e30.agentText == "1e+30")
        #expect((-1e300).agentText == "-1e+300")
        #expect(!1e30.clockText.isEmpty)
        #expect(1e30.clampedInt == .max)
        #expect((-1e30).clampedInt == .min)
        #expect((-3.7).clampedInt == -3)
    }
}

@Suite("MCP session")
struct MCPSessionTests {
    /// The lines a session wrote.
    private final class Lines: Sendable {
        private let lines = Mutex<[JSONValue]>([])

        func append(_ line: JSONValue) { lines.withLock { $0.append(line) } }

        func take() -> [JSONValue] {
            lines.withLock { lines in
                defer { lines.removeAll() }
                return lines
            }
        }
    }

    /// A session whose tool calls answer at once, with the lines it wrote.
    private final class Harness: Sendable {
        let output = Lines()
        let session: MCPSession

        init(result: AgentToolResult = AgentToolResult("Done", structured: ["ok": true])) {
            let output = output
            session = MCPSession(
                serverVersion: "1.0",
                call: { call, progress in
                    progress(AgentProgress(progress: 0.5, total: 1, message: "Halfway"))
                    progress(AgentProgress(progress: 0.25, total: 1)) // not newer: dropped
                    var answer = result
                    if call.tool == "get_frame" { answer.images = [AgentImage(png: Data([9]))] }
                    return answer
                },
                write: { message in output.append(message) },
                run: { $0() }
            )
        }

        func send(_ message: JSONValue) -> [JSONValue] {
            _ = output.take()
            session.receive(message.data())
            return output.take()
        }
    }

    private let modernMeta: JSONValue = ["io.modelcontextprotocol/protocolVersion": "2026-07-28"]

    @Test func modernDiscovery() throws {
        let harness = Harness()
        let reply = try #require(harness.send(["jsonrpc": "2.0", "id": "d1", "method": "server/discover", "params": ["_meta": modernMeta]]).first)
        #expect(reply["id"] == "d1")
        #expect(reply["result"]?["resultType"] == "complete")
        #expect(reply["result"]?["supportedVersions"] == ["2026-07-28"])
        #expect(reply["result"]?["capabilities"]?["tools"] != nil)
        #expect(reply["result"]?["_meta"]?["io.modelcontextprotocol/serverInfo"]?["name"] == "pankapture")
    }

    @Test func unknownVersionsAreRefusedWithTheSupportedList() throws {
        let harness = Harness()
        let meta: JSONValue = ["io.modelcontextprotocol/protocolVersion": "1900-01-01"]
        let reply = try #require(harness.send(["jsonrpc": "2.0", "id": 7, "method": "tools/list", "params": ["_meta": meta]]).first)
        #expect(reply["error"]?["code"] == -32022)
        #expect(reply["error"]?["data"]?["supported"] == ["2026-07-28"])
        #expect(reply["error"]?["data"]?["requested"] == "1900-01-01")
    }

    @Test func legacyHandshake() throws {
        let harness = Harness()
        let reply = try #require(harness.send(["jsonrpc": "2.0", "id": 1, "method": "initialize",
                                               "params": ["protocolVersion": "2025-06-18", "capabilities": [:], "clientInfo": ["name": "test", "version": "1"]]]).first)
        #expect(reply["result"]?["protocolVersion"] == "2025-06-18")
        #expect(reply["result"]?["serverInfo"]?["name"] == "pankapture")
        #expect(reply["result"]?["resultType"] == nil)
        #expect(harness.session.negotiatedLegacyVersion == "2025-06-18")
        // A version it doesn't know gets the newest legacy one.
        let other = try #require(harness.send(["jsonrpc": "2.0", "id": 2, "method": "initialize", "params": ["protocolVersion": "2024-11-05"]]).first)
        #expect(other["result"]?["protocolVersion"] == "2025-11-25")
        // Notifications get no answer.
        #expect(harness.send(["jsonrpc": "2.0", "method": "notifications/initialized"]).isEmpty)
    }

    @Test func listsEveryTool() throws {
        let harness = Harness()
        let reply = try #require(harness.send(["jsonrpc": "2.0", "id": 3, "method": "tools/list"]).first)
        #expect(reply["result"]?["tools"]?.arrayValue?.count == AgentToolCatalog.all.count)
        #expect(reply["result"]?["resultType"] == nil)
        let modern = try #require(harness.send(["jsonrpc": "2.0", "id": 4, "method": "tools/list", "params": ["_meta": modernMeta]]).first)
        #expect(modern["result"]?["resultType"] == "complete")
    }

    @Test func callsReportProgressThenTheResult() throws {
        let harness = Harness()
        let meta = modernMeta.setting("progressToken", to: "p1")
        let lines = harness.send(["jsonrpc": "2.0", "id": 5, "method": "tools/call",
                                  "params": ["name": "get_frame", "arguments": ["id": "a", "time": 1], "_meta": meta]])
        #expect(lines.count == 2)
        #expect(lines[0]["method"] == "notifications/progress")
        #expect(lines[0]["params"]?["progressToken"] == "p1")
        #expect(lines[0]["params"]?["message"] == "Halfway")
        let result = try #require(lines[1]["result"])
        #expect(result["resultType"] == "complete")
        #expect(result["isError"] == false)
        #expect(result["structuredContent"]?["ok"] == true)
        let content = try #require(result["content"]?.arrayValue)
        #expect(content[0]["text"]?.stringValue?.hasPrefix("Done\n\n{\"ok\":true}") == true)
        #expect(content[1]["type"] == "image" && content[1]["mimeType"] == "image/png")
    }

    @Test func badInputIsAToolError() throws {
        let harness = Harness()
        let reply = try #require(harness.send(["jsonrpc": "2.0", "id": 6, "method": "tools/call",
                                               "params": ["name": "set_speed", "arguments": ["id": "a", "range": ["start": 0, "end": 1], "rate": 20]]]).first)
        #expect(reply["result"]?["isError"] == true)
        #expect(reply["result"]?["structuredContent"]?["error"] == "out_of_range")
        // An unknown tool is a protocol error.
        let unknown = try #require(harness.send(["jsonrpc": "2.0", "id": 8, "method": "tools/call", "params": ["name": "explode"]]).first)
        #expect(unknown["error"]?["code"] == -32602)
    }

    @Test func malformedInput() throws {
        let harness = Harness()
        harness.session.receive(Data("{not json".utf8))
        #expect(harness.output.take().first?["error"]?["code"] == -32700)
        let unknown = try #require(harness.send(["jsonrpc": "2.0", "id": 9, "method": "resources/list"]).first)
        #expect(unknown["error"]?["code"] == -32601)
    }
}

@Suite("Agent socket", .serialized)
struct AgentSocketTests {
    /// A short socket path (Unix socket paths are limited to 104 bytes).
    private func socketPath() -> String {
        "/tmp/pk-\(UUID().uuidString.prefix(8))/agent.sock"
    }

    /// A stand-in for the app: answers every call with its tool's name.
    private func fakeApp(at path: String) throws -> AgentSocketServer {
        let server = AgentSocketServer(path: path) { connection in
            defer { connection.close() }
            guard case .call(let call)? = try? connection.receive() else { return }
            try? connection.send(.progress(AgentProgress(progress: 1, total: 2, message: "Working")))
            try? connection.send(.result(AgentToolResult("Ran \(call.tool)", structured: ["arguments": call.arguments])))
        }
        try server.start()
        return server
    }

    @Test func callsCrossTheSocket() throws {
        let path = socketPath()
        let server = try fakeApp(at: path)
        defer { server.stop() }
        var attributes = try FileManager.default.attributesOfItem(atPath: (path as NSString).deletingLastPathComponent)
        #expect((attributes[.posixPermissions] as? Int) == 0o700)
        attributes = try FileManager.default.attributesOfItem(atPath: path)
        #expect((attributes[.posixPermissions] as? Int) == 0o600)

        let connection = try AgentConnection.connect(path: path)
        defer { connection.close() }
        try connection.send(.call(AgentCall(tool: "get_recording", arguments: ["id": "x"])))
        #expect(try connection.receive() == .progress(AgentProgress(progress: 1, total: 2, message: "Working")))
        guard case .result(let result)? = try connection.receive() else {
            Issue.record("no result")
            return
        }
        #expect(result.summary == "Ran get_recording")
        #expect(try connection.receive() == nil)
    }

    @Test func nothingListensAfterStop() throws {
        let path = socketPath()
        let server = try fakeApp(at: path)
        server.stop()
        #expect(!FileManager.default.fileExists(atPath: path))
        #expect(throws: AgentError.self) { try AgentConnection.connect(path: path) }
    }

    // MARK: The helper, as a client runs it

    /// The built `pankapture-mcp`, if this build has one.
    private var helper: URL? {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let url = root.appendingPathComponent(".build/debug/pankapture-mcp")
        return FileManager.default.isExecutableFile(atPath: url.path) ? url : nil
    }

    private func runHelper(_ helper: URL, socket: String, lines: [JSONValue], expecting count: Int) throws -> [JSONValue] {
        let process = Process()
        process.executableURL = helper
        process.environment = ["PANKAPTURE_AGENT_SOCKET": socket, "PANKAPTURE_MCP_NO_LAUNCH": "1"]
        let input = Pipe(), output = Pipe()
        process.standardInput = input
        process.standardOutput = output
        try process.run()
        for line in lines { input.fileHandleForWriting.write(line.data() + Data([0x0A])) }

        var buffer = Data()
        var replies: [JSONValue] = []
        let deadline = Date().addingTimeInterval(10)
        while replies.count < count, Date() < deadline {
            let chunk = output.fileHandleForReading.availableData
            if chunk.isEmpty { break }
            buffer.append(chunk)
            while let newline = buffer.firstIndex(of: 0x0A) {
                replies.append(try JSONValue.parse(buffer[buffer.startIndex..<newline]))
                buffer.removeSubrange(buffer.startIndex...newline)
            }
        }
        input.fileHandleForWriting.closeFile()
        process.waitUntilExit()
        return replies
    }

    @Test func helperSpeaksMCPAndForwardsCalls() throws {
        guard let helper else { return }
        let path = socketPath()
        let server = try fakeApp(at: path)
        defer { server.stop() }
        let replies = try runHelper(helper, socket: path, lines: [
            ["jsonrpc": "2.0", "id": 1, "method": "initialize", "params": ["protocolVersion": "2025-11-25", "capabilities": [:], "clientInfo": ["name": "test", "version": "1"]]],
            ["jsonrpc": "2.0", "method": "notifications/initialized"],
            ["jsonrpc": "2.0", "id": 2, "method": "tools/list"],
            ["jsonrpc": "2.0", "id": 3, "method": "tools/call", "params": ["name": "get_recording", "arguments": ["id": "abc"]]],
        ], expecting: 3)
        let byID = Dictionary(replies.compactMap { reply in reply["id"]?.numberValue.map { (Int($0), reply) } }, uniquingKeysWith: { a, _ in a })
        #expect(byID[1]?["result"]?["protocolVersion"] == "2025-11-25")
        #expect(byID[2]?["result"]?["tools"]?.arrayValue?.count == AgentToolCatalog.all.count)
        #expect(byID[3]?["result"]?["structuredContent"]?["arguments"]?["id"] == "abc")
        #expect(byID[3]?["result"]?["isError"] == false)
    }

    @Test func helperSaysWhenTheAppIsntRunning() throws {
        guard let helper else { return }
        let replies = try runHelper(helper, socket: socketPath(), lines: [
            ["jsonrpc": "2.0", "id": 1, "method": "tools/call",
             "params": ["name": "get_recording", "arguments": ["id": "abc"], "_meta": ["io.modelcontextprotocol/protocolVersion": "2026-07-28"]]],
        ], expecting: 1)
        let result = try #require(replies.first?["result"])
        #expect(result["isError"] == true)
        #expect(result["structuredContent"]?["error"] == "app_unavailable")
    }
}
