import Foundation
import TunaContract

/// A bounded, completion-ordered window and its unfiltered summary.
public struct FinishedHistory: Sendable {
    public enum Outcome: String, CaseIterable, Hashable, Sendable {
        case success
        case failed
        case cancelled
        case unknown

        /// The outcome tabs' order after All.
        public static let tabOrder: [Outcome] = [.failed, .cancelled, .unknown, .success]

        public var title: String {
            switch self {
            case .success: "Success"
            case .failed: "Failed"
            case .cancelled: "Cancelled"
            case .unknown: "Unknown"
            }
        }
    }

    /// A worklog grouping identity. When the repository is unknown, the
    /// job's working directory keeps unrelated repositories apart.
    public enum Worklog: Hashable, Sendable {
        case issue(repository: String?, number: Int, cwd: String?)
        case recorded(repository: String?, value: String, cwd: String?)
        case unattributed

        public init(_ job: Tuna_Job) {
            if let reference = WorklogReference(job) {
                self = .issue(
                    repository: reference.repository, number: reference.number,
                    cwd: reference.repository == nil && job.hasCwd ? job.cwd : nil)
                return
            }
            let recorded = job.attribution.worklog.trimmingCharacters(in: CharacterSet(charactersIn: " \t"))
            guard job.attribution.hasWorklog, !recorded.isEmpty else {
                self = .unattributed
                return
            }
            let repository = job.attribution.hasRepository ? job.attribution.repository : nil
            self = .recorded(
                repository: repository, value: recorded, cwd: repository == nil && job.hasCwd ? job.cwd : nil)
        }

        /// The label without the working directory.
        public var label: String {
            switch self {
            case .issue(let repository, let number, _):
                if let repository { return "\(repository)#\(number)" }
                return "#\(number) · repository unknown"
            case .recorded(let repository, let value, _):
                if let repository { return "\(repository) · \(value)" }
                return "\(value) · repository unknown"
            case .unattributed:
                return "No worklog"
            }
        }

        public var cwd: String? {
            switch self {
            case .issue(_, _, let cwd), .recorded(_, _, let cwd): cwd
            case .unattributed: nil
            }
        }

        /// The label with the working directory that distinguishes it, if any.
        public func displayLabel(home: String = Presentation.displayHome) -> String {
            guard let cwd = self.cwd else { return self.label }
            return "\(self.label) · \(Presentation.homeRelative(cwd, home: home))"
        }

        /// Larger groups first, then by label.
        static func ordered(_ left: (key: Worklog, count: Int), _ right: (key: Worklog, count: Int)) -> Bool {
            if left.count != right.count { return left.count > right.count }
            let (a, b) = (left.key.label.uppercased(), right.key.label.uppercased())
            if a != b { return a < b }
            return (left.key.cwd ?? "") < (right.key.cwd ?? "")
        }
    }

    public static let defaultLimit = 20
    public static let availableLimits = [10, 20, 25, 50]

    public struct Entry: Identifiable, Sendable {
        public let job: Tuna_Job
        public let outcome: Outcome
        public let elapsed: TimeInterval?
        public let worklog: Worklog
        /// Why the job did not succeed (C19), or nil when it succeeded.
        public let reason: FailureReason?

        public var id: String { self.job.jobID }
    }

    public struct Summary: Sendable {
        public let total: Int
        public let counts: [Outcome: Int]
        public let measured: Int
        public let mean: TimeInterval?
        public let median: TimeInterval?
        public let longest: TimeInterval?
    }

    public struct Group: Identifiable, Sendable {
        public let id: Worklog
        public let total: Int
        public let counts: [Outcome: Int]
        public var label: String { self.id.label }
        public func displayLabel(home: String = Presentation.displayHome) -> String { self.id.displayLabel(home: home) }
    }

    public let entries: [Entry]
    public let summary: Summary
    public let groups: [Group]

    /// `jobs` must be newest first by completion time and job ID.
    public init(jobs: [Tuna_Job], limit: Int = Self.defaultLimit) {
        let entries = jobs.filter { $0.state == .finished }.prefix(max(0, limit)).map {
            Entry(
                job: $0, outcome: Self.classify($0), elapsed: Self.elapsed($0), worklog: Worklog($0),
                reason: FailureReason.of($0))
        }
        self.entries = entries
        let elapsed = entries.compactMap(\.elapsed).sorted()
        let count = elapsed.count
        self.summary = Summary(
            total: entries.count,
            counts: Self.counts(entries),
            measured: count,
            mean: count == 0 ? nil : elapsed.reduce(0, +) / Double(count),
            median: count == 0 ? nil : (elapsed[(count - 1) / 2] + elapsed[count / 2]) / 2,
            longest: elapsed.last
        )
        var keys: [Worklog] = []
        var grouped: [Worklog: [Entry]] = [:]
        for entry in entries {
            if grouped[entry.worklog] == nil { keys.append(entry.worklog) }
            grouped[entry.worklog, default: []].append(entry)
        }
        self.groups = keys
            .map { (key: $0, count: grouped[$0, default: []].count) }
            .sorted(by: Worklog.ordered)
            .map { item in
                let entries = grouped[item.key, default: []]
                return Group(id: item.key, total: entries.count, counts: Self.counts(entries))
            }
    }

    public func visible(outcome: Outcome?, worklog: Worklog?) -> [Entry] {
        self.entries.filter { entry in
            (outcome == nil || entry.outcome == outcome) && (worklog == nil || entry.worklog == worklog)
        }
    }

    public static func classify(_ job: Tuna_Job) -> Outcome {
        guard job.hasOutcome else { return .unknown }
        switch job.outcome.kind {
        case .exited:
            guard job.outcome.hasExitCode else { return .unknown }
            return job.outcome.exitCode == 0 ? .success : .failed
        case .signaled:
            return job.hasCancelRequestedAt ? .cancelled : .failed
        case .cancelledBeforeStart:
            return .cancelled
        case .removedDisconnected, .launchFailed:
            return .failed
        default:
            return .unknown
        }
    }

    public static func formatElapsed(_ seconds: TimeInterval?) -> String {
        guard let seconds else { return "—" }
        if seconds > 0, seconds < 0.1 { return "<0.1s" }
        if seconds < 60, seconds.rounded(.down) != seconds {
            return String(format: "%.1fs", seconds)
        }
        return Presentation.duration(milliseconds: Int64(seconds * 1_000))
    }

    public static func measurement(seconds: Int64, nanos: Int32) -> TimeInterval? {
        guard seconds >= 0, seconds <= 315_576_000_000, nanos >= 0, nanos < 1_000_000_000 else { return nil }
        return Double(seconds) + Double(nanos) / 1_000_000_000
    }

    private static func elapsed(_ job: Tuna_Job) -> TimeInterval? {
        guard job.hasResources, job.resources.hasElapsed else { return nil }
        let duration = job.resources.elapsed
        return Self.measurement(seconds: duration.seconds, nanos: duration.nanos)
    }

    private static func counts(_ entries: [Entry]) -> [Outcome: Int] {
        var result = Dictionary(uniqueKeysWithValues: Outcome.allCases.map { ($0, 0) })
        for entry in entries { result[entry.outcome, default: 0] += 1 }
        return result
    }
}
