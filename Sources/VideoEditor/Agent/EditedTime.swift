import AgentTools
import AppCore
import Foundation

/// Times as an agent sees them, seconds on the **edited** timeline (what
/// the playhead and the exported video show), converted to and from the
/// project's source seconds in this one place (ADR-52).
struct EditedTime {
    let timeline: Timeline

    init(_ timeline: Timeline) {
        self.timeline = timeline
    }

    var duration: Double { timeline.outputDuration }

    /// The source moment shown at edited `time`. At a join, the footage
    /// after it.
    func source(_ time: Double, field: String) throws -> Double {
        try check(time, field: field)
        return timeline.sourceTime(forOutput: min(time, duration))
    }

    /// The source moment where an edited range ending at `time` ends. At a
    /// join, the end of the footage before it, not the start of the next.
    func sourceEnd(_ time: Double, field: String) throws -> Double {
        try check(time, field: field)
        guard let segment = timeline.segments.last(where: { $0.outputStart < time - 1e-9 }) else {
            return timeline.segments.first?.source.start ?? 0
        }
        let into = min(time, segment.outputEnd) - segment.outputStart
        return segment.source.start + into * segment.rate
    }

    /// The source span an edited range plays: from its first to its last
    /// moment, footage cut between them included.
    func sourceSpan(_ range: (start: Double, end: Double), field: String) throws -> TimeRange {
        let start = try source(range.start, field: "\(field).start")
        let end = try sourceEnd(range.end, field: "\(field).end")
        guard end > start + 1e-6 else { throw AgentError.invalid(field, "covers no footage.") }
        return TimeRange(start: start, end: end)
    }

    /// The pieces of footage an edited range plays, one per kept part.
    func sourcePieces(_ range: (start: Double, end: Double), field: String) throws -> [TimeRange] {
        try check(range.start, field: "\(field).start")
        try check(range.end, field: "\(field).end")
        return timeline.segments.compactMap { segment in
            let start = max(range.start, segment.outputStart)
            let end = min(range.end, segment.outputEnd)
            guard end - start > 1e-9 else { return nil }
            return TimeRange(start: segment.source.start + (start - segment.outputStart) * segment.rate,
                             end: segment.source.start + (end - segment.outputStart) * segment.rate)
        }
    }

    /// Edited seconds where source `time` plays; a removed moment snaps to
    /// the footage after it.
    func edited(_ time: Double) -> Double {
        timeline.nearestOutputTime(forSource: time)
    }

    /// A source range as an edited `{start, end}`, or `nil` when none of
    /// it plays.
    func edited(_ range: TimeRange) -> JSONValue? {
        let start = edited(range.start)
        let end = edited(range.end)
        guard end > start + 1e-6 else { return nil }
        return ["start": .number(start.rounded3), "end": .number(end.rounded3)]
    }

    private func check(_ time: Double, field: String) throws {
        guard time >= 0, time <= duration + 1e-3 else {
            throw AgentError(.outOfRange, "\(field): \(time.agentText) s is past the end of the edited video (\(duration.agentText) s).")
        }
    }
}

extension Double {
    /// Rounded to milliseconds, for answers.
    var rounded3: Double { (self * 1000).rounded() / 1000 }
}
