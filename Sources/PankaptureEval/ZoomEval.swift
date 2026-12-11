import AppCore
import AutoEdit
import AVFoundation
import Foundation

// `make eval-zoom` (PRD ZM-8, §11.8): runs smart zoom over labeled recordings
// with each setting, scores the suggestions against where a zoom was wanted
// and where it wasn't, and writes `results/zoom-<date-time>/report.md`.

/// One line of a zoom sample's `zooms.tsv`.
struct ZoomLabel: Equatable, Sendable {
    enum Kind: String, CaseIterable, Sendable {
        /// A moment the viewer needs to see up close.
        case zoom
        /// A moment a zoom would get in the way (the Dock, a long scroll…).
        case noZoom = "no_zoom"
    }

    var range: TimeRange
    var kind: Kind
    var note: String
    /// The note holds "?": reported, not scored.
    var isUnsure: Bool { note.contains("?") }

    static func parse(_ text: String) throws -> [ZoomLabel] {
        try LabelParser.rows(text).map { row in
            guard let kind = Kind(rawValue: row.kind) else {
                let kinds = Kind.allCases.map(\.rawValue).joined(separator: ", ")
                throw LabelParser.ParseError(line: row.line, message: "unknown kind “\(row.kind)” (use \(kinds))")
            }
            return ZoomLabel(range: row.range, kind: kind, note: row.note)
        }
        .sorted { $0.range.start < $1.range.start }
    }
}

/// One labeled recording in `<dir>/zoom/<split>/<name>/`: the recording, its
/// sidecar and pointer file as Pankapture saved them, and `zooms.tsv`.
struct ZoomSample: Sendable {
    var name: String
    var split: String
    var recording: URL
    var sidecar: RecordingSidecar
    var pointer: PointerPath
    var labels: [ZoomLabel]

    var id: String { "\(split)/\(name)" }

    static func load(root: URL, split: String) throws -> [ZoomSample] {
        let splits = split == "all" ? ["dev", "test"] : [split]
        var samples: [ZoomSample] = []
        for split in splits {
            let folder = root.appendingPathComponent("zoom/\(split)", isDirectory: true)
            guard let entries = try? FileManager.default.contentsOfDirectory(
                at: folder, includingPropertiesForKeys: [.isDirectoryKey], options: [.skipsHiddenFiles]
            ) else { continue }
            for directory in entries.sorted(by: { $0.lastPathComponent < $1.lastPathComponent })
            where (try? directory.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true {
                samples.append(try load(directory: directory, split: split))
            }
        }
        guard !samples.isEmpty else {
            let splits = split == "all" ? "{dev,test}" : split
            throw Sample.SampleError(message: "No samples in \(root.appendingPathComponent("zoom").path)/\(splits). See PRD §11.8.")
        }
        return samples
    }

    static func load(directory: URL, split: String) throws -> ZoomSample {
        let name = directory.lastPathComponent
        let files = (try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)) ?? []
        guard let recording = files.filter({ Sample.movieExtensions.contains($0.pathExtension.lowercased()) })
            .min(by: { $0.lastPathComponent < $1.lastPathComponent }) else {
            throw Sample.SampleError(message: "\(name): no recording (.mov or .mp4) in the folder.")
        }
        // Named as in Pankapture's Sidecars folder: "<recording file>.json".
        let sidecarURL = [recording.lastPathComponent + ".json", "sidecar.json"]
            .map { directory.appendingPathComponent($0) }
            .first { FileManager.default.fileExists(atPath: $0.path) }
        guard let sidecarURL, let data = try? Data(contentsOf: sidecarURL) else {
            throw Sample.SampleError(message: "\(name): no sidecar. Copy “\(recording.lastPathComponent).json” from Pankapture's Sidecars folder.")
        }
        let sidecar: RecordingSidecar
        do {
            sidecar = try JSONDecoder().decode(RecordingSidecar.self, from: data)
        } catch {
            throw Sample.SampleError(message: "\(name): the sidecar doesn't read: \(error.localizedDescription)")
        }
        let pointerData = try? Data(contentsOf: directory.appendingPathComponent(recording.lastPathComponent + ".pointer"))
        let pointer = pointerData.map { PointerPath(encoded: $0) } ?? .empty
        guard let text = try? String(contentsOf: directory.appendingPathComponent("zooms.tsv"), encoding: .utf8) else {
            throw Sample.SampleError(message: "\(name): no zooms.tsv.")
        }
        let labels: [ZoomLabel]
        do {
            labels = try ZoomLabel.parse(text)
        } catch {
            throw Sample.SampleError(message: "\(name)/zooms.tsv \(error.localizedDescription)")
        }
        return ZoomSample(name: name, split: split, recording: recording, sidecar: sidecar, pointer: pointer, labels: labels)
    }
}

/// A setting to score.
struct ZoomVariant: Sendable {
    var name: String
    var sensitivity: ZoomSensitivity
    /// Only the clicks, as an older recording has them (ZM-7).
    var clicksOnly = false
    /// Whether clicks are filtered by what changed on screen near them.
    var measuresChange = true

    var slug: String { name.lowercased().replacingOccurrences(of: " ", with: "-") }

    static let all: [ZoomVariant] = [
        ZoomVariant(name: "Balanced", sensitivity: .balanced),
        ZoomVariant(name: "Fewer", sensitivity: .fewer),
        ZoomVariant(name: "More", sensitivity: .more),
        ZoomVariant(name: "Clicks only", sensitivity: .balanced, clicksOnly: true),
        ZoomVariant(name: "Every click", sensitivity: .balanced, clicksOnly: true, measuresChange: false),
    ]

    func activity(_ sample: ZoomSample, change: [Double?]) -> ZoomActivity {
        guard clicksOnly else { return ZoomActivity(sidecar: sample.sidecar, pointer: sample.pointer, clickChange: change) }
        let clicks = sample.sidecar.clicks.map { RecordingSidecar.Click(time: $0.time, location: $0.location, isRightClick: $0.isRightClick) }
        let older = RecordingSidecar(version: 1, videoSize: sample.sidecar.videoSize, duration: sample.sidecar.duration, clicks: clicks)
        return ZoomActivity(sidecar: older, clickChange: measuresChange ? change : [])
    }
}

struct ZoomScore: Sendable {
    var wanted = 0
    var found = 0
    /// Found moments covered by more than one zoom (ZM-2).
    var split = 0
    var avoid = 0
    var wrong = 0
    var zooms = 0
    /// Zooms that cover some of a wanted moment.
    var onTarget = 0
    /// How long before each found moment its zoom started, seconds.
    var leads: [Double] = []
    var missed: [ZoomLabel] = []
    var wrongly: [ZoomLabel] = []
    var extra: [TimeRange] = []

    mutating func add(_ other: ZoomScore) {
        wanted += other.wanted
        found += other.found
        split += other.split
        avoid += other.avoid
        wrong += other.wrong
        zooms += other.zooms
        onTarget += other.onTarget
        leads += other.leads
    }

    var foundShare: Double? { wanted > 0 ? Double(found) / Double(wanted) : nil }
    var wrongShare: Double? { avoid > 0 ? Double(wrong) / Double(avoid) : nil }
    var onTargetShare: Double? { zooms > 0 ? Double(onTarget) / Double(zooms) : nil }
    var medianLead: Double? {
        guard !leads.isEmpty else { return nil }
        let sorted = leads.sorted()
        let middle = sorted.count / 2
        return sorted.count % 2 == 1 ? sorted[middle] : (sorted[middle - 1] + sorted[middle]) / 2
    }
}

enum ZoomScorer {
    /// A wanted moment is found when zooms cover at least this share of it.
    static let foundCoverage = 0.5
    /// A moment to avoid is zoomed into when zooms cover more than this share.
    static let wrongCoverage = 0.25

    static func score(zooms: [TimeRange], labels: [ZoomLabel]) -> ZoomScore {
        var score = ZoomScore()
        let scored = labels.filter { !$0.isUnsure }
        let wanted = scored.filter { $0.kind == .zoom }
        score.zooms = zooms.count
        for label in wanted {
            score.wanted += 1
            let covering = zooms.filter { $0.overlaps(label.range) }
            if coverage(of: label.range, by: covering) >= foundCoverage {
                score.found += 1
                if covering.count > 1 { score.split += 1 }
                if let first = covering.min(by: { $0.start < $1.start }) { score.leads.append(label.range.start - first.start) }
            } else {
                score.missed.append(label)
            }
        }
        for label in scored where label.kind == .noZoom {
            score.avoid += 1
            if coverage(of: label.range, by: zooms) > wrongCoverage {
                score.wrong += 1
                score.wrongly.append(label)
            }
        }
        for zoom in zooms {
            if wanted.contains(where: { $0.range.overlaps(zoom) }) {
                score.onTarget += 1
            } else {
                score.extra.append(zoom)
            }
        }
        return score
    }

    /// Share of `range` covered by the union of `zooms`.
    static func coverage(of range: TimeRange, by zooms: [TimeRange]) -> Double {
        guard range.duration > 0 else { return 0 }
        var covered = 0.0
        var reach = range.start
        for zoom in zooms.sorted(by: { $0.start < $1.start }) {
            let start = max(zoom.start, reach)
            let end = min(zoom.end, range.end)
            if end > start {
                covered += end - start
                reach = end
            }
        }
        return covered / range.duration
    }
}

struct ZoomEvalOptions {
    var directory: URL
    var split: String
    var only: String?

    static let usage = """
    Usage: pankapture-eval zoom --dir <folder> [--split dev|test|all] [--only <name>]

      --dir    Folder with zoom/dev, zoom/test (default: $EVAL_DIR or ~/PankaptureEval)
      --split  dev (default), test, or all
      --only   Only samples whose folder name contains this
    """

    /// `nil` when only help was asked for.
    static func parse(_ arguments: [String], environment: [String: String]) throws -> ZoomEvalOptions? {
        var values: [String: String] = [:]
        var index = 0
        while index < arguments.count {
            let argument = arguments[index]
            if argument == "--help" || argument == "-h" {
                print(usage)
                return nil
            }
            guard argument.hasPrefix("--"), index + 1 < arguments.count else {
                throw Options.UsageError(message: "Unexpected “\(argument)”.\n\n\(usage)")
            }
            values[String(argument.dropFirst(2))] = arguments[index + 1]
            index += 2
        }
        let path = values["dir"].flatMap { $0.isEmpty ? nil : $0 } ?? environment["EVAL_DIR"] ?? "~/PankaptureEval"
        let split = values["split"] ?? "dev"
        guard ["dev", "test", "all"].contains(split) else { throw Options.UsageError(message: "--split must be dev, test, or all.") }
        return ZoomEvalOptions(
            directory: URL(fileURLWithPath: (path as NSString).expandingTildeInPath, isDirectory: true),
            split: split,
            only: values["only"].flatMap { $0.isEmpty ? nil : $0 }
        )
    }
}

struct ZoomEvaluation {
    var options: ZoomEvalOptions

    func run() async throws {
        var samples = try ZoomSample.load(root: options.directory, split: options.split)
        if let only = options.only { samples = samples.filter { $0.name.contains(only) } }
        guard !samples.isEmpty else { throw Options.UsageError(message: "No samples match --only \(options.only ?? "").") }
        let started = Date()
        let output = options.directory.appendingPathComponent("results/zoom-\(EvalFiles.stamp(started))", isDirectory: true)
        try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
        print("Smart zoom evaluation: \(samples.count) samples (\(options.split))")

        var totals = Array(repeating: ZoomScore(), count: ZoomVariant.all.count)
        var perSample: [(sample: ZoomSample, scores: [ZoomScore])] = []
        for sample in samples {
            let log = sample.sidecar.hasActivityLog ? "activity log" : "clicks only"
            print("• \(sample.id): \(sample.sidecar.clicks.count) clicks (\(log)), \(sample.labels.count) labels; measuring screen changes…")
            let change = await ClickChangeProbe.measure(asset: AVURLAsset(url: sample.recording), clicks: sample.sidecar.clicks)
            var scores: [ZoomScore] = []
            for (index, variant) in ZoomVariant.all.enumerated() {
                let zooms = SmartZoomSuggester(sensitivity: variant.sensitivity)
                    .suggest(variant.activity(sample, change: change), sourceDuration: sample.sidecar.duration)
                    .map(\.range)
                let score = ZoomScorer.score(zooms: zooms, labels: sample.labels)
                scores.append(score)
                totals[index].add(score)
                let file = output.appendingPathComponent("\(variant.slug)/\(sample.split)-\(sample.name).tsv")
                try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
                try Self.tsv(zooms).write(to: file, atomically: true, encoding: .utf8)
            }
            perSample.append((sample, scores))
        }

        let report = Self.markdown(date: started, split: options.split, totals: totals, perSample: perSample)
        try report.write(to: output.appendingPathComponent("report.md"), atomically: true, encoding: .utf8)
        print("\nSummary")
        for (variant, total) in zip(ZoomVariant.all, totals) {
            print("  \(variant.name): found \(ReportWriter.percent(total.foundShare)), zoomed where it shouldn't \(ReportWriter.percent(total.wrongShare)), on target \(ReportWriter.percent(total.onTargetShare)), \(total.zooms) zooms")
        }
        print("\nReport: \(output.appendingPathComponent("report.md").path)")
    }

    /// Suggestions in `zooms.tsv` format, to compare with the labels.
    static func tsv(_ zooms: [TimeRange]) -> String {
        (["start\tend\tkind\tnote"] + zooms.map { "\(LabelParser.format($0.start))\t\(LabelParser.format($0.end))\tzoom\t" })
            .joined(separator: "\n") + "\n"
    }

    static func markdown(date: Date, split: String, totals: [ZoomScore], perSample: [(sample: ZoomSample, scores: [ZoomScore])]) -> String {
        var lines = [
            "# Smart zoom evaluation",
            "",
            "\(date.formatted(date: .abbreviated, time: .shortened)) · \(perSample.count) samples (\(split))",
            "",
            "| Setting | Found | Zoomed where it shouldn't | On target | Split | Median lead | Zooms |",
            "|---|---|---|---|---|---|---|",
        ]
        for (variant, total) in zip(ZoomVariant.all, totals) {
            let lead = total.medianLead.map { String(format: "%.1f s", $0) } ?? "—"
            lines.append(
                "| \(variant.name) | \(ReportWriter.percent(total.foundShare)) (\(total.found)/\(total.wanted)) "
                    + "| \(ReportWriter.percent(total.wrongShare)) (\(total.wrong)/\(total.avoid)) "
                    + "| \(ReportWriter.percent(total.onTargetShare)) | \(total.split) | \(lead) | \(total.zooms) |"
            )
        }
        lines += [
            "",
            "- **Found:** `zoom` labels that zooms cover by at least half.",
            "- **Zoomed where it shouldn't:** `no_zoom` labels that zooms cover by more than a quarter.",
            "- **On target:** zooms that cover some of a `zoom` label; the rest are listed per sample as extra.",
            "- **Split:** found moments covered by more than one zoom (ZM-2 wants one).",
            "- **Median lead:** how long before a found moment its zoom starts (ZM-4 aims for about 0.5 s).",
            "- **Clicks only** scores each recording as an older one (clicks, nothing else) would be; **Every click** also skips the screen-change check.",
            "",
            "## Per sample (Balanced)",
        ]
        for (sample, scores) in perSample {
            guard let score = scores.first else { continue }
            lines += ["", "### \(sample.id)", ""]
            lines.append("Found \(score.found)/\(score.wanted), zoomed where it shouldn't \(score.wrong)/\(score.avoid), \(score.zooms) zooms.")
            for label in score.missed { lines.append("- Missed \(Scorer.span(label.range)) \(Scorer.quoted(label.note))") }
            for label in score.wrongly { lines.append("- Zoomed in \(Scorer.span(label.range)) \(Scorer.quoted(label.note))") }
            for zoom in score.extra { lines.append("- Extra zoom \(Scorer.span(zoom))") }
        }
        return lines.joined(separator: "\n") + "\n"
    }
}

/// Where the evaluations write.
enum EvalFiles {
    static func write<T: Encodable>(_ value: T, to url: URL) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try encoder.encode(value).write(to: url, options: .atomic)
    }

    static func stamp(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd-HHmmss"
        return formatter.string(from: date)
    }
}
