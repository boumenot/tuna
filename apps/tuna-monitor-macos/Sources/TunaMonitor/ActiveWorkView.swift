import SwiftUI
import TunaContract
import TunaMonitorCore

/// The Running & queued page (docs/design/monitor/README.md): capacity
/// slots, admission order, tabs, the worklog activity matrix, the running
/// and queued tables and the inspector.
struct ActiveWorkView<Details: View>: View {
    let session: MonitorSession
    let state: MonitorState
    /// The observation time; nil before any update.
    let now: Date?
    @ViewBuilder let details: (Tuna_Job) -> Details

    @State private var tab: ActiveTab = .active
    @State private var selectedID: String?
    @State private var matrixOpen = false

    init(
        session: MonitorSession, state: MonitorState, now: Date?, initial: MonitorFixture.View? = nil,
        @ViewBuilder details: @escaping (Tuna_Job) -> Details
    ) {
        self.session = session
        self.state = state
        self.now = now
        self.details = details
        if let initial {
            self._tab = State(initialValue: initial.tab)
            self._selectedID = State(initialValue: initial.selectedJobID)
            self._matrixOpen = State(initialValue: initial.worklogExpanded)
        }
    }

    var body: some View {
        let jobs = ActiveWork.jobs(self.state, tab: self.tab, now: self.now)
        let selected = jobs.first { $0.jobID == self.selectedID } ?? jobs.first
        HStack(spacing: 0) {
            VStack(alignment: .leading, spacing: 0) {
                self.strip
                Divider()
                self.tabs
                Divider()
                self.matrix
                Divider()
                self.tables(jobs, selected: selected?.jobID)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            Divider()
            self.inspector(selected)
                .frame(width: 290)
                .frame(maxHeight: .infinity)
                .background(Color.secondary.opacity(0.06))
        }
    }

    // MARK: Slots and admission order

    private var strip: some View {
        HStack(alignment: .top, spacing: 18) {
            VStack(alignment: .leading, spacing: 5) {
                HStack {
                    Text("Slots")
                    Spacer()
                    if let summary = ActiveWork.slotSummary(self.state) { Text(summary) }
                }
                .font(.callout)
                .foregroundStyle(.secondary)
                let slots = ActiveWork.slots(self.state, now: self.now)
                if slots.isEmpty && (self.state.status?.capacity ?? 0) == 0 {
                    Text("No capacity held").font(.callout).foregroundStyle(.secondary).frame(height: 22)
                } else {
                    let held = slots.reduce(0) { $0 + Int($1.weight) }
                    let free = max(0, Int(self.state.status?.capacity ?? 0) - held)
                    let units = CGFloat(held + free)
                    let gaps = CGFloat(max(0, slots.count + (free > 0 ? 1 : 0) - 1)) * 3
                    GeometryReader { geometry in
                        let unit = max(0, geometry.size.width - gaps) / max(1, units)
                        HStack(spacing: 3) {
                            ForEach(slots, id: \.id) { slot in
                                self.slot(slot).frame(width: unit * CGFloat(slot.weight))
                            }
                            if free > 0 {
                                RoundedRectangle(cornerRadius: 3)
                                    .fill(Color.secondary.opacity(0.15))
                                    .frame(width: unit * CGFloat(free))
                                    .help("\(free) free")
                            }
                        }
                    }
                    .frame(height: 22)
                }
            }
            .frame(width: 300)
            VStack(alignment: .leading, spacing: 5) {
                HStack {
                    Text("Admission order")
                    Spacer()
                    Text("head → · priority, then FIFO")
                }
                .font(.callout)
                .foregroundStyle(.secondary)
                let chips = ActiveWork.queueChips(self.state, now: self.now)
                if chips.isEmpty {
                    Text("Queue is empty").font(.callout).foregroundStyle(.secondary).frame(height: 22)
                } else {
                    ScrollView(.horizontal) {
                        HStack(spacing: 4) {
                            ForEach(chips, id: \.id) { chip in
                                Button {
                                    self.select(chip.id)
                                } label: {
                                    self.chip(chip)
                                }
                                .buttonStyle(.plain)
                                .help("Select queued job \(chip.text)")
                            }
                        }
                    }
                    .scrollIndicators(.hidden)
                    .frame(height: 22)
                }
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
    }

    private func slot(_ slot: ActiveWork.Slot) -> some View {
        let color: Color = slot.kind == .attention ? .orange : .blue
        return Text(slot.text)
            .font(.callout.bold())
            .foregroundStyle(slot.kind == .reserved ? color : .white)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(slot.kind == .reserved ? Color.clear : color, in: .rect(cornerRadius: 3))
            .overlay {
                if slot.kind == .reserved {
                    RoundedRectangle(cornerRadius: 3).stroke(color, style: StrokeStyle(lineWidth: 1.5, dash: [3, 2]))
                }
            }
            .help(slot.kind == .reserved ? "Reserved: capacity held before launch" : "Weight \(slot.weight)")
    }

    private func chip(_ chip: ActiveWork.QueueChip) -> some View {
        let color: Color = chip.attention ? .orange : chip.head ? .blue : .secondary
        return Text(chip.text)
            .font(.callout.monospacedDigit().weight(chip.head ? .semibold : .regular))
            .foregroundStyle(chip.attention || chip.head ? color : .primary)
            .padding(.horizontal, 6)
            .frame(height: 22)
            .overlay { RoundedRectangle(cornerRadius: 3).stroke(color.opacity(chip.head || chip.attention ? 0.8 : 0.35)) }
    }

    // MARK: Tabs and matrix

    private var tabs: some View {
        let counts = ActiveWork.counts(self.state, now: self.now)
        return HStack(spacing: 6) {
            ForEach(ActiveTab.allCases, id: \.self) { tab in
                Button {
                    self.tab = tab
                } label: {
                    Text("\(tab.title) \(counts[tab] ?? 0)")
                        .font(.callout.weight(self.tab == tab ? .semibold : .regular))
                        .foregroundStyle(self.tab == tab ? Color.blue : .primary)
                        .padding(.horizontal, 9)
                        .padding(.vertical, 4)
                        .background(
                            self.tab == tab ? Color.blue.opacity(0.14) : .clear, in: .rect(cornerRadius: 4)
                        )
                        .overlay {
                            RoundedRectangle(cornerRadius: 4)
                                .stroke(self.tab == tab ? Color.blue.opacity(0.7) : Color.secondary.opacity(0.3))
                        }
                }
                .buttonStyle(.plain)
                .accessibilityValue(self.tab == tab ? "Selected" : "")
            }
            Spacer()
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 7)
    }

    private var matrix: some View {
        let finishedLimit = FinishedHistory.defaultLimit
        let rows = ActiveWork.activity(self.state, finishedLimit: finishedLimit)
        return DisclosureGroup(isExpanded: self.$matrixOpen) {
            ScrollView {
                Grid(alignment: .leading, horizontalSpacing: 12, verticalSpacing: 3) {
                    GridRow {
                        Text("Worklog")
                        Text("Running").gridColumnAlignment(.trailing)
                        Text("Queued").gridColumnAlignment(.trailing)
                        Text("Finished").gridColumnAlignment(.trailing)
                    }
                    .foregroundStyle(.secondary)
                    ForEach(rows.indices, id: \.self) { index in
                        let row = rows[index]
                        GridRow {
                            Text(row.worklog.displayLabel())
                                .lineLimit(1)
                                .truncationMode(.middle)
                                .frame(maxWidth: .infinity, alignment: .leading)
                            Text("\(row.running)").monospacedDigit()
                            Text("\(row.queued)").monospacedDigit()
                            Text("\(row.finished)").monospacedDigit()
                        }
                    }
                }
                .font(.callout)
                .padding(.top, 4)
            }
            .frame(maxHeight: 130)
        } label: {
            HStack(spacing: 0) {
                Text("Worklog activity matrix")
                Text(" · \(rows.count) groups · running, queued and last \(finishedLimit) finished")
                    .foregroundStyle(.secondary)
            }
            .font(.callout)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
    }

    // MARK: Tables

    private func tables(_ jobs: [Tuna_Job], selected: String?) -> some View {
        let running = jobs.filter { $0.state != .queued }
        let queued = jobs.filter { $0.state == .queued }
        let showRunning = self.tab != .queued && (self.tab != .attention || !running.isEmpty)
        let showQueued = self.tab != .running && (self.tab != .attention || !queued.isEmpty)
        return ScrollView {
            VStack(alignment: .leading, spacing: 0) {
                if showRunning {
                    self.table(
                        "Running", jobs: running, columns: ("Start", "State · weight", "Elapsed so far"),
                        empty: "No running jobs", selected: selected)
                }
                if showQueued {
                    self.table(
                        "Queued", jobs: queued, columns: ("Queued", "Admission status", "Waiting so far"),
                        empty: "Queue is empty", selected: selected)
                }
                if !showRunning && !showQueued {
                    Text("Nothing needs attention").foregroundStyle(.secondary).padding(12)
                }
            }
        }
    }

    private func table(
        _ title: String, jobs: [Tuna_Job], columns: (String, String, String), empty: String, selected: String?
    ) -> some View {
        let rows = jobs.map { ActiveWork.compactRow($0, state: self.state, now: self.now) }
        let longest = rows.compactMap(\.seconds).max() ?? 0
        return VStack(alignment: .leading, spacing: 0) {
            Text("\(title) · \(jobs.count)")
                .font(.callout.bold())
                .foregroundStyle(.secondary)
                .padding(.horizontal, 12)
                .padding(.top, 8)
                .padding(.bottom, 4)
            HStack(spacing: 6) {
                Text(columns.0).frame(width: 64, alignment: .leading)
                Text("").frame(width: 22)
                Text("Command").frame(maxWidth: .infinity, alignment: .leading)
                Text(columns.1).frame(width: 190, alignment: .leading)
                Text("").frame(width: 60)
                Text(columns.2).frame(width: 92, alignment: .trailing)
            }
            .font(.callout)
            .foregroundStyle(.secondary)
            .padding(.horizontal, 12)
            .padding(.vertical, 4)
            .background(Color.secondary.opacity(0.06))
            Divider()
            if jobs.isEmpty {
                Text(empty).font(.callout).foregroundStyle(.secondary).padding(.horizontal, 12).padding(.vertical, 8)
                Divider()
            }
            ForEach(Array(zip(jobs, rows)), id: \.0.jobID) { job, row in
                self.row(job, row: row, longest: longest, selected: selected == job.jobID)
                Divider()
            }
        }
    }

    private func row(_ job: Tuna_Job, row: ActiveWork.CompactRow, longest: TimeInterval, selected: Bool) -> some View {
        let actions = ControlAction.jobActions(for: job, in: self.state.queue)
        return Button {
            self.select(job.jobID)
        } label: {
            HStack(spacing: 6) {
                Text(row.time.map(Presentation.shortTime) ?? "—")
                    .font(.callout.monospacedDigit())
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .frame(width: 64, alignment: .leading)
                self.marker(row)
                    .frame(width: 22)
                HStack(spacing: 5) {
                    if row.forced {
                        Text("FORCED")
                            .font(.caption.bold().monospaced())
                            .foregroundStyle(.orange)
                            .padding(.horizontal, 3)
                            .background(.orange.opacity(0.18), in: .rect(cornerRadius: 3))
                            .help("Force-started: admitted out of order, bypassing resource checks")
                    }
                    if let priority = row.priority {
                        Text("p\(priority)")
                            .font(.caption.bold().monospaced())
                            .foregroundStyle(Color.blue)
                            .padding(.horizontal, 3)
                            .background(Color.blue.opacity(0.14), in: .rect(cornerRadius: 3))
                            .help("Admission priority \(priority)")
                    }
                    Text(row.command)
                        .font(.body.monospaced())
                        .lineLimit(1)
                        .truncationMode(.tail)
                        .help(row.command)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                Text((row.attention ? "⚠ " : "") + "\(row.status) · w\(row.weight)")
                    .font(.callout)
                    .foregroundStyle(row.attention ? Color.orange : row.status == "Awaiting launch" ? .secondary : .primary)
                    .lineLimit(1)
                    .frame(width: 190, alignment: .leading)
                self.bar(row.seconds, longest: longest, color: row.position == nil ? (row.attention ? .orange : .blue) : .gray)
                    .frame(width: 60)
                Text(row.secondsText ?? "—")
                    .font(.callout.monospacedDigit())
                    .frame(width: 92, alignment: .trailing)
            }
            .padding(.horizontal, 12)
            .frame(height: 30)
            .contentShape(Rectangle())
            .background(selected ? Color.blue.opacity(0.14) : .clear)
            .overlay(alignment: .leading) {
                if selected { Rectangle().fill(Color.blue).frame(width: 3) }
            }
        }
        .buttonStyle(.plain)
        .contextMenu {
            ForEach(actions, id: \.self) { action in
                Button(action.title) { self.session.request(action) }
                    .disabled(!self.state.isLive || self.session.inFlight.contains(action))
            }
        }
        .accessibilityLabel("\(row.status), \(row.command)")
        .accessibilityValue(selected ? "Selected" : "")
    }

    @ViewBuilder
    private func marker(_ row: ActiveWork.CompactRow) -> some View {
        if let position = row.position {
            Text("\(position)")
                .font(.caption.bold().monospacedDigit())
                .frame(width: 20, height: 20)
                .overlay(Circle().stroke(Color.secondary.opacity(0.5)))
        } else {
            let stopping = row.status == "Cancelling" || row.status == "Terminating"
            Image(systemName: stopping ? "stop.fill" : "play.fill")
                .font(.system(size: 8))
                .foregroundStyle(row.attention ? Color.orange : .blue)
                .frame(width: 20, height: 20)
                .overlay(Circle().stroke(Color.secondary.opacity(0.5)))
        }
    }

    @ViewBuilder
    private func bar(_ seconds: TimeInterval?, longest: TimeInterval, color: Color) -> some View {
        if let seconds {
            GeometryReader { geometry in
                ZStack(alignment: .leading) {
                    Capsule().fill(Color.secondary.opacity(0.15))
                    Capsule()
                        .fill(color.opacity(0.8))
                        .frame(width: longest > 0 ? max(3, geometry.size.width * min(seconds / longest, 1)) : 3)
                }
            }
            .frame(height: 5)
            .help("Relative to the longest in this table")
        } else {
            Text("—").font(.callout).foregroundStyle(.secondary)
        }
    }

    // MARK: Inspector

    private func inspector(_ selected: Tuna_Job?) -> some View {
        let overview = ActiveWork.overview(self.state, now: self.now)
        return ScrollView {
            VStack(alignment: .leading, spacing: 0) {
                VStack(alignment: .leading, spacing: 5) {
                    Text(overview.title).font(.headline)
                    if let fraction = overview.fraction {
                        GeometryReader { geometry in
                            ZStack(alignment: .leading) {
                                Capsule().fill(Color.secondary.opacity(0.15))
                                Capsule().fill(Color.blue).frame(width: geometry.size.width * fraction)
                            }
                        }
                        .frame(height: 5)
                        .padding(.bottom, 3)
                    }
                    ForEach(overview.items, id: \.label) { item in
                        HStack {
                            Text(item.label).foregroundStyle(.secondary)
                            Spacer()
                            Text(item.value)
                                .monospacedDigit()
                                .foregroundStyle(item.attention ? Color.orange : .primary)
                                .lineLimit(1)
                        }
                        .font(.callout)
                    }
                }
                .padding(12)
                Divider()
                VStack(alignment: .leading, spacing: 6) {
                    Text("Selected job").font(.headline)
                    if let job = selected {
                        Text(job.jobID).font(.callout.monospaced()).foregroundStyle(.secondary)
                        Text(ActiveWork.headline(job, state: self.state, now: self.now)).font(.callout.bold())
                        let actions = ControlAction.jobActions(for: job, in: self.state.queue)
                        if !actions.isEmpty {
                            FlowLayout(spacing: 6) {
                                ForEach(actions, id: \.self) { action in
                                    Button(role: action.isCancel ? .destructive : nil) {
                                        self.session.request(action)
                                    } label: {
                                        Text(action.title).foregroundStyle(action.isCancel ? Color.red : .primary)
                                    }
                                    .disabled(!self.state.isLive || self.session.inFlight.contains(action))
                                }
                            }
                            .controlSize(.small)
                        }
                        Text(job.command)
                            .font(.callout.monospaced())
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(7)
                            .background(Color.secondary.opacity(0.08), in: .rect(cornerRadius: 4))
                            .overlay { RoundedRectangle(cornerRadius: 4).stroke(Color.secondary.opacity(0.2)) }
                            .textSelection(.enabled)
                        self.details(job)
                    } else {
                        Text("Select a running or queued job to see its details.")
                            .font(.callout)
                            .foregroundStyle(.secondary)
                    }
                }
                .padding(12)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private func select(_ id: String) {
        if !ActiveWork.jobs(self.state, tab: self.tab, now: self.now).contains(where: { $0.jobID == id }) {
            self.tab = .active
        }
        self.selectedID = id
    }
}

extension ControlAction {
    fileprivate var isCancel: Bool {
        if case .cancel = self { return true }
        return false
    }
}

/// Lays out its subviews left to right, wrapping to further rows as needed.
struct FlowLayout: Layout {
    var spacing: CGFloat

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let rows = self.rows(width: proposal.width ?? .infinity, subviews: subviews)
        let width = rows.map { $0.width }.max() ?? 0
        let height = rows.reduce(0) { $0 + $1.height } + self.spacing * CGFloat(max(0, rows.count - 1))
        return CGSize(width: width, height: height)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        var y = bounds.minY
        for row in self.rows(width: bounds.width, subviews: subviews) {
            var x = bounds.minX
            for index in row.indices {
                let size = subviews[index].sizeThatFits(.unspecified)
                subviews[index].place(at: CGPoint(x: x, y: y), proposal: ProposedViewSize(size))
                x += size.width + self.spacing
            }
            y += row.height + self.spacing
        }
    }

    private struct Row {
        var indices: [Int] = []
        var width: CGFloat = 0
        var height: CGFloat = 0
    }

    private func rows(width: CGFloat, subviews: Subviews) -> [Row] {
        var rows: [Row] = []
        var current = Row()
        for index in subviews.indices {
            let size = subviews[index].sizeThatFits(.unspecified)
            let needed = current.indices.isEmpty ? size.width : current.width + self.spacing + size.width
            if !current.indices.isEmpty, needed > width {
                rows.append(current)
                current = Row()
            }
            current.width = current.indices.isEmpty ? size.width : current.width + self.spacing + size.width
            current.height = max(current.height, size.height)
            current.indices.append(index)
        }
        if !current.indices.isEmpty { rows.append(current) }
        return rows
    }
}
