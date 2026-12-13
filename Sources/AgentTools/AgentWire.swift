import AppCore
import Foundation

// The messages between `pankapture-mcp` and the app (ADR-52). One socket
// connection per tool call: the helper sends a `call`, the app answers with
// any number of `progress` messages and then one `result`.

/// A refusal or failure an agent can act on (AG-7): a code and a plain sentence.
public struct AgentError: Error, Sendable, Equatable {
    public enum Code: String, Sendable, CaseIterable {
        case notFound = "not_found"
        case invalidArgument = "invalid_argument"
        case outOfRange = "out_of_range"
        case unsupported
        case busy
        case stopped
        case declined
        case notEnabled = "not_enabled"
        case appUnavailable = "app_unavailable"
        case failed
    }

    public var code: Code
    public var message: String

    public init(_ code: Code, _ message: String) {
        self.code = code
        self.message = message
    }

    public static func invalid(_ field: String, _ problem: String) -> AgentError {
        AgentError(.invalidArgument, "\(field): \(problem)")
    }
}

public struct AgentImage: Sendable, Equatable {
    public var data: Data
    public var mimeType: String

    public init(png data: Data) {
        self.data = data
        self.mimeType = "image/png"
    }

    public init(data: Data, mimeType: String) {
        self.data = data
        self.mimeType = mimeType
    }
}

/// What a tool call returns: a one-line summary for people, structured
/// data for the agent, and any images (frames, contact sheets).
public struct AgentToolResult: Sendable, Equatable {
    public var summary: String
    public var structured: JSONValue?
    public var images: [AgentImage]
    public var error: AgentError?

    public init(_ summary: String, structured: JSONValue? = nil, images: [AgentImage] = []) {
        self.summary = summary
        self.structured = structured
        self.images = images
        self.error = nil
    }

    public init(error: AgentError) {
        self.summary = error.message
        self.structured = ["error": .string(error.code.rawValue), "message": .string(error.message)]
        self.images = []
        self.error = error
    }

    public var isError: Bool { error != nil }
}

public struct AgentProgress: Sendable, Equatable {
    public var progress: Double
    public var total: Double?
    public var message: String?

    public init(progress: Double, total: Double? = nil, message: String? = nil) {
        self.progress = progress
        self.total = total
        self.message = message
    }
}

/// A tool call as it crosses the socket.
public struct AgentCall: Sendable, Equatable {
    public var tool: String
    public var arguments: JSONValue
    /// The client asked for progress notifications.
    public var wantsProgress: Bool

    public init(tool: String, arguments: JSONValue = [:], wantsProgress: Bool = false) {
        self.tool = tool
        self.arguments = arguments
        self.wantsProgress = wantsProgress
    }
}

/// One message on the socket.
public enum AgentMessage: Sendable, Equatable {
    case call(AgentCall)
    case progress(AgentProgress)
    case result(AgentToolResult)

    public var json: JSONValue {
        switch self {
        case .call(let call):
            return ["type": "call", "tool": .string(call.tool), "arguments": call.arguments, "progress": .bool(call.wantsProgress)]
        case .progress(let progress):
            var value: JSONValue = ["type": "progress", "progress": .number(progress.progress)]
            if let total = progress.total { value = value.setting("total", to: .number(total)) }
            if let message = progress.message { value = value.setting("message", to: .string(message)) }
            return value
        case .result(let result):
            var value: JSONValue = ["type": "result", "summary": .string(result.summary)]
            if let structured = result.structured { value = value.setting("structured", to: structured) }
            if !result.images.isEmpty {
                value = value.setting("images", to: .array(result.images.map {
                    ["mimeType": .string($0.mimeType), "data": .string($0.data.base64EncodedString())]
                }))
            }
            if let error = result.error {
                value = value.setting("error", to: ["code": .string(error.code.rawValue), "message": .string(error.message)])
            }
            return value
        }
    }

    public init(json: JSONValue) throws {
        switch json["type"]?.stringValue {
        case "call":
            guard let tool = json["tool"]?.stringValue else { throw AgentError(.invalidArgument, "A call needs a tool name.") }
            self = .call(AgentCall(tool: tool, arguments: json["arguments"] ?? [:], wantsProgress: json["progress"]?.boolValue ?? false))
        case "progress":
            self = .progress(AgentProgress(
                progress: json["progress"]?.numberValue ?? 0,
                total: json["total"]?.numberValue,
                message: json["message"]?.stringValue
            ))
        case "result":
            var result = AgentToolResult(json["summary"]?.stringValue ?? "", structured: json["structured"])
            result.images = (json["images"]?.arrayValue ?? []).compactMap { image in
                guard let text = image["data"]?.stringValue, let data = Data(base64Encoded: text) else { return nil }
                return AgentImage(data: data, mimeType: image["mimeType"]?.stringValue ?? "image/png")
            }
            if let error = json["error"], let code = error["code"]?.stringValue.flatMap(AgentError.Code.init(rawValue:)) {
                result.error = AgentError(code, error["message"]?.stringValue ?? result.summary)
            }
            self = .result(result)
        default:
            throw AgentError(.invalidArgument, "Unknown message.")
        }
    }
}

extension JSONValue {
    public var boolValue: Bool? {
        if case .bool(let value) = self { return value }
        return nil
    }

    public var objectValue: [(key: String, value: JSONValue)]? {
        if case .object(let pairs) = self { return pairs }
        return nil
    }
}
