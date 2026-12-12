import AppCore
import CryptoKit
import Foundation

/// Where a shared video's files wait for upload (SHARING §5):
/// `Uploads/<video>/package/` holds the files and `Uploads/<video>/state.json`
/// records what's been uploaded, so an upload resumes after a dropped
/// connection or a relaunch.
public enum ShareFolder {
    public static var uploads: URL {
        AppPaths.applicationSupport.appendingPathComponent("Uploads", isDirectory: true)
    }

    public static func folder(forVideo id: String) -> URL {
        uploads.appendingPathComponent(id, isDirectory: true)
    }

    public static func package(forVideo id: String) -> URL {
        folder(forVideo: id).appendingPathComponent("package", isDirectory: true)
    }

    public static func state(forVideo id: String) -> URL {
        folder(forVideo: id).appendingPathComponent("state.json")
    }

    /// Every file under `folder` with its size and SHA-256, paths relative
    /// to it with "/" separators.
    public static func manifestFiles(in folder: URL) throws -> [ShareManifest.File] {
        let root = folder.standardizedFileURL.path.hasSuffix("/") ? folder.standardizedFileURL.path : folder.standardizedFileURL.path + "/"
        guard let enumerator = FileManager.default.enumerator(at: folder, includingPropertiesForKeys: [.isRegularFileKey, .fileSizeKey],
                                                              options: [.skipsHiddenFiles]) else { return [] }
        var files: [ShareManifest.File] = []
        for case let url as URL in enumerator {
            let values = try url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey])
            guard values.isRegularFile == true else { continue }
            let path = String(url.standardizedFileURL.path.dropFirst(root.count))
            files.append(ShareManifest.File(path: path, size: Int64(values.fileSize ?? 0), sha256: try sha256(of: url)))
        }
        return files.sorted { $0.path < $1.path }
    }

    static func sha256(of url: URL) throws -> String {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        var hasher = SHA256()
        while let chunk = try handle.read(upToCount: 1 << 20), !chunk.isEmpty { hasher.update(data: chunk) }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }
}

/// What's been uploaded of one version, saved as `state.json`.
public struct UploadState: Codable, Hashable, Sendable {
    public var site: URL
    public var videoID: String
    public var version: Int
    /// The largest version at or below 1080p: uploaded first, as it makes
    /// the video playable.
    public var primaryRendition: String
    public var files: [ShareManifest.File]
    /// PUT succeeded.
    public var uploaded: Set<String>
    /// Reported to the site with `complete`.
    public var confirmed: Set<String>
    public var active: Bool

    public init(site: URL, videoID: String, version: Int, primaryRendition: String, files: [ShareManifest.File],
                uploaded: Set<String> = [], confirmed: Set<String> = [], active: Bool = false) {
        self.site = site
        self.videoID = videoID
        self.version = version
        self.primaryRendition = primaryRendition
        self.files = files
        self.uploaded = uploaded
        self.confirmed = confirmed
        self.active = active
    }

    public var isDone: Bool { confirmed.count == files.count }

    public func save(to url: URL) throws {
        try JSONEncoder().encode(self).write(to: url, options: .atomic)
    }

    public static func load(from url: URL) throws -> UploadState {
        try JSONDecoder().decode(UploadState.self, from: Data(contentsOf: url))
    }
}

/// Uploads one version's files (SHARING §5): metadata first, then the
/// primary version, then the others from the top down, then previews and
/// the download. Four PUTs at a time, retried with backoff; expired URLs
/// are asked for again. Each finished group is reported with `complete`,
/// so the video plays as soon as its primary version is in.
public struct ShareUploader: Sendable {
    public struct Progress: Sendable, Equatable {
        public var bytes: Int64
        public var totalBytes: Int64
        public var files: Int
        public var totalFiles: Int
        /// Viewers get this version now.
        public var active: Bool

        public var fraction: Double { totalBytes > 0 ? Double(bytes) / Double(totalBytes) : 1 }
    }

    public static let parallelUploads = 4
    static let maxAttempts = 6
    static let urlBatch = 200
    static let completeBatch = 2000

    public var client: SharingClient
    public var folder: URL
    public var stateURL: URL
    /// Waits before retry `n` (1-based): 1, 2, 4, 8, 16 s by default.
    public var retryDelay: @Sendable (Int) -> Duration

    public init(client: SharingClient, folder: URL, stateURL: URL,
                retryDelay: @escaping @Sendable (Int) -> Duration = { .seconds(min(30, 1 << ($0 - 1))) }) {
        self.client = client
        self.folder = folder
        self.stateURL = stateURL
        self.retryDelay = retryDelay
    }

    /// The order files go up in (lower first).
    public static func order(_ path: String, primary: String, renditions: [String]) -> (Int, Int, String) {
        let parts = path.split(separator: "/", maxSplits: 1).map(String.init)
        let top = parts.first ?? path
        if renditions.contains(top), parts.count == 2 {
            // Top down after the primary; inside one: init, segments, playlist.
            let byHeight = renditions.sorted { (Int($0.dropLast()) ?? 0) > (Int($1.dropLast()) ?? 0) }
            let rank = top == primary ? 1 : 2 + (byHeight.firstIndex(of: top) ?? 0)
            let inner = parts[1] == "init.mp4" ? 0 : parts[1].hasSuffix(".m3u8") ? 2 : 1
            return (rank, inner, path)
        }
        switch top {
        case "previews": return (50, 0, path)
        case "download.mp4": return (60, 0, path)
        default: return (0, 0, path)  // cover, captions, chapters, transcript
        }
    }

    /// Group a file is reported in: "meta", a version's name, "previews" or "download".
    static func group(_ path: String, renditions: [String]) -> String {
        let top = String(path.split(separator: "/").first ?? "")
        if renditions.contains(top) { return top }
        if top == "previews" || top == "download.mp4" { return top }
        return "meta"
    }

    /// Uploads what `state` lacks; `initial` are URLs the version came with.
    public func run(_ start: UploadState, initial: [PresignedUpload] = [],
                    progress: @escaping @Sendable (Progress) -> Void = { _ in }) async throws -> VersionCompletion {
        var state = start
        let renditions = Array(Set(state.files.compactMap { file -> String? in
            let top = file.path.split(separator: "/").first.map(String.init) ?? ""
            return top.range(of: #"^\d{3,4}p$"#, options: .regularExpression) != nil && file.path.contains("/") ? top : nil
        }))
        let sizes = Dictionary(uniqueKeysWithValues: state.files.map { ($0.path, $0.size) })
        let totalBytes = state.files.reduce(0) { $0 + $1.size }
        var urls = Dictionary(initial.map { ($0.path, $0) }, uniquingKeysWith: { _, new in new })
        var lastCompletion: VersionCompletion?
        var rounds = 0

        func report() {
            let bytes = state.uploaded.reduce(Int64(0)) { $0 + (sizes[$1] ?? 0) }
            progress(Progress(bytes: bytes, totalBytes: totalBytes, files: state.uploaded.count, totalFiles: state.files.count,
                              active: state.active))
        }
        func confirm(_ paths: [String]) async throws {
            var batches = stride(from: 0, to: paths.count, by: Self.completeBatch).map { Array(paths[$0..<min(paths.count, $0 + Self.completeBatch)]) }
            if batches.isEmpty { batches = [[]] }
            for batch in batches {
                let completion = try await client.complete(videoID: state.videoID, version: state.version, paths: batch)
                let rejected = Set(completion.rejected.map(\.path))
                state.confirmed.formUnion(batch.filter { !rejected.contains($0) })
                // Rejected files go up again.
                state.uploaded.subtract(rejected)
                state.active = state.active || completion.active
                lastCompletion = completion
            }
            try state.save(to: stateURL)
            report()
        }

        report()
        // Uploaded before a relaunch but never reported.
        if !state.uploaded.subtracting(state.confirmed).isEmpty {
            try await confirm(Array(state.uploaded.subtracting(state.confirmed)).sorted())
        }

        while state.uploaded.count < state.files.count {
            rounds += 1
            guard rounds <= 3 else {
                throw SharingError(status: 0, code: "upload_rejected", message: "The sharing site kept refusing some files.")
            }
            var queue = state.files.filter { !state.uploaded.contains($0.path) }
                .sorted { Self.order($0.path, primary: state.primaryRendition, renditions: renditions) < Self.order($1.path, primary: state.primaryRendition, renditions: renditions) }
            var remainingInGroup = Dictionary(grouping: queue, by: { Self.group($0.path, renditions: renditions) }).mapValues(\.count)
            var unsaved = 0

            try await withThrowingTaskGroup(of: String.self) { group in
                var running = 0
                while !queue.isEmpty || running > 0 {
                    try Task.checkCancellation()
                    while running < Self.parallelUploads, !queue.isEmpty {
                        let file = queue.removeFirst()
                        if urls[file.path].map({ $0.expiresAt.timeIntervalSinceNow < 120 }) ?? true {
                            let wanted = [file.path] + queue.prefix(Self.urlBatch - 1).map(\.path)
                                .filter { urls[$0].map { $0.expiresAt.timeIntervalSinceNow < 120 } ?? true }
                            for upload in try await client.uploads(videoID: state.videoID, version: state.version, paths: wanted) {
                                urls[upload.path] = upload
                            }
                        }
                        guard let upload = urls[file.path] else {
                            throw SharingError(status: 0, code: "no_upload_url", message: "The sharing site gave no upload address for \(file.path).")
                        }
                        let (client, folder, retryDelay, videoID, version) = (client, folder, retryDelay, state.videoID, state.version)
                        group.addTask {
                            try await Self.put(file.path, upload: upload, client: client, folder: folder, videoID: videoID, version: version,
                                               retryDelay: retryDelay)
                            return file.path
                        }
                        running += 1
                    }
                    guard let done = try await group.next() else { break }
                    running -= 1
                    state.uploaded.insert(done)
                    urls[done] = nil
                    unsaved += 1
                    let key = Self.group(done, renditions: renditions)
                    remainingInGroup[key, default: 1] -= 1
                    if remainingInGroup[key] == 0 {
                        try await confirm(state.files.map(\.path).filter { state.uploaded.contains($0) && !state.confirmed.contains($0) })
                        unsaved = 0
                    } else if unsaved >= 25 {
                        try state.save(to: stateURL)
                        unsaved = 0
                        report()
                    } else {
                        report()
                    }
                }
            }
            let left = state.uploaded.subtracting(state.confirmed)
            if !left.isEmpty || lastCompletion == nil { try await confirm(Array(left).sorted()) }
        }
        if lastCompletion == nil { try await confirm([]) }
        guard let lastCompletion else { throw SharingError(status: 0, code: "bad_answer", message: "The upload didn't finish.") }
        return lastCompletion
    }

    /// One PUT with retries. A refused or expired URL is asked for again.
    static func put(_ path: String, upload: PresignedUpload, client: SharingClient, folder: URL, videoID: String, version: Int,
                    retryDelay: @Sendable (Int) -> Duration) async throws {
        var upload = upload
        var attempt = 0
        let file = path.split(separator: "/").reduce(folder) { $0.appendingPathComponent(String($1)) }
        while true {
            do {
                try await client.put(upload, file: file)
                return
            } catch let error as SharingError {
                attempt += 1
                guard attempt < maxAttempts, error.isTransient || error.status == 403 else { throw error }
                try await Task.sleep(for: retryDelay(attempt))
                if error.status == 403 || upload.expiresAt.timeIntervalSinceNow < 120 {
                    guard let fresh = try await client.uploads(videoID: videoID, version: version, paths: [path]).first else { throw error }
                    upload = fresh
                }
            }
        }
    }
}
