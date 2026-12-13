import Foundation

// The owner's API, version 1 (SHARING §6). These types mirror the site's
// `web/src/lib/api/contract.ts`; the JSON fixtures in `web/test/fixtures/api/`
// are decoded by both sides' tests (ADR-55).

public enum VideoAccess: String, Codable, Sendable, CaseIterable {
    /// Anyone with the link.
    case link
    /// Only people with a personal link.
    case invited
}

public struct SharedChapter: Codable, Hashable, Sendable {
    /// Edited seconds.
    public var start: Double
    public var title: String
    public var description: String

    public init(start: Double, title: String, description: String = "") {
        self.start = start
        self.title = title
        self.description = description
    }
}

public struct SharedVideo: Codable, Hashable, Sendable {
    public enum Status: String, Codable, Sendable {
        case processing, ready
    }

    public var id: String
    public var slug: String
    public var url: String
    public var title: String
    public var summary: String
    public var duration: Double
    public var width: Double
    public var height: Double
    public var access: VideoAccess
    public var hasPassword: Bool
    public var expiresAt: Date?
    public var allowDownload: Bool
    public var allowComments: Bool
    public var status: Status
    public var activeVersion: Int?
    public var latestVersion: Int?
    public var chapters: [SharedChapter]
    public var createdAt: Date
    public var updatedAt: Date
}

public struct VideoCreateRequest: Encodable, Sendable {
    public var title: String
    public var summary: String
    public var duration: Double
    public var width: Int
    public var height: Int
    public var access: VideoAccess
    public var password: String?
    public var expiresAt: Date?
    public var allowDownload: Bool
    public var allowComments: Bool

    public init(title: String, summary: String = "", duration: Double, width: Int, height: Int, access: VideoAccess = .link,
                password: String? = nil, expiresAt: Date? = nil, allowDownload: Bool = false, allowComments: Bool = true) {
        self.title = title
        self.summary = summary
        self.duration = duration
        self.width = width
        self.height = height
        self.access = access
        self.password = password
        self.expiresAt = expiresAt
        self.allowDownload = allowDownload
        self.allowComments = allowComments
    }

    // Nulls are sent rather than left out; the site treats both the same.
    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(title, forKey: .title)
        try container.encode(summary, forKey: .summary)
        try container.encode(duration, forKey: .duration)
        try container.encode(width, forKey: .width)
        try container.encode(height, forKey: .height)
        try container.encode(access, forKey: .access)
        try container.encode(password, forKey: .password)
        try container.encode(expiresAt, forKey: .expiresAt)
        try container.encode(allowDownload, forKey: .allowDownload)
        try container.encode(allowComments, forKey: .allowComments)
    }

    enum CodingKeys: String, CodingKey {
        case title, summary, duration, width, height, access, password, expiresAt, allowDownload, allowComments
    }
}

/// A partial update: only the fields set are sent. A double optional sends
/// `null` (remove it) when its inner value is nil.
public struct VideoPatch: Encodable, Sendable {
    public var title: String?
    public var summary: String?
    public var chapters: [SharedChapter]?
    public var access: VideoAccess?
    public var password: String??
    public var expiresAt: Date??
    public var allowDownload: Bool?
    public var allowComments: Bool?

    public init(title: String? = nil, summary: String? = nil, chapters: [SharedChapter]? = nil, access: VideoAccess? = nil,
                password: String?? = nil, expiresAt: Date?? = nil, allowDownload: Bool? = nil, allowComments: Bool? = nil) {
        self.title = title
        self.summary = summary
        self.chapters = chapters
        self.access = access
        self.password = password
        self.expiresAt = expiresAt
        self.allowDownload = allowDownload
        self.allowComments = allowComments
    }

    public var isEmpty: Bool {
        title == nil && summary == nil && chapters == nil && access == nil && password == nil && expiresAt == nil
            && allowDownload == nil && allowComments == nil
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encodeIfPresent(title, forKey: .title)
        try container.encodeIfPresent(summary, forKey: .summary)
        try container.encodeIfPresent(chapters, forKey: .chapters)
        try container.encodeIfPresent(access, forKey: .access)
        if let password { try container.encode(password, forKey: .password) }
        if let expiresAt { try container.encode(expiresAt, forKey: .expiresAt) }
        try container.encodeIfPresent(allowDownload, forKey: .allowDownload)
        try container.encodeIfPresent(allowComments, forKey: .allowComments)
    }

    enum CodingKeys: String, CodingKey {
        case title, summary, chapters, access, password, expiresAt, allowDownload, allowComments
    }
}

/// What a version holds (`POST /videos/:id/versions`).
public struct ShareManifest: Codable, Hashable, Sendable {
    public struct Rendition: Codable, Hashable, Sendable {
        public var name: String
        public var width: Int
        public var height: Int
        public var frameRate: Double
        public var bandwidth: Int
        public var averageBandwidth: Int
        public var codecs: String
        /// "1080p/index.m3u8"
        public var playlist: String
        public var segments: Int

        public init(name: String, width: Int, height: Int, frameRate: Double, bandwidth: Int, averageBandwidth: Int,
                    codecs: String, playlist: String, segments: Int) {
            self.name = name
            self.width = width
            self.height = height
            self.frameRate = frameRate
            self.bandwidth = bandwidth
            self.averageBandwidth = averageBandwidth
            self.codecs = codecs
            self.playlist = playlist
            self.segments = segments
        }
    }

    public struct Caption: Codable, Hashable, Sendable {
        /// BCP 47 with a lowercase language: "en", "es-419".
        public var language: String
        public var label: String
        public var path: String

        public init(language: String, label: String, path: String) {
            self.language = language
            self.label = label
            self.path = path
        }
    }

    public struct File: Codable, Hashable, Sendable {
        public var path: String
        public var size: Int64
        /// Lowercase hex.
        public var sha256: String

        public init(path: String, size: Int64, sha256: String) {
            self.path = path
            self.size = size
            self.sha256 = sha256
        }
    }

    public var renditions: [Rendition]
    public var captions: [Caption]
    public var chapters: [SharedChapter]
    public var files: [File]

    public init(renditions: [Rendition], captions: [Caption] = [], chapters: [SharedChapter] = [], files: [File]) {
        self.renditions = renditions
        self.captions = captions
        self.chapters = chapters
        self.files = files
    }
}

public struct PresignedUpload: Codable, Hashable, Sendable {
    public var path: String
    public var url: URL
    public var method: String
    public var headers: [String: String]
    public var expiresAt: Date

    public init(path: String, url: URL, method: String = "PUT", headers: [String: String] = [:], expiresAt: Date) {
        self.path = path
        self.url = url
        self.method = method
        self.headers = headers
        self.expiresAt = expiresAt
    }
}

public enum VersionStatus: String, Codable, Sendable {
    case uploading, ready, retired
}

public struct VersionCreated: Decodable, Sendable {
    public var version: Int
    public var status: VersionStatus
    public var uploads: [PresignedUpload]
    /// Files still without an upload URL: ask for them with `uploads(…)`.
    public var remaining: Int
}

public struct VersionCompletion: Decodable, Sendable {
    public struct RenditionState: Decodable, Sendable {
        public var name: String
        public var ready: Bool
    }

    public struct Rejection: Decodable, Sendable {
        public enum Reason: String, Decodable, Sendable {
            case unknownPath = "unknown_path"
            case missing
            case sizeMismatch = "size_mismatch"
        }

        public var path: String
        public var reason: Reason
    }

    public var version: Int
    public var status: VersionStatus
    /// Whether viewers get this version now.
    public var active: Bool
    public var renditions: [RenditionState]
    public var uploaded: Int
    public var total: Int
    public var rejected: [Rejection]
}

public struct SharedInvite: Codable, Hashable, Sendable {
    public var id: String
    public var name: String
    public var note: String
    public var url: String
    public var createdAt: Date
    public var revoked: Bool
}

public struct SharedComment: Codable, Hashable, Sendable, Identifiable {
    public var id: String
    public var videoId: String
    public var version: Int
    public var parentId: String?
    public var authorName: String
    public var isOwner: Bool
    public var invited: Bool
    /// Seconds into the video.
    public var time: Double
    public var body: String
    public var createdAt: Date
}

public struct CommentPage: Decodable, Sendable {
    public var comments: [SharedComment]
    /// Pass as `since` next time to get only newer comments.
    public var serverTime: Date
}

public struct DeviceRegistration: Decodable, Sendable {
    public struct Device: Decodable, Sendable {
        public var id: String
        public var name: String
        public var createdAt: Date
    }

    public var device: Device
    /// Shown once; the site keeps only its hash.
    public var token: String
}

/// An error the site answered with, or a transport failure.
public struct SharingError: LocalizedError, Sendable, Equatable {
    public struct Issue: Decodable, Sendable, Equatable {
        public var path: String
        public var message: String
    }

    /// HTTP status, or 0 when the site couldn't be reached.
    public var status: Int
    /// "unauthorized", "not_found", "invalid_request", …
    public var code: String
    public var message: String
    public var issues: [Issue]

    public init(status: Int, code: String, message: String, issues: [Issue] = []) {
        self.status = status
        self.code = code
        self.message = message
        self.issues = issues
    }

    public var errorDescription: String? {
        guard let issue = issues.first else { return message }
        return "\(message) (\(issue.path): \(issue.message))"
    }

    /// The device token is missing, wrong or revoked: sign in again.
    public var needsSignIn: Bool { status == 401 }
    /// Worth trying again later.
    public var isTransient: Bool { status == 0 || status == 408 || status == 429 || status >= 500 }

    public static let notSignedIn = SharingError(status: 401, code: "unauthorized", message: "Sign in to your sharing site in Settings ▸ Sharing.")
}

struct ErrorBody: Decodable {
    struct Detail: Decodable {
        var code: String
        var message: String
        var issues: [SharingError.Issue]?
    }

    var error: Detail
}

enum SharingJSON {
    private static let fractional = Date.ISO8601FormatStyle(includingFractionalSeconds: true)
    private static let whole = Date.ISO8601FormatStyle()

    /// ISO 8601 with or without fractional seconds, as the site writes them.
    static func decoder() -> JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .custom { decoder in
            let text = try decoder.singleValueContainer().decode(String.self)
            if let date = parseDate(text) { return date }
            throw DecodingError.dataCorrupted(.init(codingPath: decoder.codingPath, debugDescription: "Not an ISO 8601 date: \(text)"))
        }
        return decoder
    }

    static func encoder() -> JSONEncoder {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .custom { date, encoder in
            var container = encoder.singleValueContainer()
            try container.encode(formatDate(date))
        }
        encoder.outputFormatting = [.sortedKeys]
        return encoder
    }

    static func parseDate(_ text: String) -> Date? {
        (try? fractional.parse(text)) ?? (try? whole.parse(text))
    }

    static func formatDate(_ date: Date) -> String { fractional.format(date) }
}
