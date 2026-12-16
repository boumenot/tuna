import TunaContract
import SwiftUI
import TunaMonitorCore

struct MonitorView: View {
    let session: MonitorSession
    let port: Int
    let diagnostics: DiagnosticsHost.Status
    let metadata: JobMetadata
    /// Set for fixture renders: a fixed clock and the view to show.
    var fixture: MonitorFixture?
    @State private var dockTile = DockTileView(frame: NSRect(x: 0, y: 0, width: 128, height: 128))
    @State private var page: MonitorFixture.View.Page
    /// The job whose full output the viewer sheet shows.
    @State private var viewerJob: Tuna_Job?
    @State private var outputPreferences: OutputPreferences

    init(
        session: MonitorSession, port: Int, diagnostics: DiagnosticsHost.Status, metadata: JobMetadata,
        fixture: MonitorFixture? = nil
    ) {
        self.session = session
        self.port = port
        self.diagnostics = diagnostics
        self.metadata = metadata
        self.fixture = fixture
        self._page = State(initialValue: fixture?.view.page ?? .active)
        self._outputPreferences = State(initialValue: OutputPreferences(fixture: fixture?.view))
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
                        initial: self.fixture?.view
                    ) { job, now in
                        self.activeDetails(job, state: state, now: now)
                    }
                case .finished:
                    // Finished rows show no time-dependent text, so they need no clock.
                    FinishedHistoryView(state: state, initial: self.fixture?.view) { job in
                        self.finishedDetails(job, state: state, now: self.fixture?.now ?? Date())
                    }
                case .workload:
                    WorkloadView(
                        session: self.session, state: state, initial: self.fixture?.view, live: self.fixture == nil)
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
        .sheet(
            isPresented: Binding(get: { self.viewerJob != nil }, set: { if !$0 { self.viewerJob = nil } })
        ) {
            if let job = self.viewerJob {
                self.outputViewer(job).frame(minWidth: 760, idealWidth: 900, minHeight: 480, idealHeight: 640)
            }
        }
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
            if let line = Presentation.statusLine(state) {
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

    /// The inspector's details for running or queued work, below its id,
    /// headline, actions and command.
    @ViewBuilder
    private func activeDetails(_ job: Tuna_Job, state: MonitorState, now: Date?) -> some View {
        let row = Presentation.row(job, capacity: state.status?.capacity, now: now)
        VStack(alignment: .leading, spacing: 4) {
            Text(row.summary).font(.callout)
            ForEach(row.warnings, id: \.self) { warning in
                Label(warning, systemImage: "exclamationmark.triangle.fill")
                    .font(.callout)
                    .foregroundStyle(.orange)
            }
            ForEach(row.details, id: \.self) { Text($0).font(.callout).foregroundStyle(.secondary) }
            if let worklog = row.worklog { self.worklogLink(worklog, cwd: row.cwd) }
            if let session = row.session { Self.sessionLink(session) }
            if let cwd = row.cwd { self.checkoutLink(cwd, display: row.cwdDisplay ?? cwd) }
        }
        .textSelection(.enabled)
    }

    @ViewBuilder
    private func finishedDetails(_ job: Tuna_Job, state: MonitorState, now: Date) -> some View {
        let row = Presentation.row(job, capacity: state.status?.capacity, now: now)
        VStack(alignment: .leading, spacing: 5) {
            Text(row.command)
                .font(.callout.monospaced())
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(7)
                .background(Color.secondary.opacity(0.08), in: .rect(cornerRadius: 4))
                .overlay { RoundedRectangle(cornerRadius: 4).stroke(Color.secondary.opacity(0.2)) }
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
            }
            if row.forced {
                Text("FORCED")
                    .font(.callout.bold())
                    .foregroundStyle(.orange)
                    .help("Force-started: admitted out of order, bypassing resource checks")
            }
            Text(row.summary).font(.callout)
            if reason == nil, job.hasOutcome, job.outcome.hasDetail {
                Text(job.outcome.detail).font(.callout)
            }
            if job.hasCancelRequestedAt {
                let when = Presentation.eventTimeText(job.cancelRequestedAt.date)
                Text("Cancellation requested \(when)").font(.callout)
                if job.hasCancelReason { Text("Reason: \(job.cancelReason)").font(.callout) }
                if job.hasCancelAcknowledgedAt {
                    let when = Presentation.eventTimeText(job.cancelAcknowledgedAt.date)
                    Text("Cancellation acknowledged \(when)").font(.callout)
                }
                if job.hasOutcome, job.outcome.kind == .signaled {
                    Text("A request does not establish what caused the signal.")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }
            }
            JobContextView(items: JobOutput.context(job))
            if let panel = JobOutput.panel(state, job: job) {
                OutputPanelView(panel: panel, preferences: self.outputPreferences) { self.viewerJob = job }
            }
            if let worklog = row.worklog { self.worklogLink(worklog, cwd: row.cwd) }
            if let session = row.session { Self.sessionLink(session) }
            if let cwd = row.cwd { self.checkoutLink(cwd, display: row.cwdDisplay ?? cwd) }
            ForEach(row.details, id: \.self) { Text($0).font(.callout).foregroundStyle(.secondary) }
            if job.attribution.hasBuildTarget { Text("Target: \(job.attribution.buildTarget)").font(.callout) }
            if job.attribution.hasBuildConfiguration {
                Text("Configuration: \(job.attribution.buildConfiguration)").font(.callout)
            }
            self.finishedResources(job)
            ForEach(row.warnings, id: \.self) { warning in
                Label(warning, systemImage: "exclamationmark.triangle.fill")
                    .font(.callout)
                    .foregroundStyle(.orange)
            }
        }
        .textSelection(.enabled)
        .task(id: job.jobID) {
            if self.fixture == nil { await self.session.loadOutput(job.jobID) }
        }
    }

    /// The full-output viewer, as a sheet over the window or, for a fixture
    /// render, in place of it.
    @ViewBuilder
    private func outputViewer(_ job: Tuna_Job, initial: JobOutput.Full? = nil) -> some View {
        let session = self.session
        let jobID = job.jobID
        OutputViewer(
            job: job, reason: FailureReason.of(job)?.reason, initial: initial,
            filter: self.fixture?.view.outputFilter ?? .all, preferences: self.outputPreferences,
            load: { try await session.fullOutput(jobID) },
            close: { self.viewerJob = nil })
    }

    @ViewBuilder
    private func finishedResources(_ job: Tuna_Job) -> some View {
        if job.hasResources {
            let resources = job.resources
            if resources.hasCpuTime {
                let cpu = FinishedHistory.measurement(seconds: resources.cpuTime.seconds, nanos: resources.cpuTime.nanos)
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

    @ViewBuilder
    private func worklogLink(_ worklog: WorklogReference, cwd: String?) -> some View {
        let label = worklog.qualifiedLabel
        switch self.metadata.issue(worklog, cwd: cwd) {
        case .resolved(let issue):
            if let url = issue.url ?? worklog.url {
                Link("\(label) \(issue.title)", destination: url).font(.callout)
            } else {
                Text("\(label) \(issue.title)").font(.callout)
            }
        case .loading:
            Self.worklogFallback(worklog, label: label, note: "Loading title…")
        case .unavailable:
            Self.worklogFallback(worklog, label: label, note: "Title unavailable")
        }
    }

    /// The recorded issue link stays usable when `gh` cannot supply a title.
    @ViewBuilder
    private static func worklogFallback(_ worklog: WorklogReference, label: String, note: String) -> some View {
        HStack(spacing: 4) {
            if let url = worklog.url {
                Link(label, destination: url)
            } else {
                Text(label)
            }
            Text(note).foregroundStyle(.secondary)
        }
        .font(.callout)
    }

    @ViewBuilder
    private static func sessionLink(_ session: AgentSession) -> some View {
        if let url = session.url {
            Link("Copilot session \(session.id.prefix(8))", destination: url)
                .font(.callout)
                .help("Open session \(session.id) in the GitHub Copilot app")
        } else {
            Text("Agent session \(session.id)").font(.callout).foregroundStyle(.secondary)
        }
    }

    @ViewBuilder
    private func checkoutLink(_ cwd: String, display: String) -> some View {
        if case .resolved(let checkout) = self.metadata.checkout(cwd), let directory = checkout.directory {
            let branch = checkout.branch.map { " · \($0)" } ?? ""
            Link(
                Presentation.homeRelative(directory) + branch,
                destination: URL(fileURLWithPath: directory, isDirectory: true)
            )
            .font(.callout)
            .help("Open the checkout in Finder")
            if directory != cwd {
                Text("in \(display)").font(.callout).foregroundStyle(.secondary)
            }
        } else {
            Link(display, destination: URL(fileURLWithPath: cwd, isDirectory: true))
                .font(.callout)
                .help("Open the working directory in Finder")
        }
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
