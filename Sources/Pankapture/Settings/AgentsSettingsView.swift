import AppCore
import AppKit
import DesignSystem
import SwiftUI

/// Settings ▸ Agents (PRD AG-2): turns agent tools on, adds Pankapture to
/// Claude Code in one click, and shows the setup for other MCP clients.
struct AgentsSettingsView: View {
    @AppStorage(PreferenceKey.agentToolsEnabled) private var isEnabled = false
    @State private var claudeCode = ClaudeCodeSetup()
    @State private var copied = false

    var body: some View {
        Form {
            Section {
                Toggle("Let agents edit recordings", isOn: $isEnabled)
            } footer: {
                Text("Claude Code and other MCP clients can find your recordings, look at them, and edit them in the video editor while you watch. Each change is one undo step, and the editor has a Stop button. Agents can save and export; nothing is uploaded without asking you.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Section("Claude Code") {
                HStack(alignment: .firstTextBaseline) {
                    VStack(alignment: .leading, spacing: PK.Spacing.xxs) {
                        Text(claudeCode.status.title)
                        if let detail = claudeCode.status.detail {
                            Text(detail)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .textSelection(.enabled)
                        }
                    }
                    Spacer()
                    if claudeCode.isWorking {
                        ProgressView().controlSize(.small)
                    } else if claudeCode.status != .added {
                        Button("Add to Claude Code") { claudeCode.add(helper: Self.helperPath) }
                            .disabled(claudeCode.status == .notInstalled)
                    }
                }
                LabeledContent("Editing recipes") {
                    Text("The Claude Code plugin in Pankapture's repository (agents) adds a skill with editing recipes, and this server for the app in Applications.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.trailing)
                }
            }

            Section {
                Text(Self.configuration)
                    .font(.system(.caption, design: .monospaced))
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                HStack {
                    Spacer()
                    Button(copied ? "Copied" : "Copy") {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(Self.configuration, forType: .string)
                        copied = true
                    }
                }
            } header: {
                Text("Other MCP Clients")
            } footer: {
                Text("Add this to the client's MCP configuration. The server runs on this Mac and talks only to Pankapture.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
        .task { await claudeCode.refresh() }
    }

    /// The MCP helper inside this app (`Contents/Helpers`), or beside the
    /// app's executable in a development build.
    static var helperPath: String {
        let bundled = Bundle.main.bundleURL.appendingPathComponent("Contents/Helpers/pankapture-mcp")
        if FileManager.default.isExecutableFile(atPath: bundled.path) { return bundled.path }
        let sibling = Bundle.main.executableURL?.deletingLastPathComponent().appendingPathComponent("pankapture-mcp")
        return sibling?.path ?? bundled.path
    }

    static var configuration: String {
        let path = helperPath.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"")
        return """
        {
          "mcpServers": {
            "pankapture": {
              "command": "\(path)"
            }
          }
        }
        """
    }
}

/// Whether Claude Code knows the Pankapture MCP server, and adding it with
/// `claude mcp add --scope user` (every project of this user).
@MainActor
@Observable
final class ClaudeCodeSetup {
    enum Status: Equatable {
        case checking
        case notInstalled
        case notAdded
        case added
        case failed(String)

        var title: String {
            switch self {
            case .checking: "Checking Claude Code…"
            case .notInstalled: "Claude Code isn't installed"
            case .notAdded: "Not added to Claude Code yet"
            case .added: "Added to Claude Code"
            case .failed: "Couldn't add it"
            }
        }

        var detail: String? {
            switch self {
            case .notInstalled: "Install Claude Code, then come back here."
            case .notAdded: "Adds the server for every project. Start a new Claude Code session to use it."
            case .added: "Start a new Claude Code session to use it, if one is open."
            case let .failed(message): message
            case .checking: nil
            }
        }
    }

    private(set) var status: Status = .checking
    private(set) var isWorking = false

    static let serverName = "pankapture"

    func refresh() async {
        guard let claude = await Self.findClaude() else {
            status = .notInstalled
            return
        }
        let result = await Self.run(claude, ["mcp", "get", Self.serverName])
        status = result.status == 0 ? .added : .notAdded
    }

    func add(helper: String) {
        isWorking = true
        Task {
            defer { isWorking = false }
            guard let claude = await Self.findClaude() else {
                status = .notInstalled
                return
            }
            let result = await Self.run(claude, ["mcp", "add", "--scope", "user", "--transport", "stdio", Self.serverName, "--", helper])
            if result.status == 0 {
                status = .added
                Log.app.info("Added the MCP server to Claude Code")
            } else {
                status = .failed(result.output.trimmingCharacters(in: .whitespacesAndNewlines))
            }
        }
    }

    /// The `claude` command: the usual install places, then the login
    /// shell's PATH (apps don't inherit the terminal's).
    private static func findClaude() async -> String? {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        let candidates = ["\(home)/.local/bin/claude", "\(home)/.claude/local/claude", "/opt/homebrew/bin/claude", "/usr/local/bin/claude"]
        if let found = candidates.first(where: { FileManager.default.isExecutableFile(atPath: $0) }) { return found }
        let result = await run("/bin/zsh", ["-lc", "command -v claude"])
        let path = result.output.trimmingCharacters(in: .whitespacesAndNewlines)
        return result.status == 0 && path.hasPrefix("/") ? path : nil
    }

    private static func run(_ executable: String, _ arguments: [String]) async -> (status: Int32, output: String) {
        await Task.detached(priority: .userInitiated) {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: executable)
            process.arguments = arguments
            let pipe = Pipe()
            process.standardOutput = pipe
            process.standardError = pipe
            do {
                try process.run()
            } catch {
                return (-1, error.localizedDescription)
            }
            let data = pipe.fileHandleForReading.readDataToEndOfFile()
            process.waitUntilExit()
            return (process.terminationStatus, String(decoding: data, as: UTF8.self))
        }.value
    }
}
