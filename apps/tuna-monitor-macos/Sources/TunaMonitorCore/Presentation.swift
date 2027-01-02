import Foundation
import SwiftProtobuf
import Synchronization
import TunaContract

public enum Presentation {
    public enum Tone: Equatable, Sendable {
        case normal
        case warning
        case error
    }

    public struct Banner: Equatable, Sendable {
        public var title: String
        public var detail: String?
        public var tone: Tone
    }

    public struct JobRow: Equatable, Sendable {
        public var id: String
        public var command: String
        public var summary: String
        /// Shown when the job was force-started, including in history.
        public var forced: Bool
        /// The attributed worklog, shown as a link once resolved.
        public var worklog: WorklogReference?
        /// The job's working directory, and the same path abbreviated with `~`.
        public var cwd: String?
        public var cwdDisplay: String?
        /// The submitting agent session, linked when the Copilot app reported it.
        public var session: AgentSession?
        public var details: [String]
        public var warnings: [String]
    }

    public enum TileStyle: Equatable, Sendable {
        case idle
        case running
        case notLive
    }

    /// The Dock tile's stop light, from the broker's explicit queue state.
    public enum QueueLight: Equatable, Sendable {
        /// Idle or running: nothing queued is waiting that could not start.
        case go
        /// Blocked (queued work cannot be admitted now), recovering or in
        /// error.
        case stalled
        /// The queue is paused or held for broker maintenance.
        case stopped
        /// The broker is not live, so its queue state is unknown.
        case unknown
    }

    /// What the Dock tile shows: the worklog of the longest-running job, how
    /// many other jobs run beside it, the queue's stop light and the queued
    /// count as a badge.
    public struct DockTile: Equatable, Sendable {
        public var style: TileStyle
        public var label: String
        public var otherRunning: Int
        public var badge: String?
        public var light: QueueLight

        public init(style: TileStyle, label: String, otherRunning: Int, badge: String?, light: QueueLight) {
            self.style = style
            self.label = label
            self.otherRunning = otherRunning
            self.badge = badge
            self.light = light
        }
    }

    // MARK: Service

    public static func banner(_ state: MonitorState, port: Int, now: Date) -> Banner {
        switch state.connection {
        case .connecting:
            return Banner(title: "Connecting to the tuna broker on 127.0.0.1:\(port)…", detail: nil, tone: .normal)
        case .incompatible(let message):
            return Banner(title: "Incompatible service on 127.0.0.1:\(port)", detail: message, tone: .error)
        case .brokerError(let message):
            return Banner(
                title: "Broker error: durable state failed",
                detail: "\(message)\nAdmissions are held until the broker is restarted. The state shown is not live.",
                tone: .error)
        case .unavailable(let message):
            let shown =
                state.lastUpdate.map {
                    "Showing the last known state from \(Self.age(of: $0, now: now)) ago; it is not live."
                } ?? "No broker state has been received."
            return Banner(title: "Broker unavailable: \(message)", detail: shown, tone: .error)
        case .live:
            var lines: [String] = []
            if let health = state.health {
                if !health.ready {
                    lines.append("Not ready: " + (health.hasRecoveryDetail ? health.recoveryDetail : "recovering"))
                }
                if health.hasStorageDetail { lines.append("Storage: \(health.storageDetail)") }
            }
            if let status = state.status {
                if status.storageUnavailable { lines.append("Durable state is unavailable; admissions are held.") }
                if status.recovering { lines.append("Recovering; admissions are held.") }
                if status.unreconciledReservations > 0 {
                    lines.append("\(status.unreconciledReservations) reservation(s) not yet reconciled since restart.")
                }
            }
            let version = state.health.map { " · broker \($0.serviceVersion)" } ?? ""
            return Banner(
                title: "Live\(version)",
                detail: lines.isEmpty ? nil : lines.joined(separator: "\n"),
                tone: lines.isEmpty ? .normal : .warning
            )
        }
    }

    /// Queue and capacity summary, or nil before any status is known. Its
    /// second line, when present, is the maintenance line or why the queue
    /// head waits. Times are measured at `now`'s observation time and
    /// clock times shown in `timeZone`.
    public static func statusLine(
        _ state: MonitorState, now: Date, timeZone: TimeZone = Presentation.displayTimeZone
    ) -> String? {
        guard let status = state.status else { return nil }
        let occupied = state.occupied
        var parts = ["Capacity \(occupied)/\(status.capacity)"]
        if occupied > status.capacity { parts.append("over capacity") }
        parts.append("\(state.runningCount) running")
        parts.append("\(state.queuedCount) queued")
        parts.append("queue \(Self.queueStateName(state.currentQueueState).lowercased())")
        if status.hasFreeMemoryBytes {
            parts.append("\(Self.bytes(status.freeMemoryBytes)) free")
        }
        let loads = [
            status.hasLoadAverage1M ? String(format: "1m %.2f", status.loadAverage1M) : nil,
            status.hasLoadAverage5M ? String(format: "5m %.2f", status.loadAverage5M) : nil,
            status.hasLoadAverage15M ? String(format: "15m %.2f", status.loadAverage15M) : nil,
        ].compactMap { $0 }
        if !loads.isEmpty { parts.append("load " + loads.joined(separator: " / ")) }
        var line = parts.joined(separator: " · ")
        if let maintenance = Self.maintenanceText(state, now: now, timeZone: timeZone) {
            line += "\n\(maintenance)"
        } else if let head = Self.headResourceText(state)
            ?? Self.blockedText(state.headBlockedReason, job: nil, capacity: status.capacity)
        {
            line += "\nQueue head: \(head)"
        }
        return line
    }

    public static func maintenanceText(
        _ state: MonitorState, now: Date, timeZone: TimeZone = Presentation.displayTimeZone
    ) -> String? {
        guard let status = state.status, status.queueMode == .maintenance else { return nil }
        if status.maintenanceQuiescent { return "Maintenance: drained, ready to upgrade" }
        let at = Self.observationTime(state, now: now) ?? now
        var holders: [(index: Int, label: String, running: TimeInterval)] = []
        for (index, id) in status.maintenanceBlockingJobIds.enumerated() {
            let job: Tuna_Job? = state.active.first { $0.jobID == id }
            let running: TimeInterval = job.map { Self.runningFor($0, at: at) } ?? 0
            holders.append((index: index, label: Self.jobLabel(job, id: id), running: running))
        }
        holders.sort { $0.running != $1.running ? $0.running > $1.running : $0.index < $1.index }
        // A broker that does not name the blocking jobs still counts them.
        let count = holders.isEmpty ? Int(status.unreleasedReservations) : holders.count
        var text = "Maintenance: draining, waiting on \(count) job" + (count == 1 ? "" : "s")
        if !holders.isEmpty {
            var named = holders.prefix(2).map {
                $0.running > 0 ? "\($0.label), \(Self.compactDuration(seconds: Int64($0.running)))" : $0.label
            }
            if holders.count > named.count { named.append("+\(holders.count - named.count) more") }
            text += " (" + named.joined(separator: "; ") + ")"
        }
        if status.hasMaintenanceDrainDeadline {
            text += "; gives up at " + Self.clockTime(status.maintenanceDrainDeadline.date, now: at, timeZone: timeZone)
        }
        return text
    }

    static func maintenanceNeedsClock(_ state: MonitorState) -> Bool {
        guard let status = state.status, status.queueMode == .maintenance, !status.maintenanceQuiescent else {
            return false
        }
        return status.maintenanceBlockingJobIds.contains { id in
            state.active.contains { $0.jobID == id && ($0.hasStartedAt || $0.hasAdmittedAt) }
        }
    }

    static func jobLabel(_ job: Tuna_Job?, id: String) -> String {
        if let job, let worklog = WorklogReference(job), let repository = worklog.repository, !repository.isEmpty {
            return Self.shortName(repository) + "#\(worklog.number)"
        }
        if let job, !job.attribution.repository.isEmpty { return Self.shortName(job.attribution.repository) }
        return String(id.prefix(8))
    }

    private static func shortName(_ repository: String) -> String {
        repository.split(separator: "/", omittingEmptySubsequences: false).last.map(String.init) ?? repository
    }

    static func runningFor(_ job: Tuna_Job, at: Date) -> TimeInterval {
        let since: Google_Protobuf_Timestamp? =
            job.hasStartedAt ? job.startedAt : job.hasAdmittedAt ? job.admittedAt : nil
        return since.map { max(0, at.timeIntervalSince($0.date)) } ?? 0
    }

    static func compactDuration(seconds: Int64) -> String {
        if seconds >= 3600 {
            let minutes = seconds % 3600 / 60
            return minutes == 0 ? "\(seconds / 3600)h" : "\(seconds / 3600)h \(minutes)m"
        }
        if seconds >= 60 { return "\(seconds / 60)m" }
        return "\(seconds)s"
    }

    static func clockTime(_ date: Date, now: Date, timeZone: TimeZone) -> String {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        let pattern = calendar.isDate(date, inSameDayAs: now) ? "HH:mm" : "MMM d HH:mm"
        let formatter = DateFormatter()
        formatter.locale = Self.invariant
        formatter.timeZone = timeZone
        formatter.dateFormat = pattern
        return formatter.string(from: date)
    }

    private static func headResourceText(_ state: MonitorState) -> String? {
        guard state.headBlockedReason == .resourceCheck, let block = state.headResourceBlock else { return nil }
        switch block.check {
        case .cpuLoad:
            let percent = String(format: "%.0f%%", block.observedPercent)
            let limit = String(format: "%.0f%%", block.thresholdPercent)
            if let status = state.status, status.hasLoadAverage1M, status.processorCount > 0 {
                return "Waiting for CPU load: \(percent) of \(status.processorCount) cores (limit \(limit))"
            }
            return "Waiting for CPU utilization: \(percent) (limit \(limit))"
        case .freeMemory:
            return String(
                format: "Waiting for free memory: %.1f%% (floor %g%%)", block.observedPercent, block.thresholdPercent)
        case .settling:
            return block.hasSettleInterval ? "Waiting for \(block.settleInterval.seconds) s between admissions" : nil
        case .sampleUnavailable:
            return "Waiting for resource readings"
        default: return nil
        }
    }

    // MARK: Jobs

    public static func dockTile(_ state: MonitorState) -> DockTile {
        let running = state.active.filter { $0.state == .running }
        let label = running.first.map { WorklogReference($0)?.label ?? "#?" }
        let badge = state.isLive && !state.queue.isEmpty ? String(state.queue.count) : nil
        let light = Self.queueLight(state)
        guard state.isLive else {
            return DockTile(
                style: .notLive, label: label ?? "!", otherRunning: max(0, running.count - 1), badge: nil,
                light: light)
        }
        guard let label else { return DockTile(style: .idle, label: "—", otherRunning: 0, badge: badge, light: light) }
        return DockTile(style: .running, label: label, otherRunning: running.count - 1, badge: badge, light: light)
    }

    static func queueLight(_ state: MonitorState) -> QueueLight {
        switch state.currentQueueState {
        case .idle, .running: .go
        case .blocked, .recovering, .error: .stalled
        case .paused, .maintenance: .stopped
        default: .unknown
        }
    }

    public static func queueStateName(_ state: Tuna_QueueState) -> String {
        switch state {
        case .idle: "Idle"
        case .running: "Running"
        case .blocked: "Blocked"
        case .paused: "Paused"
        case .maintenance: "Maintenance"
        case .recovering: "Recovering"
        case .error: "Error"
        default: "Unknown"
        }
    }

    /// `path` with the home directory replaced by `~`.
    public static func homeRelative(_ path: String, home: String = Presentation.displayHome) -> String {
        let home = home.hasSuffix("/") ? String(home.dropLast()) : home
        guard !home.isEmpty else { return path }
        if path == home { return "~" }
        if path.hasPrefix(home + "/") { return "~" + path.dropFirst(home.count) }
        return path
    }

    /// `now` is the observation time (see `observationTime`); without one,
    /// ages are omitted rather than invented.
    public static func row(
        _ job: Tuna_Job, capacity: UInt32?, now: Date?, home: String = Presentation.displayHome
    ) -> JobRow {
        var summary = [Self.stateName(job.state)]
        if job.state == .queued, job.hasQueuePosition { summary[0] += " #\(job.queuePosition + 1)" }
        let uses = job.hasGrant ? job.grant.weight : capacity.map { min(job.weight, $0) } ?? job.weight
        summary.append(uses == job.weight ? "weight \(job.weight)" : "weight \(job.weight) (uses \(uses))")
        if job.state == .queued { summary.append("priority \(job.priority)") }
        if job.attempt > 1 { summary.append("attempt \(job.attempt)") }
        if let now, let (label, since) = Self.eventTime(job), job.state != .finished {
            summary.append("\(label.lowercased()) \(Self.age(of: since, now: now)) ago")
        }

        let worklog = WorklogReference(job)
        var details: [String] = []
        let attribution = [
            job.attribution.hasRepository ? job.attribution.repository : nil,
            job.attribution.hasBranch ? job.attribution.branch : nil,
            job.attribution.hasCommitSha ? String(job.attribution.commitSha.prefix(7)) : nil,
            job.attribution.hasWorklog && worklog == nil ? "worklog \(job.attribution.worklog)" : nil,
        ].compactMap { $0 }
        if !attribution.isEmpty { details.append(attribution.joined(separator: " · ")) }
        if let client = Self.clientText(job) { details.append(client) }
        if let (label, date) = Self.eventTime(job) {
            details.append("\(label) \(Self.eventTimeText(date))")
        }
        if job.state == .finished, job.hasResources, job.resources.hasElapsed {
            details.append("Ran \(Self.duration(seconds: job.resources.elapsed.seconds))")
        }
        details.append(contentsOf: Self.weightDetails(job))
        if job.admittedByBackfill { details.append("Admitted by backfill") }

        var warnings: [String] = []
        if job.state == .queued {
            if let blocked = Self.blockedText(job.blockedReason, job: job, capacity: capacity) {
                warnings.append(blocked)
            }
        }
        // The broker projects runner connectivity only for queued jobs.
        if job.state == .queued, !job.runnerConnected {
            warnings.append(
                "Runner disconnected"
                    + (job.hasGraceRemaining
                        ? "; \(Self.duration(seconds: job.graceRemaining.seconds)) grace left" : ""))
        }
        if job.hasCancelRequestedAt, job.state != .finished {
            var text = "Cancellation requested"
            if job.hasCancelAcknowledgedAt { text += " and acknowledged" }
            warnings.append(text + "; not yet complete")
        }
        if job.hasCancelFailureDetail { warnings.append("Cancellation failed: \(job.cancelFailureDetail)") }
        if job.hasBrokerTermination {
            let reason = Self.terminationReasonText(job.brokerTermination.reason)
            if job.state == .finished {
                details.append("Broker took over termination" + (reason.map { ": \($0)" } ?? ""))
            } else {
                warnings.append("Broker is terminating the job's processes" + (reason.map { ": \($0)" } ?? ""))
            }
        }
        if job.hasOutcome, job.outcome.kind == .unknown {
            warnings.append(job.state == .finished ? "Outcome unknown" : "Outcome unknown; capacity may still be held")
        }

        return JobRow(
            id: job.jobID, command: job.command, summary: summary.joined(separator: " · "),
            forced: job.forced, worklog: worklog, cwd: job.hasCwd ? job.cwd : nil,
            cwdDisplay: job.hasCwd ? Self.homeRelative(job.cwd, home: home) : nil,
            session: AgentSession(job), details: details, warnings: warnings
        )
    }

    /// How the broker chose an automatic weight, e.g. `Weight auto 3 · p90
    /// 4.3 cores over 20 runs`, then the key it matched; empty for an
    /// explicit weight.
    public static func weightDetails(_ job: Tuna_Job) -> [String] {
        guard job.hasWeightDecision else { return [] }
        let d = job.weightDecision
        var text: String
        if d.basis == .history {
            text = "Weight auto \(job.weight) · p90 \(String(format: "%.1f", d.p90Cores)) cores over \(d.runs) runs"
            if d.capped { text += " · capped at capacity" }
            if d.loweringLimited { text += " · lowering toward \(d.targetWeight), 1 step per \(d.runsNeeded) runs" }
        } else {
            text = "Weight auto→default \(job.weight) · \(d.runs) of \(d.runsNeeded) runs needed"
        }
        return job.hasMatchKey ? [text, "Matched as \(job.matchKey)"] : [text]
    }

    /// The submitting client, e.g. `macOS 26.1 · arm64 · tuna 2.0.0`, or nil
    /// when nothing about it was recorded.
    public static func clientText(_ job: Tuna_Job) -> String? {
        guard job.hasClient else { return nil }
        let client = job.client
        let os: String? =
            switch client.os {
            case .macos: "macOS"
            case .linux: "Linux"
            case .windows: "Windows"
            case .other: "Other OS"
            default: nil
            }
        let architecture: String? =
            switch client.architecture {
            case .arm64: "arm64"
            case .amd64: "amd64"
            case .other: "other architecture"
            default: nil
            }
        let parts = [
            [os, client.hasOsVersion ? client.osVersion : nil].compactMap { $0 }.joined(separator: " "),
            architecture ?? "",
            [client.hasName ? client.name : nil, client.hasVersion ? client.version : nil].compactMap { $0 }.joined(
                separator: " "),
        ].filter { !$0.isEmpty }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }

    /// Why the broker took over termination, or nil when unrecorded.
    public static func terminationReasonText(_ reason: Tuna_BrokerTermination.Reason) -> String? {
        switch reason {
        case .runnerDead: "runner died"
        case .cancelAckDeadline: "cancellation not acknowledged in time"
        case .cancelCompletionDeadline: "cancellation did not complete in time"
        case .cancelRunnerFailed: "runner failed to cancel"
        default: nil
        }
    }

    public static func stateName(_ state: Tuna_JobState) -> String {
        switch state {
        case .queued: "Queued"
        case .reserved: "Reserved"
        case .running: "Running"
        case .finishing: "Finishing"
        case .finished: "Finished"
        default: "Unknown"
        }
    }

    /// Slots a held job occupies: its reservation's weight, which the broker
    /// clamps to capacity, falling back to the requested weight.
    public static func heldWeight(_ job: Tuna_Job) -> UInt32 {
        job.hasGrant ? job.grant.weight : job.weight
    }

    public static func blockedText(
        _ reason: Tuna_BlockedReason, job: Tuna_Job?, capacity: UInt32?
    ) -> String? {
        switch reason {
        case .paused: return "Paused"
        case .maintenance: return "Broker maintenance"
        case .insufficientSlots: return "Waiting for capacity"
        case .resourceCheck: return "Waiting for memory/load checks"
        case .recovering: return "Broker recovering"
        case .runnerDisconnected: return "Runner disconnected"
        case .storageUnavailable: return "Durable state unavailable"
        default: return nil
        }
    }

    // MARK: Formatting

    public static func age(of date: Date, now: Date) -> String {
        Self.duration(milliseconds: Int64(max(0, now.timeIntervalSince(date)) * 1000))
    }

    public static func duration(milliseconds: Int64) -> String {
        Self.duration(seconds: max(0, milliseconds) / 1000)
    }

    public static func duration(seconds: Int64) -> String {
        let seconds = max(0, seconds)
        if seconds < 60 { return "\(seconds)s" }
        if seconds < 3600 { return "\(seconds / 60)m \(seconds % 60)s" }
        return "\(seconds / 3600)h \(seconds % 3600 / 60)m"
    }

    /// The time at which ages are measured: now while live, otherwise the
    /// last update, so last-known ages stay frozen; nil before any update.
    public static func observationTime(_ state: MonitorState, now: Date) -> Date? {
        state.isLive ? now : state.lastUpdate
    }

    /// Whether the header shows text that changes with time: the age of the
    /// last known state while the broker is unavailable, or the running time
    /// of a job the maintenance line names while live.
    public static func headerNeedsClock(_ state: MonitorState) -> Bool {
        if case .unavailable = state.connection { return state.lastUpdate != nil }
        return state.isLive && Self.maintenanceNeedsClock(state)
    }

    /// Whether Running & queued shows text that changes with time: runtimes
    /// and waits so far, measured only while live.
    public static func activeWorkNeedsClock(_ state: MonitorState) -> Bool {
        state.isLive && !(state.active.isEmpty && state.queue.isEmpty)
    }

    /// A memory size in binary units with an invariant decimal point, e.g. `12.3 GB`.
    public static func bytes(_ bytes: Int64) -> String {
        let units = ["bytes", "KB", "MB", "GB", "TB"]
        var value = Double(max(0, bytes))
        var unit = 0
        while value >= 1024, unit < units.count - 1 {
            value /= 1024
            unit += 1
        }
        if unit == 0 { return "\(Int(value)) \(units[unit])" }
        var text = String(format: "%.1f", locale: Self.invariant, value)
        if text.hasSuffix(".0") { text.removeLast(2) }
        return "\(text) \(units[unit])"
    }

    /// The zone and locale times are shown in and the home directory paths
    /// are shown relative to. Tests and fixture renders pin them; the app
    /// uses the user's.
    nonisolated(unsafe) public static var displayTimeZone = TimeZone.current
    nonisolated(unsafe) public static var displayLocale = Locale.current
    nonisolated(unsafe) public static var displayHome = NSHomeDirectory()

    public static func shortTime(_ date: Date) -> String {
        Self.format(date, date: .none, time: .short)
    }

    public static func eventTimeText(_ date: Date) -> String {
        Self.format(date, date: .short, time: .medium)
    }

    private struct FormatterKey: Hashable {
        var locale: Locale
        var timeZone: TimeZone
        var date: UInt
        var time: UInt
    }

    private static let formatters = Mutex<[FormatterKey: DateFormatter]>([:])

    private static func format(_ date: Date, date dateStyle: DateFormatter.Style, time: DateFormatter.Style) -> String {
        let key = FormatterKey(
            locale: Self.displayLocale, timeZone: Self.displayTimeZone, date: dateStyle.rawValue, time: time.rawValue)
        return Self.formatters.withLock { formatters in
            let formatter =
                formatters[key]
                ?? {
                    let formatter = DateFormatter()
                    formatter.locale = key.locale
                    formatter.timeZone = key.timeZone
                    formatter.dateStyle = dateStyle
                    formatter.timeStyle = time
                    formatters[key] = formatter
                    return formatter
                }()
            return formatter.string(from: date)
        }
    }

    static let invariant = Locale(identifier: "en_US_POSIX")

    static func eventTime(_ job: Tuna_Job) -> (String, Date)? {
        switch job.state {
        case .queued where job.hasQueuedAt: return ("Queued", job.queuedAt.date)
        case .running where job.hasStartedAt: return ("Started", job.startedAt.date)
        case .finished where job.hasFinishedAt: return ("Finished", job.finishedAt.date)
        default:
            if job.hasAdmittedAt { return ("Admitted", job.admittedAt.date) }
            if job.hasQueuedAt { return ("Queued", job.queuedAt.date) }
            return nil
        }
    }
}
