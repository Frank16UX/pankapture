import AppCore
import Foundation
import Observation

/// Who can watch and what's allowed, for new shares (PRD SH-4).
public struct ShareDefaults: Codable, Hashable, Sendable {
    public var access: VideoAccess = .link
    public var allowDownload = false
    public var allowComments = true
    /// The largest version to make, by its shorter side: 2160, 1440 or 1080.
    public var highest = 1440

    public init() {}
}

/// One shared video's settings, as picked in the share sheet.
public struct ShareSettings: Hashable, Sendable {
    public var title: String
    public var summary: String
    public var access: VideoAccess
    /// A new password; nil keeps the current one (or none for a new share).
    public var password: String?
    /// Removes the password when sharing again.
    public var removesPassword = false
    public var expiresAt: Date?
    public var allowDownload: Bool
    public var allowComments: Bool
    public var highest: Int

    public init(title: String, summary: String = "", defaults: ShareDefaults = ShareDefaults()) {
        self.title = title
        self.summary = summary
        access = defaults.access
        allowDownload = defaults.allowDownload
        allowComments = defaults.allowComments
        highest = defaults.highest
    }
}

/// A recording shared online, kept in `shares.json` (SH-6).
public struct ShareRecord: Codable, Hashable, Sendable, Identifiable {
    /// The editable recording's path (`ShareCenter.key(for:)`).
    public var recording: String
    public var videoID: String
    public var url: URL
    public var title: String
    public var access: VideoAccess
    public var hasPassword: Bool
    public var expiresAt: Date?
    public var allowDownload: Bool
    public var allowComments: Bool
    /// The last version uploaded completely; nil while the first is going up.
    public var version: Int?
    public var sharedAt: Date
    public var updatedAt: Date

    public var id: String { videoID }
}

/// Sharing to the owner's site (PRD SH-1 to SH-7): the connection, the
/// shared recordings, uploads in progress and new comments. One per app.
@MainActor
@Observable
public final class ShareCenter {
    public enum Phase: Equatable, Sendable {
        case starting
        case encoding(Double)
        case uploading(Double)
        case finished
        case failed(String)

        public var isRunning: Bool {
            switch self {
            case .starting, .encoding, .uploading: true
            case .finished, .failed: false
            }
        }

        /// 0…1 over the whole job: encoding is the first 60 %.
        public var fraction: Double {
            switch self {
            case .starting: 0
            case .encoding(let value): value * 0.6
            case .uploading(let value): 0.6 + value * 0.4
            case .finished: 1
            case .failed: 0
            }
        }

        public var title: String {
            switch self {
            case .starting: "Starting…"
            case .encoding: "Preparing versions…"
            case .uploading: "Uploading…"
            case .finished: "Published"
            case .failed(let message): message
            }
        }
    }

    public struct Job: Identifiable, Sendable, Equatable {
        public var recording: String
        public var title: String
        public var phase: Phase
        /// Viewers can watch now (the primary version is in).
        public var isPlayable: Bool
        public var id: String { recording }
    }

    /// What builds a version's files; the editor supplies it.
    public struct PackageResult: Sendable {
        public var manifest: ShareManifest
        public var primaryRendition: String
        public var duration: Double
        public var width: Int
        public var height: Int

        public init(manifest: ShareManifest, primaryRendition: String, duration: Double, width: Int, height: Int) {
            self.manifest = manifest
            self.primaryRendition = primaryRendition
            self.duration = duration
            self.width = width
            self.height = height
        }
    }

    public typealias PackageBuilder = @Sendable (_ folder: URL, _ progress: @escaping @Sendable (Double) -> Void) async throws -> PackageResult

    public static let shared = ShareCenter()
    public static let commentCheckInterval: Duration = .seconds(15 * 60)

    public private(set) var site: URL?
    public private(set) var isConnected = false
    public private(set) var records: [String: ShareRecord] = [:]
    public private(set) var jobs: [String: Job] = [:]
    public var defaults: ShareDefaults {
        didSet { saveDefaults() }
    }

    /// New comments by viewers (SH-7); the app shows notifications.
    @ObservationIgnored public var onNewComments: (([SharedComment], ShareRecord) -> Void)?

    @ObservationIgnored private var tasks: [String: Task<Void, Never>] = [:]
    @ObservationIgnored private var commentTask: Task<Void, Never>?
    @ObservationIgnored private let store: URL
    @ObservationIgnored private let userDefaults: UserDefaults
    @ObservationIgnored private let session: URLSession

    public init(store: URL = AppPaths.applicationSupport.appendingPathComponent("shares.json"),
                userDefaults: UserDefaults = .standard, session: URLSession = .shared) {
        self.store = store
        self.userDefaults = userDefaults
        self.session = session
        defaults = userDefaults.data(forKey: PreferenceKey.sharingDefaults).flatMap { try? JSONDecoder().decode(ShareDefaults.self, from: $0) }
            ?? ShareDefaults()
        site = userDefaults.string(forKey: PreferenceKey.sharingSite).flatMap(URL.init(string:))
        if let site { isConnected = DeviceTokenStore.hasToken(for: site) }
        if let data = try? Data(contentsOf: store), let saved = try? SharingJSON.decoder().decode([ShareRecord].self, from: data) {
            records = Dictionary(saved.map { ($0.recording, $0) }, uniquingKeysWith: { _, new in new })
        }
    }

    /// The key a recording is shared under: its editable original's path.
    public nonisolated static func key(for recording: URL) -> String {
        AppPaths.editableRecording(for: recording).standardizedFileURL.path
    }

    public func record(for recording: URL) -> ShareRecord? { records[Self.key(for: recording)] }
    public func job(for recording: URL) -> Job? { jobs[Self.key(for: recording)] }

    /// "videos.example.com"
    public var siteName: String? { site?.host }

    // MARK: Connecting (SH-1)

    /// Accepts "videos.example.com" or a full address; plain http only for this Mac.
    public nonisolated static func siteURL(from text: String) -> URL? {
        var text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return nil }
        if !text.contains("://") { text = "https://" + text }
        guard var components = URLComponents(string: text), let scheme = components.scheme?.lowercased(),
              let host = components.host, !host.isEmpty else { return nil }
        let local = host == "localhost" || host == "127.0.0.1" || host.hasSuffix(".localhost")
        guard scheme == "https" || (scheme == "http" && local) else { return nil }
        components.path = ""
        components.query = nil
        components.fragment = nil
        return components.url
    }

    public func connect(site: URL, email: String, password: String, deviceName: String) async throws {
        let client = SharingClient(site: site, token: nil, session: session)
        let registration = try await client.registerDevice(email: email, password: password, deviceName: deviceName)
        try DeviceTokenStore.setToken(registration.token, for: site)
        if let old = self.site, old != site { DeviceTokenStore.deleteToken(for: old) }
        self.site = site
        userDefaults.set(site.absoluteString, forKey: PreferenceKey.sharingSite)
        isConnected = true
        startCheckingComments()
    }

    /// Revokes this Mac's token; shared videos stay online.
    public func disconnect() async {
        commentTask?.cancel()
        if let site, let client = await client() {
            do { try await client.revokeDevice() } catch {
                Log.sharing.error("Couldn't revoke the device token: \(error.localizedDescription, privacy: .public)")
            }
            DeviceTokenStore.deleteToken(for: site)
        }
        isConnected = false
    }

    /// A client with the token, read off the main actor (it may prompt).
    public func client() async -> SharingClient? {
        guard let site else { return nil }
        let token = await Task.detached { DeviceTokenStore.token(for: site) }.value
        guard let token else { return nil }
        return SharingClient(site: site, token: token, session: session)
    }

    // MARK: Sharing (SH-2, SH-3, SH-5)

    /// Shares `recording`, or replaces its shared video at the same link.
    /// `onLink` gets the address as soon as the site knows the video.
    public func share(recording: URL, settings: ShareSettings, duration: Double, width: Int, height: Int,
                      onLink: @escaping @MainActor (URL) -> Void, build: @escaping PackageBuilder) {
        let key = Self.key(for: recording)
        guard jobs[key]?.phase.isRunning != true else { return }
        jobs[key] = Job(recording: key, title: settings.title, phase: .starting, isPlayable: false)
        tasks[key] = Task { [weak self] in
            await self?.run(key: key, settings: settings, duration: duration, width: width, height: height, onLink: onLink, build: build)
        }
    }

    public func cancel(recording: URL) {
        let key = Self.key(for: recording)
        tasks[key]?.cancel()
    }

    /// Clears a finished or failed job's status.
    public func dismissJob(recording: URL) {
        let key = Self.key(for: recording)
        if jobs[key]?.phase.isRunning == false { jobs[key] = nil }
    }

    private func run(key: String, settings: ShareSettings, duration: Double, width: Int, height: Int,
                     onLink: @escaping @MainActor (URL) -> Void, build: @escaping PackageBuilder) async {
        func update(_ phase: Phase, playable: Bool? = nil) { setPhase(key, phase, playable: playable) }
        do {
            guard let client = await client() else { throw SharingError.notSignedIn }
            // 1. The video, and its link at once.
            var record: ShareRecord
            if var existing = records[key] {
                var patch = VideoPatch(title: settings.title, summary: settings.summary, access: settings.access,
                                       allowDownload: settings.allowDownload, allowComments: settings.allowComments)
                if let password = settings.password, !password.isEmpty { patch.password = .some(password) }
                if settings.removesPassword { patch.password = .some(nil) }
                patch.expiresAt = .some(settings.expiresAt)
                let video: SharedVideo
                do {
                    video = try await client.updateVideo(id: existing.videoID, patch)
                } catch let error as SharingError where error.status == 404 {
                    // Deleted on the site: share it as a new video.
                    records[key] = nil
                    saveRecords()
                    return await run(key: key, settings: settings, duration: duration, width: width, height: height, onLink: onLink, build: build)
                }
                existing.apply(video)
                record = existing
            } else {
                let video = try await client.createVideo(VideoCreateRequest(
                    title: settings.title, summary: settings.summary, duration: max(duration, 0.1), width: max(width, 16),
                    height: max(height, 16), access: settings.access, password: settings.password?.isEmpty == false ? settings.password : nil,
                    expiresAt: settings.expiresAt, allowDownload: settings.allowDownload, allowComments: settings.allowComments
                ))
                record = ShareRecord(recording: key, videoID: video.id, url: URL(string: video.url) ?? client.site, title: video.title,
                                     access: video.access, hasPassword: video.hasPassword, expiresAt: video.expiresAt,
                                     allowDownload: video.allowDownload, allowComments: video.allowComments, version: nil,
                                     sharedAt: .now, updatedAt: .now)
            }
            records[key] = record
            saveRecords()
            onLink(record.url)

            // 2. The files.
            let videoID = record.videoID
            let package = ShareFolder.package(forVideo: videoID)
            let progress = ProgressBox { [weak self] value in
                Task { @MainActor in
                    guard let self, case .encoding = self.jobs[key]?.phase else { return }
                    self.setPhase(key, .encoding(value))
                }
            }
            update(.encoding(0))
            let result = try await build(package, progress.report)
            try Task.checkCancellation()

            // 3. The version, then the uploads.
            update(.uploading(0))
            let created = try await client.createVersion(videoID: videoID, manifest: result.manifest)
            let state = UploadState(site: client.site, videoID: videoID, version: created.version, primaryRendition: result.primaryRendition,
                                    files: result.manifest.files)
            let stateURL = ShareFolder.state(forVideo: videoID)
            try state.save(to: stateURL)
            let uploader = ShareUploader(client: client, folder: package, stateURL: stateURL)
            let completion = try await uploader.run(state, initial: created.uploads) { [weak self] value in
                Task { @MainActor in self?.setPhase(key, .uploading(value.fraction), playable: value.active) }
            }
            try? FileManager.default.removeItem(at: ShareFolder.folder(forVideo: videoID))
            record.version = completion.version
            record.updatedAt = .now
            records[key] = record
            saveRecords()
            update(.finished, playable: true)
        } catch is CancellationError {
            jobs[key] = nil
        } catch {
            Log.sharing.error("Sharing failed: \(error.localizedDescription, privacy: .public)")
            if let error = error as? SharingError, error.needsSignIn { isConnected = false }
            update(.failed(error.localizedDescription))
        }
        tasks[key] = nil
    }

    private func setPhase(_ key: String, _ phase: Phase, playable: Bool? = nil) {
        guard var job = jobs[key] else { return }
        job.phase = phase
        if let playable { job.isPlayable = playable }
        jobs[key] = job
    }

    /// Uploads left unfinished by a quit or a dropped connection (SH-3).
    public func resumeUploads() {
        guard isConnected, let folders = try? FileManager.default.contentsOfDirectory(at: ShareFolder.uploads, includingPropertiesForKeys: nil)
        else { return }
        for folder in folders {
            let videoID = folder.lastPathComponent
            guard let state = try? UploadState.load(from: ShareFolder.state(forVideo: videoID)), !state.isDone,
                  let record = records.values.first(where: { $0.videoID == videoID }), jobs[record.recording]?.phase.isRunning != true
            else { continue }
            let key = record.recording
            jobs[key] = Job(recording: key, title: record.title, phase: .uploading(0), isPlayable: false)
            tasks[key] = Task { [weak self] in
                guard let self else { return }
                do {
                    guard let client = await self.client() else { throw SharingError.notSignedIn }
                    let uploader = ShareUploader(client: client, folder: ShareFolder.package(forVideo: videoID),
                                                 stateURL: ShareFolder.state(forVideo: videoID))
                    let completion = try await uploader.run(state) { value in
                        Task { @MainActor in
                            self.jobs[key]?.phase = .uploading(value.fraction)
                            self.jobs[key]?.isPlayable = value.active
                        }
                    }
                    try? FileManager.default.removeItem(at: ShareFolder.folder(forVideo: videoID))
                    self.records[key]?.version = completion.version
                    self.records[key]?.updatedAt = .now
                    self.saveRecords()
                    self.jobs[key]?.phase = .finished
                } catch is CancellationError {
                    self.jobs[key] = nil
                } catch {
                    self.jobs[key]?.phase = .failed(error.localizedDescription)
                }
                self.tasks[key] = nil
            }
        }
    }

    // MARK: Managing shared videos (SH-4, SH-6)

    /// Deletes the video from the site; the recording on this Mac stays.
    public func stopSharing(recording: URL) async throws {
        let key = Self.key(for: recording)
        guard let record = records[key] else { return }
        tasks[key]?.cancel()
        guard let client = await client() else { throw SharingError.notSignedIn }
        do {
            try await client.deleteVideo(id: record.videoID)
        } catch let error as SharingError where error.status == 404 {
            // Already gone.
        }
        records[key] = nil
        jobs[key] = nil
        saveRecords()
        try? FileManager.default.removeItem(at: ShareFolder.folder(forVideo: record.videoID))
    }

    /// Changes who can watch without uploading again.
    public func updateAccess(recording: URL, _ patch: VideoPatch) async throws {
        let key = Self.key(for: recording)
        guard var record = records[key] else { return }
        guard let client = await client() else { throw SharingError.notSignedIn }
        let video = try await client.updateVideo(id: record.videoID, patch)
        record.apply(video)
        records[key] = record
        saveRecords()
    }

    public func comments(recording: URL) async throws -> [SharedComment] {
        guard let record = record(for: recording) else { return [] }
        guard let client = await client() else { throw SharingError.notSignedIn }
        return try await client.comments(videoID: record.videoID).comments
    }

    public func createInvite(recording: URL, name: String, note: String = "") async throws -> SharedInvite {
        guard let record = record(for: recording) else { throw SharingError(status: 404, code: "not_found", message: "This recording isn't shared.") }
        guard let client = await client() else { throw SharingError.notSignedIn }
        return try await client.createInvite(videoID: record.videoID, name: name, note: note)
    }

    // MARK: New comments (SH-7)

    /// Checks every 15 minutes while connected.
    public func startCheckingComments() {
        commentTask?.cancel()
        guard isConnected else { return }
        commentTask = Task { [weak self] in
            while !Task.isCancelled {
                await self?.checkComments()
                try? await Task.sleep(for: Self.commentCheckInterval)
            }
        }
    }

    public func checkComments() async {
        guard isConnected, !records.isEmpty, let client = await client() else { return }
        let since = userDefaults.string(forKey: PreferenceKey.sharingCommentsCheckedAt).flatMap(SharingJSON.parseDate)
        do {
            let page = try await client.comments(since: since ?? .now.addingTimeInterval(-24 * 3600))
            userDefaults.set(SharingJSON.formatDate(page.serverTime), forKey: PreferenceKey.sharingCommentsCheckedAt)
            let byVideo = Dictionary(grouping: page.comments.filter { !$0.isOwner }, by: \.videoId)
            for (videoID, comments) in byVideo {
                guard let record = records.values.first(where: { $0.videoID == videoID }) else { continue }
                onNewComments?(comments, record)
            }
        } catch let error as SharingError where error.needsSignIn {
            isConnected = false
        } catch {
            Log.sharing.info("Comment check failed: \(error.localizedDescription, privacy: .public)")
        }
    }

    // MARK: Storage

    private func saveRecords() {
        do {
            try FileManager.default.createDirectory(at: store.deletingLastPathComponent(), withIntermediateDirectories: true)
            let list = records.values.sorted { $0.sharedAt < $1.sharedAt }
            try SharingJSON.encoder().encode(list).write(to: store, options: .atomic)
        } catch {
            Log.sharing.error("Couldn't save shared videos: \(error.localizedDescription, privacy: .public)")
        }
    }

    private func saveDefaults() {
        if let data = try? JSONEncoder().encode(defaults) { userDefaults.set(data, forKey: PreferenceKey.sharingDefaults) }
    }
}

extension ShareRecord {
    mutating func apply(_ video: SharedVideo) {
        url = URL(string: video.url) ?? url
        title = video.title
        access = video.access
        hasPassword = video.hasPassword
        expiresAt = video.expiresAt
        allowDownload = video.allowDownload
        allowComments = video.allowComments
        updatedAt = .now
    }
}

/// Hands progress from any thread to a closure.
final class ProgressBox: Sendable {
    let report: @Sendable (Double) -> Void
    init(_ report: @escaping @Sendable (Double) -> Void) { self.report = report }
}
