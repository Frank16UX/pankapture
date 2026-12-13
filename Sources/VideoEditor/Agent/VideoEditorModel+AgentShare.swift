import AgentTools
import AppCore
import AppKit
import Foundation
import Sharing

/// What an agent asks to do with the shared video, shown in the editor
/// with the answer going back to the waiting tool (PRD AG-6).
struct AgentShareRequest: Identifiable {
    let id = UUID()
    let title: String
    let message: String
    let confirm: String
    let answer: CheckedContinuation<Bool, Never>
}

/// Agent tools for sharing (PRD AG-6, AG-8): share, change who can watch,
/// and read comments.
extension VideoEditorModel {
    func agentShare(_ a: AgentArguments) async throws -> AgentToolResult {
        guard media != nil else { throw AgentError(.failed, "The recording isn't loaded.") }
        guard shareCenter.isConnected, let site = shareCenter.siteName else {
            throw AgentError(.failed, "No sharing site is connected. The person connects one in Settings ▸ Sharing.")
        }
        guard !isSharing else { throw AgentError(.busy, "This recording is already being shared.") }
        var settings = shareSettingsDraft()
        if let title = a.string("title")?.trimmingCharacters(in: .whitespacesAndNewlines), !title.isEmpty { settings.title = title }
        if let summary = a.string("summary") { settings.summary = summary }
        if let access = a.string("access") { settings.access = access == "invited" ? .invited : .link }
        if let download = a.bool("allow_download") { settings.allowDownload = download }
        if let comments = a.bool("allow_comments") { settings.allowComments = comments }
        if let highest = a.string("highest") { settings.highest = Int(highest.dropLast()) ?? settings.highest }
        let invitees = (a.array("invitees") ?? []).compactMap { value -> String? in
            if case .string(let name) = value { return name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : name }
            return nil
        }
        if !invitees.isEmpty { settings.access = .invited }

        let isUpdate = shareRecord != nil
        let who = settings.access == .link ? "anyone with the link" : "only people you invite"
        var allowed = [settings.allowComments ? "comments on" : "comments off", settings.allowDownload ? "download on" : "download off"]
        if shareRecord?.hasPassword == true { allowed.append("password kept") }
        let approved = await askToShare(
            title: isUpdate ? "Update “\(settings.title)” on \(site)?" : "Share “\(settings.title)” on \(site)?",
            message: (isUpdate
                ? "An agent asks to replace the shared video at \(shareRecord?.url.absoluteString ?? site) with this edit. "
                : "An agent asks to upload this edit to your site. ")
                + "It can be watched by \(who)\(invitees.isEmpty ? "" : " (personal links for \(invitees.joined(separator: ", ")))"); "
                + "\(allowed.joined(separator: ", ")). Up to \(settings.highest)p.",
            confirm: isUpdate ? "Update" : "Share"
        )
        guard approved else { throw AgentError(.declined, "The person chose not to share it.") }

        let link = await withCheckedContinuation { (continuation: CheckedContinuation<URL?, Never>) in
            let once = OnceBox(continuation)
            shareOnline(settings) { url in once.resume(url) }
            // Failing before the site knows the video also answers.
            Task { [weak self] in
                while let self, self.isSharing, !once.isDone { try? await Task.sleep(for: .milliseconds(200)) }
                once.resume(nil)
            }
        }
        guard let link else {
            if case .failed(let message) = shareJob?.phase { throw AgentError(.failed, message) }
            throw AgentError(.failed, "Sharing didn't start.")
        }
        // Personal links for the people named (they were in the question).
        var invites: [JSONValue] = []
        for name in invitees {
            do {
                let invite = try await shareCenter.createInvite(recording: sourceURL, name: name)
                invites.append(.object([("name", .string(invite.name)), ("url", .string(invite.url))]))
            } catch {
                invites.append(.object([("name", .string(name)), ("error", .string(error.localizedDescription))]))
            }
        }
        var fields: [(key: String, value: JSONValue)] = [("url", .string(link.absoluteString)), ("status", .string(shareStatus))]
        if !invites.isEmpty { fields.append(("invites", .array(invites))) }
        return AgentToolResult(
            "\(isUpdate ? "Updating" : "Sharing") at \(link.absoluteString) (copied). The versions are uploading; the page plays once 1080p is up."
                + (invites.isEmpty ? "" : " \(invites.count) personal link\(invites.count == 1 ? "" : "s") made; send them yourself or give them to the person."),
            structured: .object(fields)
        )
    }

    func agentUpdateShare(_ a: AgentArguments) async throws -> AgentToolResult {
        guard let record = shareRecord else { throw AgentError(.notFound, "This recording isn't shared yet; use share.") }
        var patch = VideoPatch()
        if let title = a.string("title")?.trimmingCharacters(in: .whitespacesAndNewlines), !title.isEmpty { patch.title = title }
        if let summary = a.string("summary") { patch.summary = summary }
        if let access = a.string("access") { patch.access = access == "invited" ? .invited : .link }
        if let download = a.bool("allow_download") { patch.allowDownload = download }
        if let comments = a.bool("allow_comments") { patch.allowComments = comments }
        if a.bool("remove_password") == true { patch.password = .some(nil) }
        if let days = a.integer("expires_in_days") {
            patch.expiresAt = .some(days == 0 ? nil : Date.now.addingTimeInterval(Double(days) * 24 * 3600))
        }
        guard !patch.isEmpty else { throw AgentError.invalid("arguments", "give at least one thing to change.") }

        // Who can watch changes only with the person's yes.
        let changesAccess = patch.access != nil || patch.password != nil || patch.expiresAt != nil || patch.allowDownload != nil
            || patch.allowComments != nil
        if changesAccess {
            var changes: [String] = []
            if let access = patch.access { changes.append(access == .link ? "anyone with the link can watch" : "only invited people can watch") }
            if patch.password != nil { changes.append("the password is removed") }
            if let expiry = patch.expiresAt { changes.append(expiry.map { "the link expires \($0.formatted(date: .abbreviated, time: .omitted))" } ?? "the link never expires") }
            if let download = patch.allowDownload { changes.append(download ? "download on" : "download off") }
            if let comments = patch.allowComments { changes.append(comments ? "comments on" : "comments off") }
            let approved = await askToShare(title: "Change who can watch “\(record.title)”?",
                                            message: "An agent asks to change the shared video at \(record.url.absoluteString): \(changes.joined(separator: "; ")).",
                                            confirm: "Change")
            guard approved else { throw AgentError(.declined, "The person chose not to change it.") }
        }
        do {
            try await shareCenter.updateAccess(recording: sourceURL, patch)
        } catch {
            throw AgentError(.failed, error.localizedDescription)
        }
        return AgentToolResult("Updated \(record.url.absoluteString).", structured: shareJSON())
    }

    func agentComments(_ a: AgentArguments) async throws -> AgentToolResult {
        guard let record = shareRecord else { throw AgentError(.notFound, "This recording isn't shared.") }
        let since = try a.string("since").map { text -> Date in
            guard let date = try? Date(text, strategy: .iso8601) else { throw AgentError.invalid("since", "use an ISO 8601 time, like 2026-12-11T18:00:00Z.") }
            return date
        }
        var comments: [SharedComment]
        do {
            comments = try await shareCenter.comments(recording: sourceURL)
        } catch {
            throw AgentError(.failed, error.localizedDescription)
        }
        if let since { comments = comments.filter { $0.createdAt > since } }
        let current = record.version
        let list: [JSONValue] = comments.map { comment in
            var entry: [(key: String, value: JSONValue)] = [
                ("id", .string(comment.id)), ("time", .number(comment.time)), ("author", .string(comment.authorName)),
                ("body", .string(comment.body)), ("is_owner", .bool(comment.isOwner)), ("version", .number(Double(comment.version))),
                ("created_at", .string(comment.createdAt.formatted(.iso8601))),
            ]
            if let parent = comment.parentId { entry.append(("reply_to", .string(parent))) }
            if let current, comment.version < current { entry.append(("earlier_version", .bool(true))) }
            return .object(entry)
        }
        let json = JSONValue.object(shareFields() + [("comments", .array(list))])
        let viewers = comments.filter { !$0.isOwner }.count
        return AgentToolResult("\(comments.count) comment\(comments.count == 1 ? "" : "s") (\(viewers) from viewers) on \(record.url.absoluteString).",
                               structured: json)
    }

    // MARK: Helpers

    var shareStatus: String {
        guard let job = shareJob else { return shareRecord?.version == nil ? "not_uploaded" : "ready" }
        return switch job.phase {
        case .starting, .encoding: "encoding"
        case .uploading: job.isPlayable ? "playable_uploading" : "uploading"
        case .finished: "ready"
        case .failed: "failed"
        }
    }

    func shareJSON() -> JSONValue { .object(shareFields()) }

    private func shareFields() -> [(key: String, value: JSONValue)] {
        guard let record = shareRecord else { return [("shared", .bool(false))] }
        var fields: [(key: String, value: JSONValue)] = [
            ("shared", .bool(true)), ("url", .string(record.url.absoluteString)), ("title", .string(record.title)),
            ("access", .string(record.access.rawValue)), ("has_password", .bool(record.hasPassword)),
            ("allow_download", .bool(record.allowDownload)), ("allow_comments", .bool(record.allowComments)),
            ("status", .string(shareStatus)),
        ]
        if let version = record.version { fields.append(("version", .number(Double(version)))) }
        if let expiry = record.expiresAt { fields.append(("expires_at", .string(expiry.formatted(.iso8601)))) }
        if let job = shareJob, job.phase.isRunning { fields.append(("progress", .number((job.phase.fraction * 100).rounded() / 100))) }
        return fields
    }

    /// Shows the question in the editor and waits for the person's answer.
    private func askToShare(title: String, message: String, confirm: String) async -> Bool {
        NSApp.requestUserAttention(.informationalRequest)
        return await withCheckedContinuation { continuation in
            agentShareRequest?.answer.resume(returning: false)
            let request = AgentShareRequest(title: title, message: message, confirm: confirm, answer: continuation)
            agentShareRequest = request
            // No answer in 5 minutes is a no (AGENT-TOOLS §5).
            Task { [weak self] in
                try? await Task.sleep(for: Self.agentShareTimeout)
                guard let self, self.agentShareRequest?.id == request.id else { return }
                self.answerAgentShareRequest(false)
            }
        }
    }

    static var agentShareTimeout: Duration { .seconds(5 * 60) }

    func answerAgentShareRequest(_ approved: Bool) {
        guard let request = agentShareRequest else { return }
        agentShareRequest = nil
        request.answer.resume(returning: approved)
    }
}

/// Resumes a continuation once, from whichever side answers first.
@MainActor
private final class OnceBox {
    private var continuation: CheckedContinuation<URL?, Never>?
    init(_ continuation: CheckedContinuation<URL?, Never>) { self.continuation = continuation }
    var isDone: Bool { continuation == nil }
    func resume(_ url: URL?) {
        continuation?.resume(returning: url)
        continuation = nil
    }
}
