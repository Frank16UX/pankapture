import Foundation

/// Talks to the owner's sharing site (`/api/v1`, SHARING §6) with the
/// Mac's device token.
public struct SharingClient: Sendable {
    /// The site's origin, e.g. `https://videos.example.com`.
    public var site: URL
    public var token: String?
    let session: URLSession

    public init(site: URL, token: String?, session: URLSession = .shared) {
        self.site = site
        self.token = token
        self.session = session
    }

    // MARK: Devices

    /// Signs this Mac in; the answer's token is shown once.
    public func registerDevice(email: String, password: String, deviceName: String) async throws -> DeviceRegistration {
        struct Body: Encodable { var email, password, deviceName: String }
        return try await send("POST", "devices", body: Body(email: email, password: password, deviceName: deviceName), authorized: false)
    }

    /// Signs this Mac out; its token stops working.
    public func revokeDevice() async throws {
        try await sendEmpty("DELETE", "devices/current")
    }

    // MARK: Videos

    public func createVideo(_ request: VideoCreateRequest) async throws -> SharedVideo {
        let answer: VideoBody = try await send("POST", "videos", body: request)
        return answer.video
    }

    public func updateVideo(id: String, _ patch: VideoPatch) async throws -> SharedVideo {
        let answer: VideoBody = try await send("PATCH", "videos/\(escaped(id))", body: patch)
        return answer.video
    }

    public func deleteVideo(id: String) async throws {
        try await sendEmpty("DELETE", "videos/\(escaped(id))")
    }

    // MARK: Versions

    public func createVersion(videoID: String, manifest: ShareManifest) async throws -> VersionCreated {
        try await send("POST", "videos/\(escaped(videoID))/versions", body: manifest)
    }

    /// Upload URLs for up to 200 more paths.
    public func uploads(videoID: String, version: Int, paths: [String]) async throws -> [PresignedUpload] {
        struct Body: Encodable { var paths: [String] }
        struct Answer: Decodable { var uploads: [PresignedUpload] }
        let answer: Answer = try await send("POST", "videos/\(escaped(videoID))/versions/\(version)/uploads", body: Body(paths: paths))
        return answer.uploads
    }

    /// Tells the site which files are in (up to 2,000 per call).
    public func complete(videoID: String, version: Int, paths: [String]) async throws -> VersionCompletion {
        struct Body: Encodable { var paths: [String] }
        return try await send("POST", "videos/\(escaped(videoID))/versions/\(version)/complete", body: Body(paths: paths))
    }

    // MARK: Invites and comments

    public func createInvite(videoID: String, name: String, note: String = "") async throws -> SharedInvite {
        struct Body: Encodable { var name, note: String }
        struct Answer: Decodable { var invite: SharedInvite }
        let answer: Answer = try await send("POST", "videos/\(escaped(videoID))/invites", body: Body(name: name, note: note))
        return answer.invite
    }

    public func revokeInvite(videoID: String, inviteID: String) async throws {
        try await sendEmpty("DELETE", "videos/\(escaped(videoID))/invites/\(escaped(inviteID))")
    }

    /// One video's comments, newer than `since` if given.
    public func comments(videoID: String, since: Date? = nil) async throws -> CommentPage {
        try await send("GET", "videos/\(escaped(videoID))/comments", query: since.map { ["since": SharingJSON.formatDate($0)] } ?? [:])
    }

    /// New comments on every video (PRD SH-7).
    public func comments(since: Date?) async throws -> CommentPage {
        try await send("GET", "comments", query: since.map { ["since": SharingJSON.formatDate($0)] } ?? [:])
    }

    // MARK: Uploading a file

    /// PUTs `file` to a presigned URL with the headers it came with.
    public func put(_ upload: PresignedUpload, file: URL) async throws {
        var request = URLRequest(url: upload.url, timeoutInterval: 120)
        request.httpMethod = upload.method
        for (name, value) in upload.headers { request.setValue(value, forHTTPHeaderField: name) }
        let (data, response): (Data, URLResponse)
        do {
            (data, response) = try await session.upload(for: request, fromFile: file)
        } catch is CancellationError {
            throw CancellationError()
        } catch let error as URLError where error.code == .cancelled {
            throw CancellationError()
        } catch {
            throw SharingError(status: 0, code: "offline", message: error.localizedDescription)
        }
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard (200..<300).contains(status) else {
            let text = String(data: data.prefix(300), encoding: .utf8) ?? ""
            throw SharingError(status: status, code: status == 403 ? "upload_expired" : "upload_failed",
                               message: "Uploading \(upload.path) failed (\(status)). \(text)".trimmingCharacters(in: .whitespaces))
        }
    }

    // MARK: Plumbing

    private struct VideoBody: Decodable { var video: SharedVideo }
    private struct Nothing: Encodable {}

    private func escaped(_ part: String) -> String {
        part.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed.subtracting(CharacterSet(charactersIn: "/"))) ?? part
    }

    private func request(_ method: String, _ path: String, query: [String: String], authorized: Bool) throws -> URLRequest {
        guard var components = URLComponents(url: site.appendingPathComponent("api/v1/" + path), resolvingAgainstBaseURL: false) else {
            throw SharingError(status: 0, code: "bad_site", message: "The sharing site's address isn't valid.")
        }
        if !query.isEmpty { components.queryItems = query.map { URLQueryItem(name: $0.key, value: $0.value) } }
        guard let url = components.url else { throw SharingError(status: 0, code: "bad_site", message: "The sharing site's address isn't valid.") }
        var request = URLRequest(url: url, timeoutInterval: 60)
        request.httpMethod = method
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        if authorized {
            guard let token, !token.isEmpty else { throw SharingError.notSignedIn }
            request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        }
        return request
    }

    private func send<Answer: Decodable>(_ method: String, _ path: String, query: [String: String] = [:]) async throws -> Answer {
        try await send(method, path, query: query, body: Nothing?.none)
    }

    private func send<Body: Encodable, Answer: Decodable>(_ method: String, _ path: String, query: [String: String] = [:],
                                                          body: Body?, authorized: Bool = true) async throws -> Answer {
        let data = try await perform(method, path, query: query, body: body, authorized: authorized)
        do {
            return try SharingJSON.decoder().decode(Answer.self, from: data)
        } catch {
            throw SharingError(status: 0, code: "bad_answer", message: "The sharing site sent an answer the app doesn't understand: \(error)")
        }
    }

    private func sendEmpty(_ method: String, _ path: String) async throws {
        _ = try await perform(method, path, query: [:], body: Nothing?.none, authorized: true)
    }

    private func perform<Body: Encodable>(_ method: String, _ path: String, query: [String: String], body: Body?,
                                          authorized: Bool) async throws -> Data {
        var request = try request(method, path, query: query, authorized: authorized)
        if let body {
            request.httpBody = try SharingJSON.encoder().encode(body)
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        }
        let (data, response): (Data, URLResponse)
        do {
            (data, response) = try await session.data(for: request)
        } catch let error as URLError where error.code == .cancelled {
            throw CancellationError()
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            throw SharingError(status: 0, code: "offline", message: "The sharing site couldn't be reached: \(error.localizedDescription)")
        }
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard (200..<300).contains(status) else {
            if let body = try? SharingJSON.decoder().decode(ErrorBody.self, from: data) {
                throw SharingError(status: status, code: body.error.code, message: body.error.message, issues: body.error.issues ?? [])
            }
            throw SharingError(status: status, code: "http_\(status)", message: "The sharing site answered \(status).")
        }
        return data
    }
}
