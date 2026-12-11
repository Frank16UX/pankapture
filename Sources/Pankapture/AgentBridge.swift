import AgentTools
import AppCore
import Foundation
import Library
import Synchronization
import Transcription
import UniformTypeIdentifiers
import VideoEditor

/// The app's end of agent tools (PRD §5.15, ADR-52). Listens on the local
/// socket from launch, so `pankapture-mcp` gets a clear `not_enabled` while
/// Settings ▸ Agents is off rather than a timeout; finds recordings in the
/// capture history; and hands editor calls to the video editor.
@MainActor
final class AgentBridge {
    private unowned let coordinator: CaptureCoordinator
    private var server: AgentSocketServer?

    init(coordinator: CaptureCoordinator) {
        self.coordinator = coordinator
    }

    func start() {
        guard server == nil else { return }
        let server = AgentSocketServer { [weak self] connection in
            Self.serve(connection) { call, progress in
                guard let self else { return AgentToolResult(error: AgentError(.appUnavailable, "Pankapture is quitting.")) }
                return await self.perform(call, progress: progress)
            }
        }
        do {
            try server.start()
            self.server = server
            Log.app.info("Agent socket listening")
        } catch {
            Log.app.error("Agent socket failed: \(error.localizedDescription, privacy: .public)")
        }
    }

    func stop() {
        server?.stop()
        server = nil
    }

    // MARK: Calls

    func perform(_ call: AgentCall, progress: @escaping @Sendable (AgentProgress) -> Void) async -> AgentToolResult {
        guard UserDefaults.standard.bool(forKey: PreferenceKey.agentToolsEnabled) else {
            return AgentToolResult(error: AgentError(.notEnabled,
                "Agent tools are off. The person can turn them on in Pankapture ▸ Settings ▸ Agents."))
        }
        guard let tool = AgentToolCatalog.tool(named: call.tool) else {
            return AgentToolResult(error: AgentError(.unsupported, "\(call.tool) isn't a Pankapture tool."))
        }
        if tool.name == "list_recordings" {
            do {
                return try await listRecordings(AgentArguments.checked(call.arguments, for: tool))
            } catch {
                return AgentToolResult(error: error as? AgentError ?? AgentError(.failed, error.localizedDescription))
            }
        }
        guard let id = call.arguments["id"]?.stringValue else {
            return AgentToolResult(error: AgentError.invalid("id", "is required: a recording ID from list_recordings, or a video's absolute path."))
        }
        let url: URL
        do {
            url = try await recordingURL(for: id)
        } catch {
            return AgentToolResult(error: error as? AgentError ?? AgentError(.failed, error.localizedDescription))
        }
        return await coordinator.videoEditor.performAgentCall(call, recording: url, progress: progress)
    }

    /// A recording ID from the capture history, or an absolute path of a
    /// video on this Mac.
    func recordingURL(for id: String) async throws -> URL {
        if id.hasPrefix("/") {
            let url = URL(fileURLWithPath: id).standardizedFileURL
            guard FileManager.default.fileExists(atPath: url.path) else { throw AgentError(.notFound, "id: no file is at \(id).") }
            guard UTType(filenameExtension: url.pathExtension)?.conforms(to: .movie) == true else {
                throw AgentError.invalid("id", "\(url.lastPathComponent) isn't a video.")
            }
            return url
        }
        guard let uuid = UUID(uuidString: id) else {
            throw AgentError.invalid("id", "use a recording ID from list_recordings, or a video's absolute path.")
        }
        guard let library = coordinator.library else {
            throw AgentError(.notFound, "id: the capture history is off, so IDs can't be looked up. Use the video's absolute path.")
        }
        guard let item = await library.item(id: uuid), item.kind == .recording else {
            throw AgentError(.notFound, "id: no recording has that ID. list_recordings finds them.")
        }
        guard let url = item.exportURL, !item.isExportMissing else {
            throw AgentError(.notFound, "id: “\(item.displayName)” has no video file any more.")
        }
        return url
    }

    /// `list_recordings`: the capture history's recordings, newest first,
    /// matched by name or recognized text, and by transcript text.
    func listRecordings(_ arguments: AgentArguments) async throws -> AgentToolResult {
        guard let library = coordinator.library else {
            throw AgentError(.unsupported, "The capture history is off (Settings ▸ History), so recordings can't be listed. Pass a video's absolute path as id.")
        }
        let limit = arguments.integer("limit") ?? 20
        var query = LibraryQuery(kind: .recording)
        if let since = arguments.string("since") {
            guard let date = Self.date(since) else { throw AgentError.invalid("since", "use an ISO 8601 date, like 2026-12-01.") }
            query.dateRange = date..<Date.distantFuture
        }
        query.tag = arguments.string("tag")
        if let name = arguments.string("folder") {
            let folders = await library.folders()
            guard let folder = folders.first(where: { $0.name.localizedCaseInsensitiveCompare(name) == .orderedSame }) else {
                let names = folders.map(\.name).joined(separator: ", ")
                throw AgentError(.notFound, "folder: no folder is named “\(name)”." + (names.isEmpty ? "" : " Folders: \(names)."))
            }
            query.folderID = folder.id
        }
        let text = arguments.string("query")?.trimmingCharacters(in: .whitespaces) ?? ""
        var found: [CaptureSnapshot]
        if text.isEmpty {
            query.limit = limit
            found = await library.search(query)
        } else {
            var byName = query
            byName.text = text
            byName.limit = limit
            found = await library.search(byName)
            if found.count < limit {
                // Then what was said: transcripts cached by auto-edit or get_transcript.
                var recent = query
                recent.limit = 300
                let candidates = await library.search(recent).filter { item in !found.contains { $0.id == item.id } }
                let said = await Self.withTranscript(containing: text, in: candidates)
                found += said.prefix(limit - found.count)
            }
        }
        let formatter = ISO8601DateFormatter()
        let items: [JSONValue] = found.map { item in
            var json: JSONValue = [
                "id": .string(item.id.uuidString),
                "name": .string(item.displayName),
                "created": .string(formatter.string(from: item.createdAt)),
                "duration": .number(((item.duration ?? 0) * 1000).rounded() / 1000),
                "width": .number(item.pixelSize.width),
                "height": .number(item.pixelSize.height),
                "tags": .array(item.tags.map(JSONValue.string)),
                "available": .bool(!item.isUnavailable),
            ]
            if let url = item.exportURL { json = json.setting("path", to: .string(url.path)) }
            return json
        }
        let summary = items.isEmpty
            ? "No recordings match."
            : "\(items.count) recording\(items.count == 1 ? "" : "s"), newest first."
        return AgentToolResult(summary, structured: ["recordings": .array(items)])
    }

    /// The candidates whose cached transcript (any language) says `text`.
    private nonisolated static func withTranscript(containing text: String, in candidates: [CaptureSnapshot]) async -> [CaptureSnapshot] {
        await Task.detached(priority: .userInitiated) {
            candidates.filter { item in
                guard let url = item.exportURL else { return false }
                let source = AppPaths.editableRecording(for: url)
                return TranscriptLanguage.allCases.contains { language in
                    guard let transcript = TranscriptStore.load(for: source, language: language) else { return false }
                    return transcript.words.map(\.text).joined(separator: " ").localizedCaseInsensitiveContains(text)
                }
            }
        }.value
    }

    private static func date(_ text: String) -> Date? {
        let full = ISO8601DateFormatter()
        if let date = full.date(from: text) { return date }
        let day = ISO8601DateFormatter()
        day.formatOptions = [.withFullDate]
        day.timeZone = .current
        return day.date(from: text)
    }

    // MARK: Socket (off the main actor)

    /// One connection: one call in, progress while it runs, one result out.
    /// Runs on the socket's thread, waiting for the main actor's answer.
    private nonisolated static func serve(
        _ connection: AgentConnection,
        perform: @escaping @MainActor @Sendable (AgentCall, @escaping @Sendable (AgentProgress) -> Void) async -> AgentToolResult
    ) {
        defer { connection.close() }
        guard case let .call(call)? = try? connection.receive() else { return }
        let sender = FrameSender(connection)
        let answer = Answer()
        Task { @MainActor in
            let result = await perform(call) { progress in
                if call.wantsProgress { sender.send(.progress(progress)) }
            }
            answer.set(result)
        }
        sender.send(.result(answer.wait()))
    }
}

/// Sends frames one at a time: progress comes from any thread.
private final class FrameSender: Sendable {
    private let connection: AgentConnection
    private let lock = Mutex(())

    init(_ connection: AgentConnection) {
        self.connection = connection
    }

    func send(_ message: AgentMessage) {
        lock.withLock { _ in try? connection.send(message) }
    }
}

/// The main actor's result, handed to the socket thread that waits for it.
private final class Answer: Sendable {
    private let result = Mutex<AgentToolResult?>(nil)
    private let ready = DispatchSemaphore(value: 0)

    func set(_ value: AgentToolResult) {
        result.withLock { $0 = value }
        ready.signal()
    }

    func wait() -> AgentToolResult {
        ready.wait()
        return result.withLock { $0 } ?? AgentToolResult(error: AgentError(.failed, "No answer."))
    }
}
