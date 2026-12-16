import Foundation
import TunaContract
import Observation

/// Keeps `state` synchronized with the broker: checks health, follows
/// `WatchEvents`, resumes after disconnects, refreshes from a snapshot after
/// a replay gap and sends controls, confirming those that require it.
@MainActor
@Observable
public final class MonitorSession {
    public private(set) var state = MonitorState()
    /// A control waiting for the user's confirmation; nothing is sent until
    /// `confirmPending()`.
    public private(set) var pendingConfirmation: ControlAction?
    /// The current dialog's checkbox; dismissal discards this choice.
    public var suppressPendingConfirmation = false
    /// Controls sent and not yet answered.
    public private(set) var inFlight: Set<ControlAction> = []

    @ObservationIgnored private let client: any BrokerClient
    @ObservationIgnored private let confirmationPreferences: ConfirmationPreferences
    @ObservationIgnored private let reconnectDelay: Duration
    @ObservationIgnored private let minimumHeartbeatTimeout: Duration
    @ObservationIgnored private var task: Task<Void, Never>?
    /// The most recently sent control; each control waits for the previous
    /// one so the broker receives them in the order they were requested.
    @ObservationIgnored private var lastControl: Task<Void, Never>?
    @ObservationIgnored private var lastMessage = ContinuousClock.now
    @ObservationIgnored private var heartbeatInterval: Duration = .zero
    @ObservationIgnored private var timedOut: Duration?
    /// When the latest heartbeat arrived while live. Nothing on screen shows it
    /// while live, so it reaches `state.lastUpdate` only when the connection
    /// is lost; heartbeats then do not redraw (docs/design/monitor/README.md, Clock).
    @ObservationIgnored private var unpublishedHeartbeat: Date?
    @ObservationIgnored private var analyticsGeneration = 0
    @ObservationIgnored private var outputGeneration = 0

    public init(
        client: any BrokerClient,
        reconnectDelay: Duration = .seconds(2),
        minimumHeartbeatTimeout: Duration = .seconds(15),
        confirmationPreferences: ConfirmationPreferences = .shared
    ) {
        self.client = client
        self.confirmationPreferences = confirmationPreferences
        self.reconnectDelay = reconnectDelay
        self.minimumHeartbeatTimeout = minimumHeartbeatTimeout
    }

    /// Shows `state` without contacting a broker, for fixture renders; it is
    /// never started, so `state` does not change.
    public convenience init(showing state: MonitorState) {
        self.init(
            client: UnavailableBrokerClient(message: "fixture render"), confirmationPreferences: ConfirmationPreferences())
        self.state = state
    }

    /// `state` with the latest heartbeat time, for diagnostics.
    public var currentState: MonitorState {
        var state = self.state
        if let heartbeat = self.unpublishedHeartbeat { state.lastUpdate = heartbeat }
        return state
    }

    public func start() {
        guard self.task == nil else { return }
        self.task = Task { [weak self] in await self?.run() }
    }

    public func stop() {
        self.task?.cancel()
        self.task = nil
    }

    // MARK: Controls

    /// Sends a routine or opted-out control at once; otherwise a
    /// cancellation or force-start waits for `confirmPending()`.
    public func request(_ action: ControlAction) {
        guard self.state.isLive else {
            self.state.controlError = "The broker is not live; \(action.name) was not sent."
            return
        }
        if let confirmation = action.confirmation, !self.confirmationPreferences.isSuppressed(confirmation.kind) {
            self.suppressPendingConfirmation = false
            self.pendingConfirmation = action
            return
        }
        self.send(action)
    }

    public func confirmPending() {
        guard let action = self.pendingConfirmation else { return }
        let suppress = self.suppressPendingConfirmation
        self.pendingConfirmation = nil
        self.suppressPendingConfirmation = false
        if suppress, let confirmation = action.confirmation {
            self.confirmationPreferences.suppress(confirmation.kind)
        }
        guard self.state.isLive else {
            self.state.controlError = "The broker is no longer live; \(action.name) was not sent."
            return
        }
        self.send(action)
    }

    public func dismissPending() {
        self.pendingConfirmation = nil
        self.suppressPendingConfirmation = false
    }

    private func send(_ action: ControlAction) {
        self.state.controlError = nil
        self.inFlight.insert(action)
        let previous = self.lastControl
        self.lastControl = Task { [client] in
            await previous?.value
            do {
                try await client.perform(action)
                self.inFlight.remove(action)
            } catch {
                self.inFlight.remove(action)
                let title = action.name
                self.state.controlError = "\(title) failed: \(BrokerFailure.from(error))"
            }
        }
    }

    // MARK: Workload analytics

    /// Queries analytics for `window` ending now. A newer request supersedes
    /// an older one; a failed refresh keeps the previous result for the
    /// same window and reports the failure.
    public func loadAnalytics(_ window: WorkloadWindow, now: Date = Date()) async {
        self.analyticsGeneration += 1
        let generation = self.analyticsGeneration
        if self.state.analyticsWindow != window {
            self.state.analytics = nil
            self.state.analyticsWindow = window
        }
        if self.state.analytics == nil { self.state.analyticsLoad = .loading }
        do {
            let response = try await self.client.jobAnalytics(window.request(now: now))
            guard generation == self.analyticsGeneration else { return }
            self.state.analytics = response
            self.state.analyticsLoad = .available
        } catch {
            guard generation == self.analyticsGeneration else { return }
            let failure = BrokerFailure.from(error)
            if failure.code == "unimplemented" {
                self.state.analytics = nil
                self.state.analyticsLoad = .unsupported
            } else {
                self.state.analyticsLoad = .unavailable(failure.description)
            }
        }
    }

    // MARK: Job output

    /// Loads the selected finished job's output tail. Selecting another job
    /// supersedes an older request.
    public func loadOutput(_ jobID: String) async {
        self.outputGeneration += 1
        let generation = self.outputGeneration
        if self.state.outputJobID != jobID {
            self.state.outputJobID = jobID
            self.state.output = nil
        }
        if self.state.output == nil { self.state.outputLoad = .loading }
        var request = Tuna_GetJobOutputRequest()
        request.jobID = jobID
        request.tail = JobOutput.tailLines
        do {
            let response = try await self.client.jobOutput(request)
            guard generation == self.outputGeneration else { return }
            self.state.output = response
            self.state.outputLoad = .available
        } catch {
            guard generation == self.outputGeneration else { return }
            let failure = BrokerFailure.from(error)
            if failure.code == "unimplemented" {
                self.state.output = nil
                self.state.outputLoad = .unsupported
            } else {
                self.state.outputLoad = .unavailable(failure.description)
            }
        }
    }

    /// All of a job's retained output, page by page, for the viewer.
    public func fullOutput(_ jobID: String) async throws -> JobOutput.Full {
        var request = Tuna_GetJobOutputRequest()
        request.jobID = jobID
        request.limit = JobOutput.pageLimit
        var lines: [Tuna_OutputLine] = []
        while true {
            try Task.checkCancellation()
            let response = try await self.client.jobOutput(request)
            lines += response.lines
            guard response.more, response.nextIndex > request.startIndex else {
                return JobOutput.Full(summary: response.hasSummary ? response.summary : nil, lines: lines)
            }
            request.startIndex = response.nextIndex
        }
    }

    // MARK: Connection loop

    private enum Restart: Error {
        case gap
        case streamEnded
        case heartbeatTimeout(Duration)
        case invalidHeartbeat
        case unrecognizedEvent
    }

    private func run() async {
        while !Task.isCancelled {
            do {
                let health = try await self.client.health()
                do {
                    // Minor 1 adds the explicit queue mode and state.
                    try TunaContract.checkService(health)
                } catch {
                    self.state.connection = .incompatible(Self.describe(error))
                    try await Task.sleep(for: self.reconnectDelay)
                    continue
                }
                self.state.health = health
                if health.hasStorageDetail {
                    // Failed storage is sticky until the broker restarts and
                    // it cannot stream events, so poll health instead.
                    self.state.connection = .brokerError(health.storageDetail)
                    try await Task.sleep(for: self.reconnectDelay)
                    continue
                }
                try await self.watch()
                throw Restart.streamEnded
            } catch {
                if Task.isCancelled { return }
                if let restart = error as? Restart {
                    switch restart {
                    case .gap:
                        self.state.requireSnapshot(notice: "Missed broker events; refreshed from a new snapshot.")
                        self.markUnavailable("missed events; refreshing")
                        continue
                    case .streamEnded:
                        self.markUnavailable("the broker closed the event stream")
                    case .heartbeatTimeout(let timeout):
                        self.markUnavailable("no heartbeat from the broker for \(timeout)")
                    case .invalidHeartbeat:
                        self.markUnavailable("the broker sent an invalid heartbeat interval")
                    case .unrecognizedEvent:
                        break
                    }
                } else if let failure = error as? BrokerFailure, failure.isEventsExpired {
                    self.state.requireSnapshot(
                        notice: "Event replay expired; refreshed from a new snapshot. Intermediate changes are not shown."
                    )
                    self.markUnavailable("event replay expired; refreshing")
                    continue
                } else {
                    let failure = BrokerFailure.from(error)
                    self.markUnavailable(
                        failure.code == "unavailable" && failure.reason == nil
                            ? "cannot connect; is `tuna service` running?" : failure.description)
                }
            }
            do {
                try await Task.sleep(for: self.reconnectDelay)
            } catch {
                return
            }
        }
    }

    private var historyUnavailable: Bool {
        if case .unavailable = self.state.recentLoad { return true }
        return false
    }

    private func markUnavailable(_ message: String) {
        if let heartbeat = self.unpublishedHeartbeat {
            self.state.lastUpdate = heartbeat
            self.unpublishedHeartbeat = nil
        }
        self.state.connection = .unavailable(message)
    }

    private func watch() async throws {
        let stream = self.client.events(after: self.state.lastEventSeq)
        self.lastMessage = .now
        self.timedOut = nil
        let consumer = Task { @MainActor [weak self] in
            for try await event in stream {
                guard let self else { return }
                try await self.receive(event)
            }
        }
        // Sleeps until the heartbeat deadline rather than polling, so an idle
        // monitor wakes about once per heartbeat.
        let watchdog = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                let remaining: Duration
                do {
                    guard let self else { return }
                    let timeout = self.heartbeatTimeout
                    remaining = timeout - (ContinuousClock.now - self.lastMessage)
                    if remaining <= .zero {
                        self.timedOut = timeout
                        consumer.cancel()
                        return
                    }
                }
                try? await Task.sleep(for: remaining)
            }
        }
        defer {
            consumer.cancel()
            watchdog.cancel()
        }
        do {
            try await withTaskCancellationHandler {
                try await consumer.value
            } onCancel: {
                consumer.cancel()
            }
        } catch {
            if let timeout = self.timedOut { throw Restart.heartbeatTimeout(timeout) }
            throw error
        }
        if let timeout = self.timedOut { throw Restart.heartbeatTimeout(timeout) }
        try Task.checkCancellation()
    }

    private func receive(_ event: Tuna_BrokerEvent) async throws {
        self.lastMessage = .now
        if case .heartbeat(let heartbeat) = event.event, heartbeat.hasHeartbeatInterval {
            let interval = heartbeat.heartbeatInterval
            guard interval.seconds >= 0, interval.seconds <= 315_576_000_000,
                interval.nanos >= 0, interval.nanos < 1_000_000_000
            else { throw Restart.invalidHeartbeat }
            if interval.seconds > 0 || interval.nanos > 0 {
                self.heartbeatInterval = .seconds(interval.seconds) + .nanoseconds(Int64(interval.nanos))
            }
        }
        // While live a heartbeat only proves liveness; it takes the full path
        // when it reveals a gap or must retry the history.
        if case .heartbeat = event.event, self.state.isLive, self.state.hasSnapshot,
            event.eventSeq <= self.state.lastEventSeq, !self.historyUnavailable
        {
            self.unpublishedHeartbeat = Date()
            return
        }
        let wasSnapshot: Bool
        if case .snapshot = event.event { wasSnapshot = true } else { wasSnapshot = false }
        let needsRefill: Bool
        if case .jobDeleted(let id) = event.event {
            needsRefill = self.state.recentLoad == .available
                && event.eventSeq > self.state.recentSnapshotSeq
                && self.state.recent.contains { $0.jobID == id }
        } else {
            needsRefill = false
        }
        let retryHistory: Bool
        if case .heartbeat = event.event, case .unavailable = self.state.recentLoad {
            retryHistory = true
        } else {
            retryHistory = false
        }
        switch self.state.apply(event, at: Date()) {
        case .gap:
            throw Restart.gap
        case .unrecognized:
            self.state.requireSnapshot(notice: "Received an unrecognized broker event; refreshing from a new snapshot.")
            self.markUnavailable("unrecognized broker event; refreshing")
            throw Restart.unrecognizedEvent
        case .applied:
            self.unpublishedHeartbeat = nil
        case .duplicate:
            break
        }
        if wasSnapshot || needsRefill || retryHistory {
            await self.refreshRecent()
            try Task.checkCancellation()
        }
        if !self.state.isLive {
            self.state.connection = .live
        }
    }

    private func refreshRecent() async {
        self.state.recentLoad = .loading
        do {
            let page = try await self.client.recentFinishedJobs(limit: UInt32(MonitorState.recentLimit))
            guard page.eventSeq >= self.state.lastEventSeq else {
                throw BrokerFailure(code: "error", message: "history is older than the event stream")
            }
            self.state.setRecent(page.jobs, through: page.eventSeq)
        } catch {
            self.state.recentLoad = .unavailable(BrokerFailure.from(error).description)
        }
    }

    /// Three missed broker heartbeats, but never less than the minimum.
    private var heartbeatTimeout: Duration {
        max(self.minimumHeartbeatTimeout, self.heartbeatInterval * 3)
    }

    private static func describe(_ error: any Error) -> String {
        switch error as? TunaContract.ServiceCompatibilityError {
        case .identityMismatch: "the service on this port is not a Tuna broker"
        case .incompatibleVersion: "the broker's protocol version is not supported by this monitor"
        case .missingProtocolVersion: "the broker did not report its protocol version"
        case .notLive: "the broker reports that it is not live"
        case nil: BrokerFailure.from(error).description
        }
    }
}
