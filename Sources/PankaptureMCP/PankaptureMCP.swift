import AgentTools
import AppCore
import Foundation
import Synchronization

/// `pankapture-mcp`: Pankapture's MCP server (AG-1, ADR-52). An MCP client
/// starts it over stdio; it answers the protocol itself and forwards each
/// tool call to the running app over the local socket, opening the app in
/// the background when it isn't running.
///
/// Environment (for tests and development):
/// - `PANKAPTURE_AGENT_SOCKET`: the socket's path instead of the app's.
/// - `PANKAPTURE_MCP_NO_LAUNCH=1`: never open the app.
@main
enum PankaptureMCP {
    static let environment = ProcessInfo.processInfo.environment
    static let socketPath = environment["PANKAPTURE_AGENT_SOCKET"] ?? AgentSocket.path
    static let launchesApp = environment["PANKAPTURE_MCP_NO_LAUNCH"] == nil
    static let bundleIdentifier = "com.franklinperez.Pankapture"
    static let launchTimeout: TimeInterval = 10
    private static let outputLock = Mutex(())

    static func main() {
        let session = MCPSession(serverVersion: appVersion, call: forward, write: write)
        while let line = readLine(strippingNewline: true) {
            guard !line.allSatisfy(\.isWhitespace) else { continue }
            session.receive(Data(line.utf8))
        }
        // The client closed stdin: it's done with us.
        exit(0)
    }

    /// One JSON-RPC message per line on stdout (nothing else goes there).
    static func write(_ message: JSONValue) {
        var data = message.data()
        data.append(0x0A)
        outputLock.withLock { _ in FileHandle.standardOutput.write(data) }
    }

    static func log(_ text: String) {
        FileHandle.standardError.write(Data("pankapture-mcp: \(text)\n".utf8))
    }

    // MARK: Forwarding

    static func forward(_ call: AgentCall, progress: @escaping @Sendable (AgentProgress) -> Void) -> AgentToolResult {
        let connection: AgentConnection
        do {
            connection = try connectOrLaunch()
        } catch {
            return AgentToolResult(error: error as? AgentError ?? AgentError(.appUnavailable, error.localizedDescription))
        }
        defer { connection.close() }
        do {
            try connection.send(.call(call))
            while let message = try connection.receive() {
                switch message {
                case .progress(let update): progress(update)
                case .result(let result): return result
                case .call: continue
                }
            }
            return AgentToolResult(error: AgentError(.appUnavailable, "Pankapture quit before answering. Open it, then try again."))
        } catch {
            return AgentToolResult(error: error as? AgentError ?? AgentError(.failed, error.localizedDescription))
        }
    }

    static func connectOrLaunch() throws -> AgentConnection {
        if let connection = try? AgentConnection.connect(path: socketPath) { return connection }
        guard launchesApp else {
            throw AgentError(.appUnavailable, "Pankapture isn't running. Open it, then try again.")
        }
        launchApp()
        let deadline = Date().addingTimeInterval(launchTimeout)
        while Date() < deadline {
            Thread.sleep(forTimeInterval: 0.2)
            if let connection = try? AgentConnection.connect(path: socketPath) { return connection }
        }
        throw AgentError(.appUnavailable, "Pankapture didn't start within \(Int(launchTimeout)) seconds. Open it, then try again.")
    }

    /// Opens the app this helper ships in (so a development build talks to
    /// itself), in the background, without taking focus.
    static func launchApp() {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/open")
        if let app = enclosingApp {
            process.arguments = ["-g", app.path]
        } else {
            process.arguments = ["-g", "-b", bundleIdentifier]
        }
        do {
            try process.run()
            process.waitUntilExit()
        } catch {
            log("couldn't open Pankapture: \(error.localizedDescription)")
        }
    }

    /// `…/Pankapture.app` when this runs from `Contents/Helpers`.
    static var enclosingApp: URL? {
        guard let executable = Bundle.main.executableURL?.resolvingSymlinksInPath() else { return nil }
        let app = executable.deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        return app.pathExtension == "app" ? app : nil
    }

    static var appVersion: String {
        guard let app = enclosingApp,
              let info = NSDictionary(contentsOf: app.appendingPathComponent("Contents/Info.plist")),
              let version = info["CFBundleShortVersionString"] as? String else { return "development" }
        return version
    }
}
