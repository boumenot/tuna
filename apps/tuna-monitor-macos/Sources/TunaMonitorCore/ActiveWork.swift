import Foundation
import TunaContract

/// The Running & queued view's tabs (docs/design/monitor/README.md).
public enum ActiveTab: String, CaseIterable, Hashable, Sendable {
    case active
    case running
    case queued
    case attention

    public var title: String {
        switch self {
        case .active: "Active"
        case .running: "Running"
        case .queued: "Queued"
        case .attention: "Attention"
        }
    }
}

/// The Running & queued view's content, shared with the Windows monitor so
/// both present the same compact rows, queue order and activity matrix.
public enum ActiveWork {
    /// The broker's priority when a submission gives none; only other
    /// priorities are shown on compact rows and queue chips.
    public static let defaultPriority: Int32 = 1337

    public struct CompactRow: Equatable, Sendable {
        public var id: String
        public var command: String
        /// When a queued job was queued, or when an active job started.
        public var time: Date?
        /// The 1-based queue position of a queued job.
        public var position: Int?
        /// The admission priority, when not the default.
        public var priority: Int32?
        public var forced: Bool
        public var weight: UInt32
        public var status: String
        public var attention: Bool
        /// Runtime or queue wait so far; nil when there is no start to
        /// measure from, such as a reserved job.
        public var seconds: TimeInterval?

        public var secondsText: String? {
            self.seconds.map { Presentation.duration(seconds: Int64($0)) }
        }
    }

    public struct QueueChip: Equatable, Sendable {
        public var id: String
        public var text: String
        public var head: Bool
        public var attention: Bool
    }

    public struct Activity: Equatable, Sendable {
        public var worklog: FinishedHistory.Worklog
        public var running: Int
        public var queued: Int
        public var finished: Int
        public var total: Int { self.running + self.queued + self.finished }
    }

    public enum SlotKind: String, Sendable {
        case running
        case attention
        case reserved
    }

    /// Capacity held by one active job, e.g. `w2`.
    public struct Slot: Equatable, Sendable {
        public var id: String
        public var weight: UInt32
        public var kind: SlotKind
        public var text: String { "w\(self.weight)" }
    }

    public struct OverviewItem: Equatable, Sendable {
        public var label: String
        public var value: String
        public var attention: Bool
    }

    /// The inspector's "Now" panel.
    public struct Overview: Equatable, Sendable {
        public var title: String
        /// Held capacity as a fraction of capacity, capped at 1.
        public var fraction: Double?
        public var items: [OverviewItem]
    }

    public static func jobs(_ state: MonitorState, tab: ActiveTab, now: Date?) -> [Tuna_Job] {
        switch tab {
        case .active: state.active + state.queue
        case .running: state.active
        case .queued: state.queue
        case .attention: (state.active + state.queue).filter { Self.needsAttention($0, state: state, now: now) }
        }
    }

    public static func counts(_ state: MonitorState, now: Date?) -> [ActiveTab: Int] {
        Dictionary(uniqueKeysWithValues: ActiveTab.allCases.map { ($0, Self.jobs(state, tab: $0, now: now).count) })
    }

    /// Whether a job needs the user: it cannot progress on its own or its
    /// state is uncertain. Routine waits (capacity, memory/load checks,
    /// pause, maintenance, recovery) are not attention.
    public static func needsAttention(_ job: Tuna_Job, state: MonitorState, now: Date?) -> Bool {
        if job.state == .queued {
            if !job.runnerConnected { return true }
            if let capacity = state.status?.capacity, job.weight > capacity { return true }
            if job.blockedReason == .weightExceedsCapacity || job.blockedReason == .storageUnavailable { return true }
        }
        if job.state != .finished, job.hasCancelRequestedAt || job.hasBrokerTermination { return true }
        return job.hasCancelFailureDetail || (job.hasOutcome && job.outcome.kind == .unknown)
    }

    public static func compactRow(_ job: Tuna_Job, state: MonitorState, now: Date?) -> CompactRow {
        let queued = job.state == .queued
        let position = queued ? state.queue.firstIndex { $0.jobID == job.jobID }.map { $0 + 1 } : nil
        let time: Date? =
            queued
            ? (job.hasQueuedAt ? job.queuedAt.date : nil)
            : (job.hasStartedAt ? job.startedAt.date : job.hasAdmittedAt ? job.admittedAt.date : nil)
        let measuredFrom: Date? =
            queued ? (job.hasQueuedAt ? job.queuedAt.date : nil) : (job.hasStartedAt ? job.startedAt.date : nil)
        let seconds = measuredFrom.flatMap { from in now.map { max(0, $0.timeIntervalSince(from)) } }
        return CompactRow(
            id: job.jobID, command: job.command, time: time, position: position,
            priority: queued && job.priority != Self.defaultPriority ? job.priority : nil,
            forced: job.forced, weight: job.weight,
            status: Self.status(job, capacity: state.status?.capacity),
            attention: Self.needsAttention(job, state: state, now: now), seconds: seconds)
    }

    /// A job's short status; full warnings are in `Presentation.row`.
    public static func status(_ job: Tuna_Job, capacity: UInt32?) -> String {
        if job.state == .queued {
            if job.hasCancelRequestedAt { return "Cancelling" }
            if !job.runnerConnected {
                return "Disconnected"
                    + (job.hasGraceRemaining ? " · \(Presentation.duration(seconds: job.graceRemaining.seconds)) grace" : "")
            }
            if let capacity, job.weight > capacity { return "Exceeds capacity" }
            switch job.blockedReason {
            case .paused: return "Paused"
            case .maintenance: return "Maintenance"
            case .insufficientSlots: return "Needs capacity"
            case .resourceCheck: return "Memory/load check"
            case .recovering: return "Recovering"
            case .runnerDisconnected: return "Disconnected"
            case .storageUnavailable: return "Storage unavailable"
            case .weightExceedsCapacity: return "Exceeds capacity"
            default: return "Waiting"
            }
        }
        if job.hasBrokerTermination { return "Terminating" }
        if job.hasCancelRequestedAt { return "Cancelling" }
        if job.hasOutcome, job.outcome.kind == .unknown { return "Outcome unknown" }
        switch job.state {
        case .reserved: return "Awaiting launch"
        case .finishing: return "Finishing"
        default: return Presentation.stateName(job.state)
        }
    }

    /// Capacity held by active work, in admission order.
    public static func slots(_ state: MonitorState, now: Date?) -> [Slot] {
        state.active.filter { $0.weight > 0 }.map { job in
            let kind: SlotKind =
                job.state == .reserved
                ? .reserved : Self.needsAttention(job, state: state, now: now) ? .attention : .running
            return Slot(id: job.jobID, weight: job.weight, kind: kind)
        }
    }

    /// e.g. `6/6 held · 0 free`.
    public static func slotSummary(_ state: MonitorState) -> String? {
        guard let capacity = state.status?.capacity else { return nil }
        let held = state.occupied
        return held > capacity
            ? "\(held)/\(capacity) held · over capacity" : "\(held)/\(capacity) held · \(capacity - held) free"
    }

    public static func overview(_ state: MonitorState, now: Date?) -> Overview {
        let capacity = state.status?.capacity
        let held = state.occupied
        func longest(_ jobs: [Tuna_Job]) -> String {
            jobs.compactMap { Self.compactRow($0, state: state, now: now).seconds }.max()
                .map { Presentation.duration(seconds: Int64($0)) } ?? "—"
        }
        let attention = Self.jobs(state, tab: .attention, now: now).count
        let items = [
            OverviewItem(label: "Running", value: "\(state.runningCount)", attention: false),
            OverviewItem(
                label: "Reserved", value: "\(state.active.filter { $0.state == .reserved }.count)", attention: false),
            OverviewItem(label: "Queued", value: "\(state.queue.count)", attention: false),
            OverviewItem(label: "Attention", value: "\(attention)", attention: attention > 0),
            OverviewItem(label: "Longest running", value: longest(state.active), attention: false),
            OverviewItem(label: "Oldest wait", value: longest(state.queue), attention: false),
            OverviewItem(
                label: "Queued weight", value: "\(state.queue.reduce(0) { $0 + Int($1.weight) })", attention: false),
            OverviewItem(
                label: "Free slots", value: capacity.map { "\($0 > held ? $0 - held : 0)" } ?? "—", attention: false),
            OverviewItem(
                label: "Queue head", value: state.queue.first.map { Self.status($0, capacity: capacity) } ?? "—",
                attention: false),
        ]
        return Overview(
            title: capacity.map { "Now · capacity \(held)/\($0)" } ?? "Now",
            fraction: capacity.flatMap { $0 > 0 ? min(1, Double(held) / Double($0)) : nil }, items: items)
    }

    /// The inspector's headline for running or queued work, e.g.
    /// `Running · 24m 47s so far` or `Queued #1 · 5m 42s so far`.
    public static func headline(_ job: Tuna_Job, state: MonitorState, now: Date?) -> String {
        let row = Self.compactRow(job, state: state, now: now)
        let lead = row.position.map { "Queued #\($0)" } ?? row.status
        return row.secondsText.map { "\(lead) · \($0) so far" } ?? lead
    }

    /// Every queued job in admission order, e.g. `1·p100`, `2 ⚠`.
    public static func queueChips(_ state: MonitorState, now: Date?) -> [QueueChip] {
        state.queue.enumerated().map { index, job in
            let attention = Self.needsAttention(job, state: state, now: now)
            let priority = job.priority == Self.defaultPriority ? "" : "·p\(job.priority)"
            return QueueChip(
                id: job.jobID, text: "\(index + 1)\(priority)\(attention ? " ⚠" : "")", head: index == 0,
                attention: attention)
        }
    }

    /// Jobs per worklog: active and queued work, plus the finished window.
    public static func activity(_ state: MonitorState, finishedLimit: Int = FinishedHistory.defaultLimit) -> [Activity] {
        var keys: [FinishedHistory.Worklog] = []
        var rows: [FinishedHistory.Worklog: Activity] = [:]
        func add(_ job: Tuna_Job, _ update: (inout Activity) -> Void) {
            let key = FinishedHistory.Worklog(job)
            if rows[key] == nil {
                keys.append(key)
                rows[key] = Activity(worklog: key, running: 0, queued: 0, finished: 0)
            }
            update(&rows[key]!)
        }
        for job in state.active { add(job) { $0.running += 1 } }
        for job in state.queue { add(job) { $0.queued += 1 } }
        for entry in FinishedHistory(jobs: state.recent, limit: finishedLimit).entries {
            add(entry.job) { $0.finished += 1 }
        }
        return keys
            .map { (key: $0, count: rows[$0]!.total) }
            .sorted(by: FinishedHistory.Worklog.ordered)
            .map { rows[$0.key]! }
    }
}
