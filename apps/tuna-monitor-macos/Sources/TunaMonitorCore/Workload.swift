import Foundation
import SwiftProtobuf
import TunaContract

/// The Workload page's time windows: each has a fixed bucket aligned to the
/// UTC epoch, as `GetJobAnalytics` requires.
public enum WorkloadWindow: String, CaseIterable, Hashable, Sendable {
    case day = "24h"
    case week = "7d"
    case month = "30d"

    public static let defaultWindow = WorkloadWindow.day

    public var title: String {
        switch self {
        case .day: "Last 24 hours"
        case .week: "Last 7 days"
        case .month: "Last 30 days"
        }
    }

    public var bucketSeconds: Int64 {
        switch self {
        case .day: 3_600
        case .week: 21_600
        case .month: 86_400
        }
    }

    public var bucketCount: Int64 {
        switch self {
        case .day: 24
        case .week: 28
        case .month: 30
        }
    }

    public var bucketTitle: String {
        switch self {
        case .day: "1-hour buckets"
        case .week: "6-hour buckets"
        case .month: "1-day buckets"
        }
    }

    /// Whole buckets ending with the one containing `now`, which is partial.
    public func request(now: Date) -> Tuna_GetJobAnalyticsRequest {
        let seconds = Int64(now.timeIntervalSince1970.rounded(.down))
        let current = seconds - ((seconds % self.bucketSeconds) + self.bucketSeconds) % self.bucketSeconds
        var request = Tuna_GetJobAnalyticsRequest()
        request.from = Google_Protobuf_Timestamp(seconds: current - (self.bucketCount - 1) * self.bucketSeconds)
        request.to = Google_Protobuf_Timestamp(seconds: seconds)
        request.bucket = Google_Protobuf_Duration(seconds: self.bucketSeconds)
        request.includeHostCpu = true
        return request
    }
}

/// What the Workload page shows for the last `GetJobAnalytics` result.
public enum Workload {
    public struct Bucket: Identifiable, Sendable {
        public let start: Date
        public let label: String
        public let started: Int
        public let finished: Int
        public let activePeak: Int
        public let occupied: Double
        public let cpuAverage: Double?
        public let cpuPeak: Double?
        /// Average memory in use as a percentage of the total.
        public let memoryPercent: Double?
        public let occupiedText: String
        public let cpuText: String
        public let memoryText: String

        public var id: Date { self.start }
    }

    public struct Item: Hashable, Sendable {
        public let label: String
        public let value: String
        public let coverage: String?
    }

    public struct OutcomeRow: Hashable, Sendable {
        public let title: String
        public let count: Int
        public let elapsed: String
        public let cpu: String
    }

    public struct Page: Sendable {
        public let title: String
        public let range: String?
        /// Shown instead of the charts when there is nothing to chart.
        public let message: String?
        public let buckets: [Bucket]
        public let capacity: UInt32?
        public let notes: [String]
        public let highlights: [String]
        public let summary: [Item]
        public let outcomes: [OutcomeRow]
    }

    public static let unsupportedMessage =
        "This broker does not provide workload analytics. Update the broker to see charts and summaries."
    public static let footnote =
        "Buckets are aligned to UTC and use wall-clock times, so they are approximate if the clock changed. "
        + "Elapsed is root-command wall-clock time; CPU and RSS are observed across the process tree."

    /// Times use `clock`, which defaults to the display zone and locale.
    public struct Clock: Sendable {
        public var timeZone: TimeZone
        public var locale: Locale

        public init(timeZone: TimeZone = Presentation.displayTimeZone, locale: Locale = Presentation.displayLocale) {
            self.timeZone = timeZone
            self.locale = locale
        }
    }

    public static func page(_ state: MonitorState, window: WorkloadWindow, clock: Clock = Clock()) -> Page {
        let title = "\(window.title) · \(window.bucketTitle)"
        let capacity = state.status?.capacity
        guard let response = state.analytics, state.analyticsWindow == window else {
            let message: String
            switch state.analyticsLoad {
            case .unsupported: message = Self.unsupportedMessage
            case .unavailable(let error): message = "Workload analytics unavailable: \(error)"
            case .idle, .loading, .available: message = "Loading workload analytics…"
            }
            return Page(
                title: title, range: nil, message: message, buckets: [], capacity: capacity, notes: [],
                highlights: [], summary: [], outcomes: [])
        }
        let buckets = response.buckets.map { Self.bucket($0, window: window, clock: clock) }
        var notes: [String] = []
        if case .unavailable(let error) = state.analyticsLoad {
            notes.append("The last refresh failed (\(error)); showing the previous result.")
        }
        notes += Self.coverageNotes(response, buckets: buckets, clock: clock)
        notes.append(Self.footnote)
        return Page(
            title: title,
            range: "\(Self.stamp(response.from.date, clock)) to \(Self.stamp(response.to.date, clock))",
            message: nil,
            buckets: buckets,
            capacity: capacity,
            notes: notes,
            highlights: Self.highlights(response, buckets: buckets, capacity: capacity),
            summary: Self.summary(response.summary.all),
            outcomes: response.summary.byOutcome.map { Self.outcomeRow($0) }
        )
    }

    // MARK: Buckets

    static func bucket(_ bucket: Tuna_GetJobAnalyticsResponse.Bucket, window: WorkloadWindow, clock: Clock) -> Bucket {
        let cpuAverage = bucket.hasHostCpuAvgPercent ? bucket.hostCpuAvgPercent : nil
        let cpuPeak = bucket.hasHostCpuPeakPercent ? bucket.hostCpuPeakPercent : nil
        var memoryPercent: Double?
        var memoryText = "—"
        if bucket.hasHostMemoryUsedAvgBytes, bucket.hasHostMemoryTotalBytes, bucket.hostMemoryTotalBytes > 0 {
            memoryPercent = Double(bucket.hostMemoryUsedAvgBytes) / Double(bucket.hostMemoryTotalBytes) * 100
            memoryText =
                "\(Presentation.bytes(Int64(clamping: bucket.hostMemoryUsedAvgBytes))) of \(Presentation.bytes(Int64(clamping: bucket.hostMemoryTotalBytes)))"
        }
        var cpuText = "—"
        if let cpuAverage {
            cpuText = "avg \(Self.percent(cpuAverage))" + (cpuPeak.map { " · peak \(Self.percent($0))" } ?? "")
        }
        return Bucket(
            start: bucket.start.date, label: Self.label(bucket.start.date, window: window, clock: clock),
            started: Int(bucket.started), finished: Int(bucket.finished), activePeak: Int(bucket.activePeak),
            occupied: bucket.occupiedUnitsAvg, cpuAverage: cpuAverage, cpuPeak: cpuPeak, memoryPercent: memoryPercent,
            occupiedText: Self.tenths(bucket.occupiedUnitsAvg), cpuText: cpuText, memoryText: memoryText)
    }

    /// C16: a short local time, a local date and time, or the UTC date.
    public static func label(_ start: Date, window: WorkloadWindow, clock: Clock = Clock()) -> String {
        switch window {
        case .day: Self.time(start, clock)
        case .week: Self.stamp(start, clock)
        case .month: Self.format(start, "MMM d", timeZone: TimeZone(identifier: "UTC")!, locale: clock.locale)
        }
    }

    static func stamp(_ date: Date, _ clock: Clock) -> String {
        "\(Self.format(date, "MMM d", timeZone: clock.timeZone, locale: clock.locale)) \(Self.time(date, clock))"
    }

    /// The locale's hour and minute, e.g. `3:00 PM` or `15:00`.
    static func time(_ date: Date, _ clock: Clock) -> String {
        let pattern = DateFormatter.dateFormat(fromTemplate: "jmm", options: 0, locale: clock.locale)
        return Self.format(date, pattern ?? "h:mm a", timeZone: clock.timeZone, locale: clock.locale)
            .replacingOccurrences(of: "\u{202F}", with: " ")
    }

    static func format(_ date: Date, _ pattern: String, timeZone: TimeZone, locale: Locale) -> String {
        let formatter = DateFormatter()
        formatter.locale = locale
        formatter.timeZone = timeZone
        formatter.dateFormat = pattern
        return formatter.string(from: date)
    }

    // MARK: Notes and highlights

    static func coverageNotes(_ response: Tuna_GetJobAnalyticsResponse, buckets: [Bucket], clock: Clock) -> [String] {
        var notes: [String] = []
        let from = response.from.date
        if response.hasHistoryCoverageFrom, response.historyCoverageFrom.date > from {
            notes.append(
                "Job history before \(Self.stamp(response.historyCoverageFrom.date, clock)) was deleted; "
                    + "earlier buckets may undercount.")
        }
        let missing = response.buckets.filter { $0.hostCpuSamples == 0 && $0.hostMemorySamples == 0 }.count
        if !buckets.isEmpty, missing == buckets.count {
            notes.append("No host CPU or memory samples in this window.")
        } else if response.hasHostCpuCoverageFrom, response.hostCpuCoverageFrom.date > from {
            notes.append(
                "Host samples begin \(Self.stamp(response.hostCpuCoverageFrom.date, clock)); earlier buckets have no host data.")
        } else if missing > 0 {
            notes.append(
                "\(missing) of \(buckets.count) buckets have no host samples, for example while the broker was not running.")
        }
        return notes
    }

    static func highlights(
        _ response: Tuna_GetJobAnalyticsResponse, buckets: [Bucket], capacity: UInt32?
    ) -> [String] {
        var lines: [String] = []
        let total = buckets.reduce(0) { $0 + $1.started }
        if let busiest = Self.first(buckets, max: { Double($0.started) }), total > 0 {
            lines.append("Busiest: \(busiest.label) · \(busiest.started) started of \(total)")
        } else {
            lines.append("No jobs started in this window.")
        }
        if let peak = Self.first(buckets, max: { Double($0.activePeak) }), peak.activePeak > 0 {
            lines.append("Peak concurrency: \(Self.jobs(peak.activePeak)) at \(peak.label)")
        }
        if let capacity, capacity > 0, let busiest = Self.first(buckets, max: { $0.occupied }), busiest.occupied > 0 {
            let full = buckets.filter { $0.occupied >= Double(capacity) }.count
            if full > 0 {
                lines.append("Capacity full on average in \(full) of \(buckets.count) buckets")
            } else {
                lines.append(
                    "Capacity never full on average (busiest \(Self.tenths(busiest.occupied)) of \(capacity) units)")
            }
        }
        if let peak = Self.first(buckets, max: { $0.cpuPeak }), let value = peak.cpuPeak {
            var line = "Host CPU peak: \(Self.percent(value)) at \(peak.label)"
            let busy = buckets.filter { ($0.cpuAverage ?? 0) >= 90 }.count
            if busy > 0 { line += " · average ≥90% in \(busy) \(busy == 1 ? "bucket" : "buckets")" }
            lines.append(line)
        } else {
            lines.append("Host CPU: not recorded")
        }
        let memory = response.buckets.enumerated().filter {
            $0.element.hasHostMemoryUsedPeakBytes && $0.element.hasHostMemoryTotalBytes
        }
        if let peak = memory.max(by: { a, b in
            a.element.hostMemoryUsedPeakBytes < b.element.hostMemoryUsedPeakBytes
                || (a.element.hostMemoryUsedPeakBytes == b.element.hostMemoryUsedPeakBytes && a.offset > b.offset)
        }) {
            lines.append(
                "Host memory peak: \(Presentation.bytes(Int64(clamping: peak.element.hostMemoryUsedPeakBytes))) of "
                    + "\(Presentation.bytes(Int64(clamping: peak.element.hostMemoryTotalBytes))) at \(buckets[peak.offset].label)")
        } else {
            lines.append("Host memory: not recorded")
        }
        return lines
    }

    /// The earliest bucket with the largest value; nil when none has one.
    static func first(_ buckets: [Bucket], max value: (Bucket) -> Double?) -> Bucket? {
        var best: (Bucket, Double)?
        for bucket in buckets {
            guard let current = value(bucket) else { continue }
            if best == nil || current > best!.1 { best = (bucket, current) }
        }
        return best?.0
    }

    // MARK: Statistics

    static func summary(_ stats: Tuna_GetJobAnalyticsResponse.Stats) -> [Item] {
        let finished = Int(stats.finished)
        guard finished > 0 else { return [Item(label: "Finished", value: "none in this window", coverage: nil)] }
        let coverage = { (count: UInt32) in "\(count) of \(finished) measured" }
        return [
            Item(label: "Finished", value: Self.jobs(finished), coverage: nil),
            Item(
                label: "Elapsed",
                value: stats.withElapsed == 0
                    ? "not recorded"
                    : "avg \(Self.duration(stats, \.hasElapsedAvg, \.elapsedAvg)) · "
                        + "p50 \(Self.duration(stats, \.hasElapsedP50, \.elapsedP50)) · "
                        + "p90 \(Self.duration(stats, \.hasElapsedP90, \.elapsedP90))",
                coverage: coverage(stats.withElapsed)),
            Item(
                label: "Observed CPU",
                value: stats.withCpuTime == 0
                    ? "not recorded"
                    : "total \(Self.duration(stats, \.hasCpuTimeTotal, \.cpuTimeTotal)) · "
                        + "avg \(Self.duration(stats, \.hasCpuTimeAvg, \.cpuTimeAvg))",
                coverage: coverage(stats.withCpuTime)),
            Item(
                label: "Peak RSS",
                value: stats.withPeakRss == 0
                    ? "not recorded"
                    : "avg \(stats.hasPeakRssAvgBytes ? Presentation.bytes(Int64(clamping: stats.peakRssAvgBytes)) : "—") · "
                        + "max \(stats.hasPeakRssMaxBytes ? Presentation.bytes(Int64(clamping: stats.peakRssMaxBytes)) : "—")",
                coverage: coverage(stats.withPeakRss)),
        ]
    }

    static func outcomeRow(_ outcome: Tuna_GetJobAnalyticsResponse.OutcomeStats) -> OutcomeRow {
        let stats = outcome.stats
        return OutcomeRow(
            title: Self.outcomeTitle(outcome.outcome),
            count: Int(stats.finished),
            elapsed: stats.withElapsed == 0
                ? "elapsed not recorded"
                : "p50 \(Self.duration(stats, \.hasElapsedP50, \.elapsedP50)) · "
                    + "p90 \(Self.duration(stats, \.hasElapsedP90, \.elapsedP90))",
            cpu: stats.withCpuTime == 0
                ? "CPU not recorded" : "avg CPU \(Self.duration(stats, \.hasCpuTimeAvg, \.cpuTimeAvg))")
    }

    public static func outcomeTitle(_ outcome: Tuna_AnalyticsOutcome) -> String {
        switch outcome {
        case .succeeded: "Success"
        case .failed: "Failed (exit code)"
        case .signaled: "Signaled"
        case .cancelledBeforeStart: "Cancelled before start"
        case .removedDisconnected: "Runner disconnected"
        case .launchFailed: "Launch failed"
        default: "Unknown"
        }
    }

    private static func duration(
        _ stats: Tuna_GetJobAnalyticsResponse.Stats,
        _ has: KeyPath<Tuna_GetJobAnalyticsResponse.Stats, Bool>,
        _ value: KeyPath<Tuna_GetJobAnalyticsResponse.Stats, Google_Protobuf_Duration>
    ) -> String {
        guard stats[keyPath: has] else { return "—" }
        let duration = stats[keyPath: value]
        return FinishedHistory.formatElapsed(FinishedHistory.measurement(seconds: duration.seconds, nanos: duration.nanos))
    }

    // MARK: Formatting

    static func jobs(_ count: Int) -> String { "\(count) \(count == 1 ? "job" : "jobs")" }

    /// C17: a whole percentage, rounded half away from zero.
    public static func percent(_ value: Double) -> String {
        "\(Int(value.rounded(.toNearestOrAwayFromZero)))%"
    }

    /// C17: one decimal place, rounded half away from zero.
    public static func tenths(_ value: Double) -> String {
        let tenths = Int((max(0, value) * 10).rounded(.toNearestOrAwayFromZero))
        return "\(tenths / 10).\(tenths % 10)"
    }
}
