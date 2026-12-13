import Foundation
import Synchronization
import Testing
@testable import Sharing

/// The site's API fixtures (`web/test/fixtures/api/`, ADR-55) against the
/// app's client: each call must send the fixture's request and decode its
/// response. The site's own tests check the same files against its server.
@Suite("Site API contract")
struct ContractFixtureTests {
    static let folder = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        .appendingPathComponent("web/test/fixtures/api")

    static func fixture(_ name: String) throws -> Data {
        try Data(contentsOf: folder.appendingPathComponent("\(name).json"))
    }

    static func date(_ text: String) throws -> Date {
        try #require(try? Date(text, strategy: .iso8601))
    }

    /// Answers every request with one fixture and keeps what was sent.
    final class Route: Sendable {
        final class Sent: Sendable { let requests = Mutex<[SiteStub.Request]>([]) }
        let sent = Sent()
        let client: SharingClient

        init(_ response: String, status: Int = 200) throws {
            let body = try ContractFixtureTests.fixture("\(response).response")
            let sent = self.sent
            client = SiteStub.client { request in
                sent.requests.withLock { $0.append(request) }
                return SiteStub.Answer(status: status, body: body)
            }.0
        }

        var request: SiteStub.Request {
            get throws { try #require(sent.requests.withLock { $0.first }) }
        }

        /// Whether the body sent equals the fixture's request, as JSON.
        func sentBody(matches name: String) throws -> Bool {
            let sent = try JSONSerialization.jsonObject(with: try request.body)
            let expected = try JSONSerialization.jsonObject(with: try ContractFixtureTests.fixture("\(name).request"))
            return (sent as? NSObject)?.isEqual(expected) == true
        }
    }

    @Test func everyFixtureIsCovered() throws {
        let names = try FileManager.default.contentsOfDirectory(atPath: Self.folder.path)
            .filter { $0.hasSuffix(".json") }
            .map { $0.replacingOccurrences(of: ".request.json", with: "").replacingOccurrences(of: ".response.json", with: "") }
        #expect(Set(names) == [
            "devices.create", "videos.create", "videos.update", "versions.create", "versions.uploads", "versions.complete",
            "invites.create", "comments.video", "comments.all", "error.validation", "error.unauthorized",
        ])
    }

    @Test func devices() async throws {
        let route = try Route("devices.create", status: 201)
        let registration = try await route.client.registerDevice(email: "owner@example.test", password: "correct horse battery",
                                                                 deviceName: "Studio Mac")
        #expect(registration.token.hasPrefix("pkd_") && registration.token.count == 47)
        #expect(registration.device.name == "Studio Mac")
        let request = try route.request
        #expect(request.method == "POST" && request.path == "/api/v1/devices" && request.headers["authorization"] == nil)
        #expect(try route.sentBody(matches: "devices.create"))
    }

    @Test func videos() async throws {
        let created = try Route("videos.create", status: 201)
        let video = try await created.client.createVideo(VideoCreateRequest(
            title: "Quarterly demo", summary: "What shipped this quarter.", duration: 95.5, width: 1920, height: 1080))
        #expect(video.status == .processing && video.activeVersion == nil && video.url.hasSuffix(video.slug))
        #expect(try created.request.method == "POST" && created.request.path == "/api/v1/videos")
        #expect(try created.sentBody(matches: "videos.create"))

        let updated = try Route("videos.update")
        let patch = VideoPatch(
            title: "Quarterly demo (final)",
            chapters: [SharedChapter(start: 0, title: "Intro", description: ""),
                       SharedChapter(start: 42.5, title: "Roadmap", description: "What comes next.")],
            access: .invited, password: .some("open sesame"), expiresAt: .some(try Self.date("2027-01-31T23:59:59.000Z")),
            allowDownload: true)
        let changed = try await updated.client.updateVideo(id: video.id, patch)
        #expect(changed.access == .invited && changed.hasPassword && changed.chapters.count == 2)
        #expect(try updated.request.method == "PATCH" && updated.request.path == "/api/v1/videos/\(video.id)")
        #expect(try updated.sentBody(matches: "videos.update"))
    }

    @Test func versions() async throws {
        let manifest = try SharingJSON.decoder().decode(ShareManifest.self, from: try Self.fixture("versions.create.request"))
        let created = try Route("versions.create", status: 201)
        let version = try await created.client.createVersion(videoID: "vid", manifest: manifest)
        #expect(version.version == 1 && version.status == .uploading && version.remaining == 0)
        #expect(version.uploads.map(\.path).contains("1080p/init.mp4"))
        #expect(version.uploads.allSatisfy { $0.method == "PUT" && $0.headers["Content-Length"] != nil })
        #expect(try created.request.path == "/api/v1/videos/vid/versions")
        #expect(try created.sentBody(matches: "versions.create"))

        let more = try Route("versions.uploads")
        let uploads = try await more.client.uploads(videoID: "vid", version: 1, paths: ["captions/en.vtt"])
        #expect(uploads.map(\.path) == ["captions/en.vtt"])
        #expect(try more.request.path == "/api/v1/videos/vid/versions/1/uploads")
        #expect(try more.sentBody(matches: "versions.uploads"))

        let done = try Route("versions.complete")
        let completion = try await done.client.complete(
            videoID: "vid", version: 1,
            paths: ["1080p/index.m3u8", "1080p/init.mp4", "1080p/00001.m4s", "captions/en.vtt", "cover.jpg"])
        #expect(completion.active && completion.uploaded == 4 && completion.total == 5)
        #expect(completion.rejected.map(\.reason) == [.missing])
        #expect(try done.request.path == "/api/v1/videos/vid/versions/1/complete")
        #expect(try done.sentBody(matches: "versions.complete"))
    }

    @Test func invitesAndComments() async throws {
        let invited = try Route("invites.create", status: 201)
        let invite = try await invited.client.createInvite(videoID: "vid", name: "Dana", note: "Design review")
        #expect(invite.name == "Dana" && !invite.revoked && invite.url.contains("?k="))
        #expect(try invited.sentBody(matches: "invites.create"))

        let since = try Self.date("2026-12-01T12:00:00.000Z")
        let one = try Route("comments.video")
        let page = try await one.client.comments(videoID: "vid", since: since)
        #expect(page.comments.count >= 2 && page.comments.contains { $0.parentId != nil })
        let request = try one.request
        #expect(request.method == "GET" && request.path == "/api/v1/videos/vid/comments")
        #expect(request.query["since"] == "2026-12-01T12:00:00.000Z")

        let all = try Route("comments.all")
        let everything = try await all.client.comments(since: nil)
        #expect(Set(everything.comments.map(\.videoId)).count == 2)
        #expect(everything.serverTime > since)
        #expect(try all.request.path == "/api/v1/comments" && all.request.query.isEmpty)
    }

    @Test func errors() async throws {
        let invalid = try Route("error.validation", status: 400)
        do {
            _ = try await invalid.client.createVideo(VideoCreateRequest(title: "", duration: 0, width: 1920, height: 1080))
            Issue.record("Expected a validation error")
        } catch let error as SharingError {
            #expect(error.status == 400 && error.code == "invalid_request" && !error.isTransient)
            #expect(error.issues.map(\.path) == ["title", "duration"])
        }

        let unauthorized = try Route("error.unauthorized", status: 401)
        do {
            _ = try await unauthorized.client.comments(since: nil)
            Issue.record("Expected a sign-in error")
        } catch let error as SharingError {
            #expect(error.needsSignIn && error.code == "unauthorized" && error.issues.isEmpty)
        }
    }
}
