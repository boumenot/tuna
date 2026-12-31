import Foundation
import SwiftProtobuf
import TunaContract

/// A named, broker-independent monitor scenario from
/// `docs/design/monitor/fixtures`, shared with the Windows monitor. Loading
/// one replays its events through `MonitorState.apply` and `setRecent`, so
/// fixtures exercise the same paths as a live broker.
public struct MonitorFixture {
    public struct View: Sendable {
        public enum Page: String, Sendable {
            case active
            case finished
            case workload
        }

        public var page: Page
        public var tab: ActiveTab
        public var selectedJobID: String?
        public var finishedLimit: Int
        public var outcome: FinishedHistory.Outcome?
        public var worklogExpanded: Bool
        public var workloadWindow: WorkloadWindow
        /// Shows the full-output viewer for the selected job instead of the window.
        public var outputViewer: Bool
        public var outputFilter: JobOutput.Filter
        public var timestamps: Bool
        public var timestampMode: JobOutput.TimestampMode
        public var wrapLines: Bool
        public var colors: Bool
        public var outputTimeZone: TimeZone
        public var outputScrollX: Double
        /// Gives the inspector's output tail keyboard focus before capture.
        public var outputFocused: Bool
        /// Scrolls the inspector so the selected job's output panel is visible.
        public var revealOutput: Bool
    }

    public enum LoadError: Error, CustomStringConvertible {
        case invalid(String)

        public var description: String {
            switch self {
            case .invalid(let message): message
            }
        }
    }

    public var name: String
    public var description: String
    public var now: Date
    public var width: Int
    public var height: Int
    public var port: Int
    public var home: String
    public var sidebarIssueTitle: String?
    public var state: MonitorState
    public var view: View
    public var expect: [String: Any]
    /// The selected job's retained output for the viewer.
    public var fullOutput: JobOutput.Full?

    public static let fixedWidth = 1080
    public static let fixedHeight = 760

    public init(contentsOf url: URL) throws {
        try self.init(data: Data(contentsOf: url), name: url.deletingPathExtension().lastPathComponent)
    }

    public init(data: Data, name: String) throws {
        guard let root = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw LoadError.invalid("\(name): the fixture is not a JSON object")
        }
        self.name = name
        self.description = root["description"] as? String ?? ""
        self.now = try Self.date(root["now"], "now", name)
        let window = root["window"] as? [String: Any] ?? [:]
        self.width = window["width"] as? Int ?? Self.fixedWidth
        self.height = window["height"] as? Int ?? Self.fixedHeight
        self.port = root["port"] as? Int ?? 49783
        self.home = root["home"] as? String ?? "/home/user"
        self.sidebarIssueTitle = root["sidebarIssueTitle"] as? String

        var state = MonitorState()
        let applied = try root["lastUpdate"].map { try Self.date($0, "lastUpdate", name) } ?? self.now
        for (index, value) in (root["events"] as? [Any] ?? []).enumerated() {
            let event = try Self.message(Tuna_BrokerEvent.self, value, "events[\(index)]", name)
            guard state.apply(event, at: applied) == .applied else {
                throw LoadError.invalid("\(name): events[\(index)] was not applied")
            }
        }
        if let health = root["health"] {
            state.health = try Self.message(Tuna_Health.self, health, "health", name)
        }
        if let recent = root["recent"] as? [String: Any] {
            let jobs = try (recent["jobs"] as? [Any] ?? []).enumerated().map {
                try Self.message(Tuna_Job.self, $1, "recent.jobs[\($0)]", name)
            }
            let seq = (recent["eventSeq"] as? NSNumber)?.int64Value ?? state.lastEventSeq
            guard seq >= state.lastEventSeq else {
                throw LoadError.invalid("\(name): recent.eventSeq is older than the events")
            }
            state.setRecent(jobs, through: seq)
        }
        let connection = root["connection"] as? [String: Any] ?? [:]
        let message = connection["message"] as? String ?? ""
        switch connection["kind"] as? String ?? "live" {
        case "live": state.connection = .live
        case "connecting": state.connection = .connecting
        case "unavailable": state.connection = .unavailable(message)
        case "incompatible": state.connection = .incompatible(message)
        case "brokerError": state.connection = .brokerError(message)
        case let other: throw LoadError.invalid("\(name): unknown connection kind \(other)")
        }
        state.notice = root["notice"] as? String
        state.controlError = root["controlError"] as? String

        let view = root["view"] as? [String: Any] ?? [:]
        guard let workloadWindow = WorkloadWindow(rawValue: view["workloadWindow"] as? String ?? "24h") else {
            throw LoadError.invalid("\(name): unknown workloadWindow")
        }
        if let analytics = root["analytics"] {
            state.analytics = try Self.message(
                Tuna_GetJobAnalyticsResponse.self, analytics, "analytics", name)
            state.analyticsWindow = workloadWindow
            state.analyticsLoad = .available
        }
        let analyticsError = root["analyticsError"] as? String ?? ""
        switch root["analyticsLoad"] as? String {
        case nil: break
        case "loading": state.analyticsLoad = .loading
        case "unsupported": state.analyticsLoad = .unsupported
        case "unavailable": state.analyticsLoad = .unavailable(analyticsError)
        case let other?: throw LoadError.invalid("\(name): unknown analyticsLoad \(other)")
        }
        if let output = root["output"] {
            state.output = try Self.message(Tuna_GetJobOutputResponse.self, output, "output", name)
            state.outputJobID = view["selectedJobId"] as? String
            state.outputLoad = .available
        }
        switch root["outputLoad"] as? String {
        case nil: break
        case "loading": state.outputLoad = .loading
        case "unsupported": state.outputLoad = .unsupported
        case "unavailable": state.outputLoad = .unavailable(root["outputError"] as? String ?? "")
        case let other?: throw LoadError.invalid("\(name): unknown outputLoad \(other)")
        }
        if root["outputLoad"] != nil { state.outputJobID = view["selectedJobId"] as? String }
        if let full = root["fullOutput"] {
            let response = try Self.message(Tuna_GetJobOutputResponse.self, full, "fullOutput", name)
            self.fullOutput = JobOutput.Full(
                summary: response.hasSummary ? response.summary : nil, lines: response.lines)
        }
        self.state = state

        guard let filter = JobOutput.Filter(rawValue: view["outputFilter"] as? String ?? "all") else {
            throw LoadError.invalid("\(name): unknown outputFilter")
        }
        guard
            let timestampMode = JobOutput.TimestampMode(
                rawValue: view["timestampMode"] as? String
                    ?? ((view["timestamps"] as? Bool ?? false) ? "elapsed" : "off")),
            let outputTimeZone = TimeZone(identifier: view["outputTimeZone"] as? String ?? "UTC")
        else { throw LoadError.invalid("\(name): unknown timestampMode or outputTimeZone") }
        guard let page = View.Page(rawValue: view["page"] as? String ?? "active"),
            let tab = ActiveTab(rawValue: view["tab"] as? String ?? "active")
        else { throw LoadError.invalid("\(name): unknown view page or tab") }
        let outcome = try (view["outcome"] as? String).map {
            guard let outcome = FinishedHistory.Outcome(rawValue: $0) else {
                throw LoadError.invalid("\(name): unknown outcome \($0)")
            }
            return outcome
        }
        let limit = view["finishedLimit"] as? Int ?? FinishedHistory.defaultLimit
        guard FinishedHistory.availableLimits.contains(limit) else {
            throw LoadError.invalid("\(name): finishedLimit \(limit) is not an available window")
        }
        self.view = View(
            page: page, tab: tab, selectedJobID: view["selectedJobId"] as? String, finishedLimit: limit,
            outcome: outcome, worklogExpanded: view["worklogExpanded"] as? Bool ?? false,
            workloadWindow: workloadWindow, outputViewer: view["outputViewer"] as? Bool ?? false,
            outputFilter: filter, timestamps: view["timestamps"] as? Bool ?? false,
            timestampMode: timestampMode, wrapLines: view["wrapLines"] as? Bool ?? false,
            colors: view["colors"] as? Bool ?? true,
            outputTimeZone: outputTimeZone, outputScrollX: view["outputScrollX"] as? Double ?? 0,
            outputFocused: view["outputFocused"] as? Bool ?? false,
            revealOutput: view["revealOutput"] as? Bool ?? false)
        self.expect = root["expect"] as? [String: Any] ?? [:]
    }

    /// The observation time for ages: `now` while live, otherwise frozen.
    public var observedAt: Date? { Presentation.observationTime(self.state, now: self.now) }

    private static func date(_ value: Any?, _ field: String, _ name: String) throws -> Date {
        guard let text = value as? String, let date = ISO8601DateFormatter().date(from: text) else {
            throw LoadError.invalid("\(name): \(field) must be an ISO 8601 UTC time")
        }
        return date
    }

    private static func message<M: SwiftProtobuf.Message>(
        _ type: M.Type, _ value: Any, _ field: String, _ name: String
    ) throws -> M {
        do {
            let data = try JSONSerialization.data(withJSONObject: value)
            return try M(jsonUTF8Data: data)
        } catch {
            throw LoadError.invalid("\(name): \(field): \(error)")
        }
    }
}
