import Foundation
import Synchronization
import Testing
@testable import Sharing

@Suite("Sharing client")
struct SharingClientTests {
    static let video = """
    {"video":{"id":"vid_1","slug":"a1B2c3D4e5","url":"https://videos.example.com/v/a1B2c3D4e5","title":"Demo","summary":"",
    "duration":12.5,"width":1920,"height":1080,"access":"link","hasPassword":false,"expiresAt":null,"allowDownload":false,
    "allowComments":true,"status":"processing","activeVersion":null,"latestVersion":null,"chapters":[{"start":0,"title":"Intro","description":""}],
    "createdAt":"2026-12-11T18:00:00.000Z","updatedAt":"2026-12-11T18:00:00Z"}}
    """

    @Test func createsVideosWithTheDeviceToken() async throws {
        let seen = Mutex<[SiteStub.Request]>([])
        let (client, _) = SiteStub.client { request in
            seen.withLock { $0.append(request) }
            return .json(Self.video, status: 201)
        }
        let video = try await client.createVideo(VideoCreateRequest(title: "Demo", duration: 12.5, width: 1920, height: 1080))
        #expect(video.slug == "a1B2c3D4e5" && video.status == .processing && video.chapters.first?.title == "Intro")
        #expect(video.activeVersion == nil)

        let request = try #require(seen.withLock { $0.first })
        #expect(request.method == "POST" && request.path == "/api/v1/videos")
        #expect(request.headers["authorization"] == "Bearer pkd_test")
        let body = try #require(try JSONSerialization.jsonObject(with: request.body) as? [String: Any])
        #expect(body["title"] as? String == "Demo" && body["access"] as? String == "link")
        #expect(body["password"] is NSNull)
    }

    @Test func patchesSendOnlyWhatChanged() async throws {
        let seen = Mutex<Data>(Data())
        let (client, _) = SiteStub.client { request in
            seen.withLock { $0 = request.body }
            return .json(Self.video)
        }
        _ = try await client.updateVideo(id: "vid_1", VideoPatch(title: "New", password: .some(nil)))
        let body = try #require(try JSONSerialization.jsonObject(with: seen.withLock { $0 }) as? [String: Any])
        #expect(Set(body.keys) == ["title", "password"])
        #expect(body["password"] is NSNull)
    }

    @Test func errorsCarryTheSitesCodes() async throws {
        let (client, _) = SiteStub.client { request in
            if request.path.hasSuffix("/videos") {
                return .json(#"{"error":{"code":"invalid_request","message":"Check the request.","issues":[{"path":"title","message":"Too long."}]}}"#, status: 400)
            }
            return .json(#"{"error":{"code":"unauthorized","message":"Sign in from the app first."}}"#, status: 401)
        }
        await #expect(throws: SharingError(status: 400, code: "invalid_request", message: "Check the request.",
                                           issues: [.init(path: "title", message: "Too long.")])) {
            try await client.createVideo(VideoCreateRequest(title: "Demo", duration: 1, width: 1920, height: 1080))
        }
        do {
            _ = try await client.comments(since: nil)
            Issue.record("Expected a sign-in error")
        } catch let error as SharingError {
            #expect(error.needsSignIn && !error.isTransient)
        }

        var signedOut = client
        signedOut.token = nil
        await #expect(throws: SharingError.notSignedIn) { try await signedOut.deleteVideo(id: "vid_1") }
    }

    @Test func commentsAskForWhatsNew() async throws {
        let seen = Mutex<[String: String]>([:])
        let (client, _) = SiteStub.client { request in
            seen.withLock { $0 = request.query }
            return .json("""
            {"comments":[{"id":"c1","videoId":"vid_1","version":2,"parentId":null,"authorName":"Ana","isOwner":false,"invited":true,
            "time":42.5,"body":"Nice cut","createdAt":"2026-12-11T18:05:00.123Z"}],"serverTime":"2026-12-11T18:06:00.000Z"}
            """)
        }
        let since = try #require(SharingJSON.parseDate("2026-12-11T18:00:00.000Z"))
        let page = try await client.comments(since: since)
        #expect(seen.withLock { $0 } == ["since": "2026-12-11T18:00:00.000Z"])
        #expect(page.comments.map(\.authorName) == ["Ana"] && page.comments[0].time == 42.5)
        #expect(page.serverTime > since)
    }
}

@Suite("Uploads")
struct ShareUploaderTests {
    /// A version's files on disk: metadata, two versions, previews, download.
    static func package() throws -> URL {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("SharingTests-\(UUID().uuidString)", isDirectory: true)
        let files = [
            "cover.jpg", "captions/en.vtt", "chapters.vtt", "transcript.json",
            "1080p/init.mp4", "1080p/00001.m4s", "1080p/00002.m4s", "1080p/index.m3u8",
            "720p/init.mp4", "720p/00001.m4s", "720p/00002.m4s", "720p/index.m3u8",
            "previews/sprite-1.jpg", "previews/thumbnails.vtt", "download.mp4",
        ]
        for (index, path) in files.enumerated() {
            let url = folder.appendingPathComponent(path)
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data(repeating: UInt8(index), count: 100 + index).write(to: url)
        }
        return folder
    }

    @Test func manifestsHashEveryFile() throws {
        let folder = try Self.package()
        defer { try? FileManager.default.removeItem(at: folder) }
        try Data("abc".utf8).write(to: folder.appendingPathComponent("cover.jpg"))
        let files = try ShareFolder.manifestFiles(in: folder)
        #expect(files.count == 15)
        let cover = try #require(files.first { $0.path == "cover.jpg" })
        #expect(cover.size == 3 && cover.sha256 == "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad")
        #expect(files.contains { $0.path == "1080p/00002.m4s" && $0.size == 106 })
    }

    @Test func filesGoUpInOrder() {
        let paths = ["download.mp4", "720p/index.m3u8", "previews/sprite-1.jpg", "1080p/00002.m4s", "cover.jpg", "1080p/index.m3u8",
                     "1440p/init.mp4", "1080p/init.mp4", "captions/en.vtt", "1080p/00001.m4s"]
        let renditions = ["1440p", "1080p", "720p"]
        let sorted = paths.sorted { ShareUploader.order($0, primary: "1080p", renditions: renditions) < ShareUploader.order($1, primary: "1080p", renditions: renditions) }
        #expect(sorted == ["captions/en.vtt", "cover.jpg", "1080p/init.mp4", "1080p/00001.m4s", "1080p/00002.m4s", "1080p/index.m3u8",
                           "1440p/init.mp4", "720p/index.m3u8", "previews/sprite-1.jpg", "download.mp4"])
    }

    /// Everything goes up once; a failed PUT is retried, an expired URL is
    /// asked for again, and each finished group is reported.
    @Test func uploadsRetriesAndReports() async throws {
        let folder = try Self.package()
        defer { try? FileManager.default.removeItem(at: folder) }
        let files = try ShareFolder.manifestFiles(in: folder)
        let sizes = Dictionary(uniqueKeysWithValues: files.map { ($0.path, $0.size) })

        struct Log { var puts: [String: Int] = [:]; var urlRequests: [[String]] = []; var completes: [[String]] = []; var stored: Set<String> = [] }
        let log = Mutex(Log())
        let (client, site) = SiteStub.client { request in
            func uploads(_ paths: [String]) -> String {
                let entries = paths.map { path in
                    #"{"path":"\#(path)","url":"https://\#(request.host)/put/\#(path)","method":"PUT","headers":{"Content-Length":"\#(sizes[path] ?? 0)"},"expiresAt":"2099-01-01T00:00:00.000Z"}"#
                }
                return "[" + entries.joined(separator: ",") + "]"
            }
            if request.method == "PUT" {
                let path = String(request.path.dropFirst("/put/".count))
                let attempt = log.withLock { log -> Int in
                    log.puts[path, default: 0] += 1
                    return log.puts[path]!
                }
                // The first try fails: a server error once, an expired URL once.
                if path == "1080p/00001.m4s", attempt == 1 { return .json("", status: 503) }
                if path == "720p/init.mp4", attempt == 1 { return .json("", status: 403) }
                guard request.headers["content-length"] == String(sizes[path] ?? -1) else { return .json("", status: 400) }
                log.withLock { _ = $0.stored.insert(path) }
                return .json("", status: 200)
            }
            let body = (try? JSONSerialization.jsonObject(with: request.body) as? [String: Any]) ?? [:]
            let paths = body["paths"] as? [String] ?? []
            if request.path.hasSuffix("/uploads") {
                log.withLock { $0.urlRequests.append(paths) }
                return .json(#"{"uploads":\#(uploads(paths))}"#)
            }
            // complete
            let (stored, done) = log.withLock { log -> (Set<String>, Int) in
                log.completes.append(paths)
                return (log.stored, log.completes.flatMap { $0 }.count)
            }
            let active = stored.contains("1080p/index.m3u8")
            return .json(#"{"version":1,"status":"\#(done == files.count ? "ready" : "uploading")","active":\#(active),"renditions":[{"name":"1080p","ready":\#(active)}],"uploaded":\#(done),"total":\#(files.count),"rejected":[]}"#)
        }
        let stateURL = folder.deletingLastPathComponent().appendingPathComponent("\(folder.lastPathComponent).state.json")
        defer { try? FileManager.default.removeItem(at: stateURL) }
        let state = UploadState(site: site, videoID: "vid_1", version: 1, primaryRendition: "1080p", files: files)
        let uploader = ShareUploader(client: client, folder: folder, stateURL: stateURL, retryDelay: { _ in .milliseconds(1) })
        let last = Mutex<ShareUploader.Progress?>(nil)
        let completion = try await uploader.run(state) { progress in last.withLock { $0 = progress } }

        #expect(completion.status == .ready && completion.active)
        let result = log.withLock { $0 }
        #expect(result.stored.count == files.count)
        #expect(result.puts["1080p/00001.m4s"] == 2 && result.puts["720p/init.mp4"] == 2 && result.puts["cover.jpg"] == 1)
        // One batch of URLs up front, plus the one that expired.
        #expect(result.urlRequests.first?.count == files.count)
        #expect(result.urlRequests.dropFirst().contains(["720p/init.mp4"]))
        // Reported group by group, metadata first; each file once.
        #expect(Set(result.completes[0]).isSuperset(of: ["cover.jpg", "captions/en.vtt", "chapters.vtt", "transcript.json"]))
        #expect(result.completes.count >= 3)
        #expect(result.completes.flatMap { $0 }.sorted() == files.map(\.path).sorted())
        let progress = try #require(last.withLock { $0 })
        #expect(progress.files == files.count && progress.fraction == 1 && progress.active)

        let saved = try UploadState.load(from: stateURL)
        #expect(saved.isDone && saved.active)
    }

    /// After a relaunch: files uploaded but never reported are reported
    /// first, and only the rest go up.
    @Test func resumesWhereItStopped() async throws {
        let folder = try Self.package()
        defer { try? FileManager.default.removeItem(at: folder) }
        let files = try ShareFolder.manifestFiles(in: folder)
        let log = Mutex<(puts: [String], completes: [[String]])>(([], []))
        let (client, site) = SiteStub.client { request in
            if request.method == "PUT" {
                log.withLock { $0.puts.append(String(request.path.dropFirst("/put/".count))) }
                return .json("", status: 200)
            }
            let paths = ((try? JSONSerialization.jsonObject(with: request.body) as? [String: Any])?["paths"] as? [String]) ?? []
            if request.path.hasSuffix("/uploads") {
                let entries = paths.map { #"{"path":"\#($0)","url":"https://\#(request.host)/put/\#($0)","method":"PUT","headers":{},"expiresAt":"2099-01-01T00:00:00Z"}"# }
                return .json(#"{"uploads":[\#(entries.joined(separator: ","))]}"#)
            }
            log.withLock { $0.completes.append(paths) }
            return .json(#"{"version":3,"status":"uploading","active":true,"renditions":[],"uploaded":0,"total":0,"rejected":[]}"#)
        }
        let stateURL = folder.appendingPathExtension("state.json")
        defer { try? FileManager.default.removeItem(at: stateURL) }
        let everything = Set(files.map(\.path))
        let leftOut: Set<String> = ["previews/sprite-1.jpg", "download.mp4"]
        let state = UploadState(site: site, videoID: "vid_1", version: 3, primaryRendition: "1080p", files: files,
                                uploaded: everything.subtracting(leftOut), confirmed: ["cover.jpg"])
        _ = try await ShareUploader(client: client, folder: folder, stateURL: stateURL).run(state)

        let result = log.withLock { $0 }
        #expect(Set(result.puts) == leftOut)
        #expect(Set(result.completes[0]) == everything.subtracting(leftOut).subtracting(["cover.jpg"]))
        #expect(try UploadState.load(from: stateURL).isDone)
    }
}
