import SwiftUI
import TunaContract
import TunaMonitorCore

struct MonitorView: View {
    let session: MonitorSession
    let port: Int
    let diagnostics: DiagnosticsHost.Status
    let metadata: JobMetadata
    var fixture: MonitorFixture?
    @State private var dockTile = DockTileView(frame: NSRect(x: 0, y: 0, width: 128, height: 128))
    @State private var page: MonitorFixture.View.Page
    @State private var activeTab: ActiveTab
    @State private var activeJobID: String?
    @State private var finishedLimit: Int
    @State private var finishedOutcome: FinishedHistory.Outcome?
    @State private var finishedWorklog: FinishedHistory.Worklog?
    @State private var finishedJobID: String?
    @State private var workloadWindow: WorkloadWindow
    @State private var outputs: OutputWindows
    @Environment(\.openWindow) private var openWindow
    @Environment(\.dismissWindow) private var dismissWindow

    init(
        session: MonitorSession, port: Int, diagnostics: DiagnosticsHost.Status, metadata: JobMetadata,
        outputs: OutputWindows? = nil, fixture: MonitorFixture? = nil
    ) {
        self.session = session
        self.port = port
        self.diagnostics = diagnostics
        self.metadata = metadata
        self.fixture = fixture
        self._page = State(initialValue: fixture?.view.page ?? .active)
        self._activeTab = State(initialValue: fixture?.view.tab ?? .active)
        self._activeJobID = State(initialValue: fixture?.view.selectedJobID)
        self._finishedLimit = State(initialValue: fixture?.view.finishedLimit ?? FinishedHistory.defaultLimit)
        self._finishedOutcome = State(initialValue: fixture?.view.outcome)
        self._finishedJobID = State(initialValue: fixture?.view.selectedJobID)
        self._workloadWindow = State(initialValue: fixture?.view.workloadWindow ?? .defaultWindow)
        self._outputs = State(
            initialValue: outputs ?? OutputWindows(preferences: OutputPreferences(fixture: fixture?.view)))
    }

    var body: some View {
        let state = self.session.state
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Spacer()
                Picker("Page", selection: self.$page) {
                    Text("Running & queued").tag(MonitorFixture.View.Page.active)
                    Text("Recently finished").tag(MonitorFixture.View.Page.finished)
                    Text("Workload").tag(MonitorFixture.View.Page.workload)
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .fixedSize()
                Spacer()
            }
            .padding(.top, 8)
            TimelineView(MonitorClock(ticking: Presentation.headerNeedsClock(state))) { context in
                let _ = RedrawProbe.hit(.header)
                self.header(state, now: self.fixture?.now ?? context.date)
            }
            Divider()
            Group {
                let _ = RedrawProbe.hit(.page)
                switch self.page {
                case .active:
                    ActiveWorkView(
                        session: self.session, state: state,
                        clock: { Presentation.observationTime(state, now: self.fixture?.now ?? $0) },
                        tab: self.$activeTab, selectedID: self.$activeJobID,
                        matrixOpen: self.fixture?.view.worklogExpanded ?? false
                    ) { job in
                        self.activeDetails(job, state: state)
                    }
                case .finished:
                    FinishedHistoryView(
                        state: state, limit: self.$finishedLimit, outcome: self.$finishedOutcome,
                        worklog: self.$finishedWorklog, selectedID: self.$finishedJobID,
                        matrixOpen: self.fixture?.view.worklogExpanded ?? false,
                        revealOutput: self.fixture?.view.revealOutput ?? false
                    ) { job in
                        self.finishedDetails(job, state: state)
                    }
                case .workload:
                    WorkloadView(
                        session: self.session, state: state, live: self.fixture == nil, window: self.$workloadWindow)
                }
            }
            .opacity(state.isLive ? 1 : 0.6)
            if let error = state.controlError {
                Divider()
                Text(error)
                    .foregroundStyle(.red)
                    .textSelection(.enabled)
                    .padding(8)
            }
        }
        .alert(
            self.session.pendingConfirmation?.confirmation?.title ?? "",
            isPresented: Binding(
                get: { self.session.pendingConfirmation != nil },
                set: { if !$0 { self.session.dismissPending() } }
            ),
            presenting: self.session.pendingConfirmation?.confirmation
        ) { confirmation in
            Button(confirmation.confirmTitle, role: .destructive) { self.session.confirmPending() }
            Button(confirmation.keepTitle, role: .cancel) { self.session.dismissPending() }
        } message: { confirmation in
            Text(confirmation.message)
        }
        .dialogSuppressionToggle(
            "Do not prompt me again",
            isSuppressed: Binding(
                get: { self.session.suppressPendingConfirmation },
                set: { self.session.suppressPendingConfirmation = $0 }
            )
        )
        .overlay {
            if let fixture = self.fixture, fixture.view.outputViewer,
                let job = state.recent.first(where: { $0.jobID == fixture.view.selectedJobID })
            {
                self.outputViewer(job, initial: fixture.fullOutput ?? JobOutput.Full(summary: nil, lines: []))
                    .background(Color(nsColor: .windowBackgroundColor))
            }
        }
        .onChange(of: Presentation.dockTile(state), initial: true) { _, tile in
            if self.fixture == nil { self.dockTile.show(tile) }
        }
        .onDisappear {
            if self.fixture == nil { self.outputs.closeAll(with: self.dismissWindow) }
        }
    }

    @ViewBuilder
    private func header(_ state: MonitorState, now: Date) -> some View {
        let banner = Presentation.banner(state, port: self.port, now: now)
        VStack(alignment: .leading, spacing: 4) {
            HStack(alignment: .firstTextBaseline) {
                Image(systemName: Self.symbol(banner.tone, live: state.isLive))
                    .foregroundStyle(Self.color(banner.tone, live: state.isLive))
                Text(banner.title).font(.title3.bold())
                Spacer()
                if let status = state.status, status.queueMode != .maintenance {
                    let action: ControlAction = status.queueMode == .paused ? .resume : .pause
                    Button(action.title) { self.session.request(action) }
                        .disabled(!state.isLive || self.session.inFlight.contains(action))
                }
            }
            if let detail = banner.detail {
                Text(detail).foregroundStyle(.secondary)
            }
            if let line = Presentation.statusLine(state, now: now) {
                let lines = line.split(separator: "\n", maxSplits: 1).map(String.init)
                Text(lines[0])
                if lines.count > 1 {
                    Text(lines[1]).foregroundStyle(.orange)
                }
            }
            if let notice = state.notice {
                Text(notice).foregroundStyle(.orange)
            }
            switch self.diagnostics {
            case .off: EmptyView()
            case .starting(let port):
                Text(verbatim: "Diagnostics starting on 127.0.0.1:\(String(port))…")
                    .font(.callout).foregroundStyle(.secondary)
            case .listening(let port):
                let url = DiagnosticsServer.url(port: port)
                HStack(alignment: .firstTextBaseline, spacing: 4) {
                    Text("Diagnostics:").foregroundStyle(.secondary)
                    Link(url.absoluteString, destination: url)
                        .help("Open the diagnostics JSON in the default browser")
                }
                .font(.callout)
            case .failed(let message):
                Text("Diagnostics unavailable: \(message)").font(.callout).foregroundStyle(.red)
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .textSelection(.enabled)
    }

    @ViewBuilder
    private func activeDetails(_ job: Tuna_Job, state: MonitorState) -> some View {
        let row = Presentation.row(job, capacity: state.status?.capacity, now: nil)
        VStack(alignment: .leading, spacing: 4) {
            self.commandBlock(job)
            ForEach(row.warnings, id: \.self) { warning in
                Label(warning, systemImage: "exclamationmark.triangle.fill")
                    .font(.callout)
                    .foregroundStyle(.orange)
                    .textSelection(.enabled)
            }
            self.sidebarMetadata(job, row: row, state: state)
            JobContextView(items: JobSidebar.context(job)).textSelection(.enabled)
        }
    }

    @ViewBuilder
    private func finishedDetails(_ job: Tuna_Job, state: MonitorState) -> some View {
        let row = Presentation.row(job, capacity: state.status?.capacity, now: nil)
        VStack(alignment: .leading, spacing: 5) {
            self.commandBlock(job)
            let reason = FailureReason.of(job)
            if let reason {
                let color = FinishedHistory.classify(job).color
                VStack(alignment: .leading, spacing: 2) {
                    Text(reason.reason).font(.callout.bold()).foregroundStyle(color)
                    if let detail = reason.detail {
                        Text(detail).font(.callout).fixedSize(horizontal: false, vertical: true)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(7)
                .background(color.opacity(0.08), in: .rect(cornerRadius: 4))
                .overlay { RoundedRectangle(cornerRadius: 4).stroke(color.opacity(0.3)) }
                .accessibilityElement(children: .combine)
                .textSelection(.enabled)
            }
            if row.forced {
                Text("FORCED")
                    .font(.callout.bold())
                    .foregroundStyle(.orange)
                    .help("Force-started: admitted out of order, bypassing resource checks")
            }
            if reason == nil, job.hasOutcome, job.outcome.hasDetail {
                Text(job.outcome.detail).font(.callout).textSelection(.enabled)
            }
            if job.hasCancelRequestedAt {
                let when = Presentation.eventTimeText(job.cancelRequestedAt.date)
                Text("Cancellation requested \(when)").font(.callout).textSelection(.enabled)
                if job.hasCancelReason {
                    Text("Reason: \(job.cancelReason)").font(.callout).textSelection(.enabled)
                }
                if job.hasCancelAcknowledgedAt {
                    let when = Presentation.eventTimeText(job.cancelAcknowledgedAt.date)
                    Text("Cancellation acknowledged \(when)").font(.callout).textSelection(.enabled)
                }
                if job.hasOutcome, job.outcome.kind == .signaled {
                    Text("A request does not establish what caused the signal.")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }
            }
            self.sidebarMetadata(job, row: row, state: state)
            JobContextView(items: JobSidebar.context(job)).textSelection(.enabled)
            if let panel = JobOutput.panel(state, job: job) {
                OutputPanelView(panel: panel, preferences: self.outputs.preferences) {
                    self.outputs.open(job, with: self.openWindow)
                }
            }
            if job.attribution.hasBuildTarget {
                Text("Target: \(job.attribution.buildTarget)").font(.callout).textSelection(.enabled)
            }
            if job.attribution.hasBuildConfiguration {
                Text("Configuration: \(job.attribution.buildConfiguration)").font(.callout).textSelection(.enabled)
            }
            Group { self.finishedResources(job) }.textSelection(.enabled)
            ForEach(row.warnings, id: \.self) { warning in
                Label(warning, systemImage: "exclamationmark.triangle.fill")
                    .font(.callout)
                    .foregroundStyle(.orange)
                    .textSelection(.enabled)
            }
        }
        .task(id: job.jobID) {
            if self.fixture == nil { await self.session.loadOutput(job.jobID) }
        }
    }

    private func outputViewer(_ job: Tuna_Job, initial: JobOutput.Full) -> some View {
        let session = self.session
        let jobID = job.jobID
        return OutputViewer(
            job: job, reason: FailureReason.of(job)?.reason, initial: initial,
            filter: self.fixture?.view.outputFilter ?? .all, preferences: self.outputs.preferences,
            load: { try await session.fullOutput(jobID) }, close: {})
    }

    @ViewBuilder
    private func finishedResources(_ job: Tuna_Job) -> some View {
        if job.hasResources {
            let resources = job.resources
            if resources.hasCpuTime {
                let cpu = FinishedHistory.measurement(
                    seconds: resources.cpuTime.seconds, nanos: resources.cpuTime.nanos)
                Text("Observed CPU \(FinishedHistory.formatElapsed(cpu))").font(.callout)
            } else {
                Text("Observed CPU not recorded").font(.callout).foregroundStyle(.secondary)
            }
            if resources.hasPeakCpuPercent {
                Text("Peak CPU \(resources.peakCpuPercent.formatted(.number.precision(.fractionLength(1))))%")
                    .font(.callout)
            }
            if resources.hasPeakCombinedRssBytes {
                Text("Peak observed RSS \(Presentation.bytes(resources.peakCombinedRssBytes))")
                    .font(.callout)
            }
            let completeness: String =
                switch resources.completeness {
                case .complete: "complete"
                case .partial: "partial"
                case .unavailable: "unavailable"
                default: "unspecified"
                }
            Text("Process-tree measurements: \(completeness) · \(resources.sampleCount) samples")
                .font(.callout)
                .foregroundStyle(.secondary)
            if resources.hasIncompletenessReason {
                Text(resources.incompletenessReason).font(.callout).foregroundStyle(.secondary)
            }
        } else {
            Text("Resource measurements not recorded").font(.callout).foregroundStyle(.secondary)
        }
    }

    private func commandBlock(_ job: Tuna_Job) -> some View {
        SidebarCommandView(command: JobSidebar.Command(job.command, home: self.fixture?.home ?? NSHomeDirectory()))
            .id(job.command)
    }

    @ViewBuilder
    private func sidebarMetadata(_ job: Tuna_Job, row: Presentation.JobRow, state: MonitorState) -> some View {
        if let worklog = row.worklog { self.worklogLink(worklog, cwd: row.cwd) }
        self.checkoutLink(job, cwd: row.cwd)
        #if arch(arm64)
            let arch: Tuna_ClientArchitecture = .arm64
        #else
            let arch: Tuna_ClientArchitecture = .amd64
        #endif
        let os = ProcessInfo.processInfo.operatingSystemVersion
        if let platform = JobSidebar.platform(
            job, brokerVersion: state.health?.serviceVersion, os: .macos,
            architecture: self.fixture == nil ? arch : .arm64,
            osVersion: self.fixture == nil ? "\(os.majorVersion).\(os.minorVersion).\(os.patchVersion)" : "26.1"
        ) {
            Text(platform).font(.callout).foregroundStyle(.secondary)
        }
        ForEach(JobSidebar.extraDetails(job, worklog: row.worklog), id: \.self) {
            Text($0).font(.callout).foregroundStyle(.secondary).textSelection(.enabled)
        }
    }

    @ViewBuilder
    private func worklogLink(_ worklog: WorklogReference, cwd: String?) -> some View {
        let metadata = self.metadata.issue(worklog, cwd: cwd)
        let fixtureTitle = self.fixture?.sidebarIssueTitle
        let label = JobSidebar.worklogLabel(worklog)
        VStack(alignment: .leading, spacing: 2) {
            switch metadata {
            case .resolved(let issue):
                let url = issue.url.flatMap { $0.scheme == "https" && $0.host != nil ? $0 : nil } ?? worklog.url
                Self.worklogLines(label: label, title: issue.title, url: url)
            case .loading:
                Self.worklogLines(label: label, title: nil, url: worklog.url)
                Text("Loading title…").foregroundStyle(.secondary)
            case .unavailable:
                Self.worklogLines(label: label, title: fixtureTitle, url: worklog.url)
                if fixtureTitle == nil { Text("Title unavailable").foregroundStyle(.secondary) }
            }
        }
        .lineLimit(1)
        .font(.callout)
    }

    @ViewBuilder
    private static func worklogLines(label: String, title: String?, url: URL?) -> some View {
        if let url {
            Link(destination: url) { Self.sidebarLinkText(label) }.help(title ?? url.absoluteString)
            if let title, let display = JobSidebar.issueTitle(title) {
                Link(destination: url) { Self.sidebarLinkText(display) }.help(title)
            }
        } else {
            Self.sidebarLinkText(label).help(title ?? label)
            if let title, let display = JobSidebar.issueTitle(title) { Self.sidebarLinkText(display).help(title) }
        }
    }

    private static func sidebarLinkText(_ text: String) -> some View {
        Text(verbatim: text)
            .lineLimit(1)
            .truncationMode(.tail)
            .frame(maxWidth: .infinity, alignment: .leading)
    }

    @ViewBuilder
    private func checkoutLink(_ job: Tuna_Job, cwd: String?) -> some View {
        if let cwd, cwd.hasPrefix("/") {
            let checkout = self.resolvedCheckout(cwd)
            SidebarCheckoutView(
                label: JobSidebar.branch(job, fallback: checkout?.branch) ?? "Open working directory",
                path: checkout?.directory ?? cwd)
        } else if let branch = JobSidebar.branch(job) {
            Text(verbatim: branch).font(.callout).help("Checkout directory unavailable")
        }
    }

    private func resolvedCheckout(_ cwd: String) -> Checkout? {
        if case .resolved(let checkout) = self.metadata.checkout(cwd) { return checkout }
        return nil
    }

    private static func symbol(_ tone: Presentation.Tone, live: Bool) -> String {
        switch tone {
        case .error: "xmark.octagon.fill"
        case .warning: "exclamationmark.triangle.fill"
        case .normal: live ? "checkmark.circle.fill" : "circle.dotted"
        }
    }

    private static func color(_ tone: Presentation.Tone, live: Bool) -> Color {
        switch tone {
        case .error: .red
        case .warning: .orange
        case .normal: live ? .green : .secondary
        }
    }
}
