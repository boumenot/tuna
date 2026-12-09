import Foundation
import SwiftProtobuf
import TunaContract

/// A finished job's context and captured output (C20), shared with the
/// Windows monitor and the CLI through `docs/design/monitor/output-status.json`.
public enum JobOutput {
    /// How many trailing records the inspector requests.
    public static let tailLines: UInt32 = 20
    /// The largest page the broker serves.
    public static let pageLimit: UInt32 = 10_000

    public static let viewerNote =
        "Times are receive times, not program write times. Local/UTC use capture start + elapsed. "
        + "Child buffering can delay output; clock changes during capture are not reflected. Cross-stream order is approximate. "
        + "The skipped marker describes all omitted output, even when filtering."

    public enum Load: Equatable, Sendable {
        case idle
        case loading
        case available
        /// The broker predates `GetJobOutput`.
        case unsupported
        case unavailable(String)
    }

    public enum Filter: String, CaseIterable, Sendable {
        case all
        case stdout
        case stderr

        public var title: String {
            switch self {
            case .all: "All output"
            case .stdout: "stdout"
            case .stderr: "stderr"
            }
        }
    }

    public struct ContextItem: Equatable, Sendable {
        public let label: String
        public let value: String
    }

    /// One output line: consecutive records of a stream that did not end
    /// their line are joined.
    public struct Line: Equatable, Identifiable, Sendable {
        public let id: UInt64
        public let stderr: Bool
        public let elapsed: String
        public let text: String
        public var at: Google_Protobuf_Timestamp?
        public var startedAt: Google_Protobuf_Timestamp?
        public var spans: [AnsiOutput.Span] = []
    }

    public enum TimestampMode: String, CaseIterable, Sendable {
        case off, elapsed, local, utc

        public var title: String {
            switch self {
            case .off: "Off"
            case .elapsed: "Elapsed"
            case .local: "Local"
            case .utc: "UTC"
            }
        }
    }

    public struct TimestampLabel: Equatable, Sendable {
        public let text: String?
        public let tooltip: String?
    }

    public static func timestamp(
        _ line: Line, mode: TimestampMode, previous: Line? = nil, timeZone: TimeZone = .current
    ) -> TimestampLabel {
        guard let at = line.at else {
            return TimestampLabel(
                text: mode == .off ? nil : mode == .elapsed ? line.elapsed : "not recorded", tooltip: nil)
        }
        func clock(_ timestamp: Google_Protobuf_Timestamp, zone: TimeZone) -> (
            day: String, time: String, offset: String
        ) {
            var calendar = Calendar(identifier: .gregorian)
            calendar.timeZone = zone
            let date = Date(timeIntervalSince1970: Double(timestamp.seconds))
            let parts = calendar.dateComponents(
                [.year, .month, .day, .hour, .minute, .second], from: date)
            let offset = zone.secondsFromGMT(for: date)
            return (
                String(format: "%04d-%02d-%02d", parts.year!, parts.month!, parts.day!),
                String(format: "%02d:%02d:%02d", parts.hour!, parts.minute!, parts.second!),
                String(
                    format: "%@%02d:%02d", offset < 0 ? "-" : "+", abs(offset) / 3600, abs(offset) / 60 % 60)
            )
        }
        let utc = TimeZone(secondsFromGMT: 0)!
        let localClock = clock(at, zone: timeZone)
        let utcClock = clock(at, zone: utc)
        let fraction = String(format: ".%06d", at.nanos / 1_000)
        let tooltip =
            "Local: " + localClock.day + " " + localClock.time + fraction + " " + localClock.offset
            + "\nUTC: " + utcClock.day + " " + utcClock.time + fraction + "Z"
        switch mode {
        case .off: return TimestampLabel(text: nil, tooltip: tooltip)
        case .elapsed: return TimestampLabel(text: line.elapsed, tooltip: tooltip)
        case .local, .utc:
            let zone = mode == .utc ? utc : timeZone
            let current = mode == .utc ? utcClock : localClock
            let day = current.day
            let previousDay = (previous?.at ?? line.startedAt).map { clock($0, zone: zone).day }
            let date = previousDay != nil && previousDay != day ? day + " " : ""
            return TimestampLabel(
                text: date + current.time + fraction + (mode == .utc ? "Z" : ""),
                tooltip: tooltip)
        }
    }

    public enum Row: Equatable, Identifiable, Sendable {
        case line(Line)
        case skipped(String)

        public var id: String {
            switch self {
            case .line(let line): "\(line.id)"
            case .skipped: "skipped"
            }
        }
    }

    /// The inspector's output block.
    public struct Panel: Equatable, Sendable {
        public let subtitle: String?
        public let lines: [Line]
        /// The first part is the headline; the rest are details.
        public let status: [String]
        public let button: String?
        public let enabled: Bool
        public let note: String?
    }

    /// A finished job's retained output, loaded for the viewer.
    public struct Full: Sendable {
        public let summary: Tuna_OutputSummary?
        public let lines: [Tuna_OutputLine]

        public init(summary: Tuna_OutputSummary?, lines: [Tuna_OutputLine]) {
            self.summary = summary
            self.lines = lines
        }
    }

    // MARK: Context

    public static func context(_ job: Tuna_Job) -> [ContextItem] {
        let attribution = job.attribution
        var items: [ContextItem] = []
        func add(_ label: String, _ value: String?) {
            guard let value, !value.isEmpty else { return }
            items.append(ContextItem(label: label, value: value))
        }
        add("Cwd", job.hasCwd ? job.cwd : nil)
        add("Repository", attribution.hasRepository ? attribution.repository : nil)
        add("Branch", attribution.hasBranch ? attribution.branch : nil)
        add(
            "Worklog",
            WorklogReference(job)?.qualifiedLabel ?? (attribution.hasWorklog ? attribution.worklog : nil))
        add("Agent session", attribution.hasAgentSession ? attribution.agentSession : nil)
        add("Commit", attribution.hasCommitSha ? attribution.commitSha : nil)
        add("Purpose", attribution.hasPurpose ? attribution.purpose : nil)
        return items
    }

    // MARK: Status

    /// The capture status, mirroring the CLI's `CaptureStatus`.
    public static func status(_ summary: Tuna_OutputSummary, finished: Bool) -> [String] {
        let capture = summary.capture
        let (out, err) = (capture.stdout, capture.stderr)
        if summary.hasExpiredAt {
            return ["Output expired", "30-day retention", Self.sizes(summary) + " (at capture)"]
        }
        if out != .captured, err != .captured {
            return [
                out == .optedOut || err == .optedOut ? "Output not captured (opted out)" : "Not captured (terminal)"
            ]
        }
        var parts: [String] = []
        if capture.hasError || (finished && !summary.complete) {
            parts.append("Capture incomplete")
            if capture.hasError { parts.append(capture.error) }
        } else if summary.skippedRecords > 0 {
            parts.append("Truncated")
        }
        if (out == .captured) != (err == .captured) {
            let (have, missing, mode) = err == .captured ? ("stderr", "stdout", out) : ("stdout", "stderr", err)
            parts.append("Partial capture: \(have) only")
            parts.append("\(missing) not captured (\(mode == .optedOut ? "opted out" : "terminal"))")
        }
        parts.append(Self.sizes(summary))
        return parts
    }

    public static func hasOutput(_ summary: Tuna_OutputSummary) -> Bool {
        !summary.hasExpiredAt && (summary.capture.stdout == .captured || summary.capture.stderr == .captured)
    }

    public static func isIncomplete(_ summary: Tuna_OutputSummary, finished: Bool) -> Bool {
        summary.capture.hasError || (finished && !summary.complete)
    }

    public static func button(_ summary: Tuna_OutputSummary, finished: Bool) -> (
        title: String, enabled: Bool
    ) {
        guard Self.hasOutput(summary) else { return ("Show full output", false) }
        return (
            Self.isIncomplete(summary, finished: finished) ? "Show retained output" : "Show full output",
            true
        )
    }

    public static func note(_ summary: Tuna_OutputSummary) -> String? {
        guard Self.hasOutput(summary) else { return nil }
        switch (summary.capture.stdout == .captured, summary.capture.stderr == .captured) {
        case (true, true): return "stdout and stderr captured. Retained for 30 days. Cross-stream order is approximate."
        case (true, false): return "stdout captured. Retained for 30 days."
        default: return "stderr captured. Retained for 30 days."
        }
    }

    public static func skippedMarker(_ summary: Tuna_OutputSummary) -> String {
        "··· \(Self.bytes(summary.skippedBytes)), \(Self.grouped(summary.skippedLines)) lines skipped ···"
    }

    public static func availableFilter(_ summary: Tuna_OutputSummary?, _ filter: Filter) -> Filter {
        Self.streamAvailable(summary, filter) ? filter : .all
    }

    public static func streamAvailable(_ summary: Tuna_OutputSummary?, _ filter: Filter) -> Bool {
        guard let summary, Self.hasOutput(summary) else { return false }
        switch filter {
        case .all: return true
        case .stdout: return summary.capture.stdout == .captured
        case .stderr: return summary.capture.stderr == .captured
        }
    }

    /// The inspector's output block for a finished job, or nil before a load starts.
    public static func panel(_ state: MonitorState, job: Tuna_Job) -> Panel? {
        guard state.outputJobID == job.jobID else { return nil }
        switch state.outputLoad {
        case .idle:
            return nil
        case .loading:
            return Panel(
                subtitle: nil, lines: [], status: ["Loading output…"], button: nil, enabled: false, note: nil)
        case .unsupported:
            return Panel(
                subtitle: nil, lines: [], status: ["Output not available", "This broker does not record job output"],
                button: nil, enabled: false, note: nil)
        case .unavailable(let message):
            return Panel(
                subtitle: nil, lines: [], status: ["Output unavailable", message], button: nil, enabled: false,
                note: nil)
        case .available:
            guard let response = state.output, response.hasSummary else {
                return Panel(
                    subtitle: nil, lines: [], status: ["No output recorded"], button: nil, enabled: false, note: nil)
            }
            let summary = response.summary
            let finished = job.state == .finished
            let lines = Self.hasOutput(summary) ? Self.lines(
                    response.lines, startedAt: summary.capture.hasStartedAt ? summary.capture.startedAt : nil
                )
                .suffix(Int(Self.tailLines)) : []
            let button = Self.button(summary, finished: finished)
            return Panel(
                subtitle: lines.isEmpty ? nil : lines.count == 1 ? "Last line" : "Last \(lines.count) lines",
                lines: Array(lines), status: Self.status(summary, finished: finished), button: button.title,
                enabled: button.enabled && !lines.isEmpty, note: Self.note(summary))
        }
    }

    // MARK: Lines

    /// Joins records that continue a line into lines, in index order.
    public static func lines(
        _ records: [Tuna_OutputLine], startedAt: Google_Protobuf_Timestamp? = nil
    ) -> [Line] {
        var result: [Line] = []
        var open: (first: Tuna_OutputLine, spans: [AnsiOutput.Span])?
        var previous: UInt64?
        var stdout = AnsiOutput.Style()
        var stderr = AnsiOutput.Style()
        func close() {
            if let open {
                var at = open.first.hasAt ? open.first.at : nil
                if let startedAt, open.first.hasElapsed {
                    let nanos = Int64(startedAt.nanos) + Int64(open.first.elapsed.nanos)
                    at = Google_Protobuf_Timestamp(
                        seconds: startedAt.seconds + open.first.elapsed.seconds + nanos / 1_000_000_000,
                        nanos: Int32(nanos % 1_000_000_000))
                }
                let spans = AnsiOutput.coalesced(open.spans)
                let text = spans.count == 1 ? spans[0].text : spans.map(\.text).joined()
                result.append(
                    Line(
                        id: open.first.index, stderr: open.first.stream == .stderr,
                        elapsed: Self.elapsed(open.first.elapsed), text: text, at: at, startedAt: startedAt,
                        spans: spans
                    ))
            }
            open = nil
        }
        for record in records {
            let consecutive = previous.map { $0 < UInt64.max && record.index == $0 + 1 } ?? false
            if let stream = open?.first.stream, stream != record.stream || !consecutive {
                close()
            }
            if !consecutive {
                stdout = AnsiOutput.Style()
                stderr = AnsiOutput.Style()
            }
            let spans: [AnsiOutput.Span]
            if record.stream == .stderr {
                spans = AnsiOutput.parse(record.text, style: &stderr)
            } else {
                spans = AnsiOutput.parse(record.text, style: &stdout)
            }
            if open == nil { open = (record, []) }
            open?.spans.append(contentsOf: spans)
            previous = record.index
            if record.newline { close() }
        }
        close()
        return result
    }

    /// The viewer's rows: retained lines with the skipped marker where the
    /// evicted middle was, filtered by stream. The marker always remains.
    public static func rows(_ full: Full, filter: Filter) -> [Row] {
        let lines = Self.lines(
            full.lines,
            startedAt: full.summary.flatMap { $0.capture.hasStartedAt ? $0.capture.startedAt : nil })
        var rows: [Row] = []
        let summary = full.summary
        let gapEnd = (summary?.skippedFromIndex ?? 0) + (summary?.skippedRecords ?? 0)
        var marked = summary.map { $0.skippedRecords == 0 } ?? true
        for line in lines {
            if !marked, line.id >= gapEnd, let summary {
                rows.append(.skipped(Self.skippedMarker(summary)))
                marked = true
            }
            switch filter {
            case .all: rows.append(.line(line))
            case .stdout: if !line.stderr { rows.append(.line(line)) }
            case .stderr: if line.stderr { rows.append(.line(line)) }
            }
        }
        return rows
    }

    // MARK: Formatting

    /// `+M:SS.ffffff`, or `+H:MM:SS.ffffff` from an hour; microseconds are truncated.
    public static func elapsed(_ duration: Google_Protobuf_Duration) -> String {
        let micros = max(0, duration.seconds * 1_000_000 + Int64(duration.nanos / 1_000))
        let (hours, minutes, seconds, fraction) =
            (
                micros / 3_600_000_000, micros / 60_000_000 % 60, micros / 1_000_000 % 60, micros % 1_000_000
            )
        let tail = String(format: "%02lld.%06lld", seconds, fraction)
        if hours > 0 { return String(format: "+%lld:%02lld:", hours, minutes) + tail }
        return "+\(minutes):" + tail
    }

    /// Bytes, whole KiB, or MiB and GiB to one decimal.
    public static func bytes(_ count: Int64) -> String {
        let value = Double(count)
        switch count {
        case ..<1024: return "\(count) B"
        case ..<(1024 * 1024): return String(format: "%.0f KiB", value / 1024)
        case ..<(1024 * 1024 * 1024): return String(format: "%.1f MiB", value / 1_048_576)
        default: return String(format: "%.1f GiB", value / 1_073_741_824)
        }
    }

    private static func sizes(_ summary: Tuna_OutputSummary) -> String {
        var text = "\(Self.bytes(summary.rawBytes)) raw · \(Self.bytes(summary.storedBytes)) stored"
        if summary.skippedRecords > 0 { text += " · \(Self.bytes(summary.skippedBytes)) skipped" }
        return text
    }

    private static func grouped(_ count: Int64) -> String {
        let digits = String(count)
        var result = ""
        for (offset, character) in digits.enumerated() {
            if offset > 0, (digits.count - offset) % 3 == 0, character != "-", result.last != "-" { result += "," }
            result.append(character)
        }
        return result
    }
}
