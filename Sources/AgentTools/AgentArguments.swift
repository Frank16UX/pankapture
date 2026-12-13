import AppCore
import CoreGraphics
import Foundation

/// A tool call's arguments, checked against the tool's input schema before
/// anything changes (AG-7), with typed accessors for the tool's code.
public struct AgentArguments: Sendable {
    public let json: JSONValue

    public init(_ json: JSONValue) {
        self.json = json
    }

    /// Checks `json` against `tool`'s schema: required fields, no unknown
    /// fields, types, choices and bounds. The message names the field.
    public static func checked(_ json: JSONValue, for tool: AgentTool) throws -> AgentArguments {
        let value: JSONValue = json == .null ? [:] : json
        try validate(value, against: tool.inputSchema, at: "")
        return AgentArguments(value)
    }

    // MARK: Accessors (after `checked`, types and bounds are already right)

    public func has(_ key: String) -> Bool { json[key] != nil && json[key] != .null }

    public func string(_ key: String) -> String? { json[key]?.stringValue }

    public func requiredString(_ key: String) throws -> String {
        guard let value = string(key) else { throw AgentError.invalid(key, "is required.") }
        return value
    }

    public func number(_ key: String) -> Double? { json[key]?.numberValue }

    public func requiredNumber(_ key: String) throws -> Double {
        guard let value = number(key) else { throw AgentError.invalid(key, "is required.") }
        return value
    }

    /// Clamped, so a huge number is out of range rather than a crash.
    public func integer(_ key: String) -> Int? { number(key)?.clampedInt }

    public func bool(_ key: String) -> Bool? { json[key]?.boolValue }

    public func array(_ key: String) -> [JSONValue]? { json[key]?.arrayValue }

    public func object(_ key: String) -> AgentArguments? {
        guard let value = json[key], value.objectValue != nil else { return nil }
        return AgentArguments(value)
    }

    /// A `{start, end}` range with `start < end`.
    public func range(_ key: String) throws -> (start: Double, end: Double)? {
        guard let value = json[key] else { return nil }
        return try Self.range(value, at: key)
    }

    public static func range(_ value: JSONValue, at field: String) throws -> (start: Double, end: Double) {
        guard let start = value["start"]?.numberValue, let end = value["end"]?.numberValue else {
            throw AgentError.invalid(field, "needs start and end.")
        }
        guard end > start else { throw AgentError.invalid(field, "end (\(end.agentText) s) must be after start (\(start.agentText) s).") }
        return (start, end)
    }

    public func point(_ key: String) -> CGPoint? {
        guard let value = json[key], let x = value["x"]?.numberValue, let y = value["y"]?.numberValue else { return nil }
        return CGPoint(x: x, y: y)
    }

    /// `#RRGGBB` as red, green and blue in 0…1.
    public func color(_ key: String) throws -> (red: Double, green: Double, blue: Double)? {
        guard let text = string(key) else { return nil }
        let hex = text.hasPrefix("#") ? String(text.dropFirst()) : text
        guard hex.count == 6, let value = UInt32(hex, radix: 16) else { throw AgentError.invalid(key, "use #RRGGBB, like #1E90FF.") }
        return (Double((value >> 16) & 0xFF) / 255, Double((value >> 8) & 0xFF) / 255, Double(value & 0xFF) / 255)
    }

    // MARK: Validation (the subset of JSON Schema the catalog uses)

    static func validate(_ value: JSONValue, against schema: JSONValue, at path: String) throws {
        let field = path.isEmpty ? "arguments" : path
        switch schema["type"]?.stringValue {
        case "object":
            guard let pairs = value.objectValue else { throw AgentError.invalid(field, "must be an object.") }
            let properties = schema["properties"]?.objectValue ?? []
            for required in schema["required"]?.arrayValue?.compactMap(\.stringValue) ?? [] where value[required] == nil {
                throw AgentError.invalid(join(path, required), "is required.")
            }
            for (key, item) in pairs {
                guard let property = properties.first(where: { $0.key == key })?.value else {
                    let known = properties.map(\.key).joined(separator: ", ")
                    throw AgentError.invalid(join(path, key), "isn't an option here. Options: \(known).")
                }
                try validate(item, against: property, at: join(path, key))
            }
        case "array":
            guard let items = value.arrayValue else { throw AgentError.invalid(field, "must be a list.") }
            if let minimum = schema["minItems"]?.numberValue, Double(items.count) < minimum {
                throw AgentError.invalid(field, "needs at least \(Int(minimum)) item(s).")
            }
            if let itemSchema = schema["items"] {
                for (index, item) in items.enumerated() { try validate(item, against: itemSchema, at: "\(field)[\(index)]") }
            }
        case "string":
            guard let text = value.stringValue else { throw AgentError.invalid(field, "must be text.") }
            if let choices = schema["enum"]?.arrayValue?.compactMap(\.stringValue), !choices.contains(text) {
                throw AgentError.invalid(field, "“\(text)” isn't one of \(choices.joined(separator: ", ")).")
            }
        case "number", "integer":
            guard let number = value.numberValue, number.isFinite else { throw AgentError.invalid(field, "must be a number.") }
            if schema["type"]?.stringValue == "integer", number != number.rounded() {
                throw AgentError.invalid(field, "must be a whole number.")
            }
            if let minimum = schema["minimum"]?.numberValue, number < minimum {
                throw AgentError(.outOfRange, "\(field): \(number.agentText) is below the minimum, \(minimum.agentText).")
            }
            if let maximum = schema["maximum"]?.numberValue, number > maximum {
                throw AgentError(.outOfRange, "\(field): \(number.agentText) is above the maximum, \(maximum.agentText).")
            }
        case "boolean":
            guard value.boolValue != nil else { throw AgentError.invalid(field, "must be true or false.") }
        default:
            break
        }
    }

    private static func join(_ path: String, _ key: String) -> String { path.isEmpty ? key : "\(path).\(key)" }
}

extension Double {
    /// Seconds and other numbers as an agent reads them: at most 3 decimals.
    public var agentText: String {
        let rounded = (self * 1000).rounded() / 1000
        // Agents can send any number; past 1e15 it's written as a Double
        // (`Int64(_:)` traps outside its range).
        return rounded == rounded.rounded() && abs(rounded) < 1e15 ? String(Int64(rounded)) : String(rounded)
    }

    /// The number as an `Int`, toward zero, clamped to `Int`'s range; 0
    /// when it isn't a number. `Int(_:)` traps on what an agent may send.
    public var clampedInt: Int {
        guard !isNaN else { return 0 }
        if self >= Double(Int.max) { return .max }
        if self <= Double(Int.min) { return .min }
        return Int(self)
    }

    /// A time as the editor shows it, like 4:58 or 1:02:03.
    public var clockText: String {
        let total = max(0, self).rounded(.down).clampedInt
        let hours = total / 3600, minutes = (total % 3600) / 60, seconds = total % 60
        return hours > 0 ? String(format: "%d:%02d:%02d", hours, minutes, seconds) : String(format: "%d:%02d", minutes, seconds)
    }
}
