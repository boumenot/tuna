import SwiftUI
import TunaContract
import TunaMonitorCore

struct JobContextView: View {
    let items: [JobSidebar.ContextItem]

    var body: some View {
        if !self.items.isEmpty {
            VStack(alignment: .leading, spacing: 3) {
                Text("Job context").font(.callout.bold()).padding(.top, 6)
                Grid(alignment: .leadingFirstTextBaseline, horizontalSpacing: 8, verticalSpacing: 2) {
                    ForEach(self.items, id: \.label) { item in
                        GridRow {
                            Text(item.label).foregroundStyle(.secondary)
                            Group {
                                if let url = item.url {
                                    Link(item.value, destination: url).help(item.help ?? url.absoluteString)
                                } else {
                                    Text(item.value).help(item.help ?? "")
                                }
                            }
                            .font(Self.monospaced(item.label) ? .callout.monospaced() : .callout)
                            .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                }
                .font(.callout)
            }
        }
    }

    private static func monospaced(_ label: String) -> Bool {
        ["Cwd", "Branch", "Agent session", "Commit", "PID"].contains(label)
    }
}

struct OutputPanelView: View {
    let panel: JobOutput.Panel
    let preferences: OutputPreferences
    let show: () -> Void

    static let anchor = "output-panel"

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(alignment: .firstTextBaseline) {
                Text(self.panel.button == "Show retained output" ? "Output · incomplete" : "Output")
                    .font(.callout.bold())
                Spacer()
                if let subtitle = self.panel.subtitle {
                    Text(subtitle).font(.caption).foregroundStyle(.secondary)
                }
            }
            .padding(.top, 6)
            if !self.panel.lines.isEmpty {
                OutputControls(preferences: self.preferences, compact: true)
                OutputTextView(
                    rows: self.panel.lines.map { .line($0) }, preferences: self.preferences,
                    tail: true, actionTitle: self.panel.button ?? "Show full output",
                    activate: self.panel.enabled ? self.show : nil
                )
                .background(Color.secondary.opacity(0.06), in: .rect(cornerRadius: 4))
                .overlay { RoundedRectangle(cornerRadius: 4).stroke(Color.secondary.opacity(0.2)) }
            }
            if let headline = self.panel.status.first {
                Text(headline).font(.callout.bold())
                ForEach(Array(self.panel.status.dropFirst()), id: \.self) { detail in
                    Text(detail).font(.callout).foregroundStyle(.secondary)
                }
            }
            if let note = self.panel.note {
                Text(note).font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
        }
        .id(Self.anchor)
    }
}

struct OutputControls: View {
    @Bindable var preferences: OutputPreferences
    var compact = false

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Picker("Time", selection: self.$preferences.timestampMode) {
                    ForEach(JobOutput.TimestampMode.allCases, id: \.self) { Text($0.title).tag($0) }
                }
                .fixedSize()
                if !self.compact { self.lineOptions }
            }
            if self.compact { self.lineOptions }
        }
        .font(.caption)
    }

    private var lineOptions: some View {
        HStack {
            Toggle("Wrap lines", isOn: self.$preferences.wrapLines).toggleStyle(.checkbox)
            Toggle("Colors", isOn: self.$preferences.colors).toggleStyle(.checkbox)
                .help("Render ANSI colors and text styles. Copying is always plain text.")
        }
        .fixedSize()
    }
}

struct OutputViewer: View {
    let job: Tuna_Job
    let reason: String?
    let initial: JobOutput.Full?
    let load: () async throws -> JobOutput.Full
    let close: () -> Void
    @State private var full: JobOutput.Full?
    @State private var error: String?
    @State private var filter: JobOutput.Filter
    let preferences: OutputPreferences

    init(
        job: Tuna_Job, reason: String?, initial: JobOutput.Full? = nil, filter: JobOutput.Filter = .all,
        preferences: OutputPreferences, load: @escaping () async throws -> JobOutput.Full, close: @escaping () -> Void
    ) {
        self.job = job
        self.reason = reason
        self.initial = initial
        self.load = load
        self.close = close
        self._full = State(initialValue: initial)
        self._filter = State(initialValue: JobOutput.availableFilter(initial?.summary, filter))
        self.preferences = preferences
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .firstTextBaseline) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(
                        ([Presentation.row(self.job, capacity: nil, now: nil).command] + [self.reason].compactMap { $0 })
                            .joined(separator: " · ")
                    )
                    .font(.headline.monospaced())
                    .lineLimit(1)
                    Text(
                        ([self.job.jobID] + [WorklogReference(self.job)?.qualifiedLabel].compactMap { $0 })
                            .joined(separator: " · ")
                    )
                    .font(.callout.monospaced())
                    .foregroundStyle(.secondary)
                }
                Spacer()
                Button("Back to selected job", action: self.close).keyboardShortcut(.cancelAction)
            }
            HStack {
                Picker("Streams", selection: self.$filter) {
                    ForEach(JobOutput.Filter.allCases, id: \.self) { filter in
                        Text(filter.title).tag(filter)
                            .selectionDisabled(!JobOutput.streamAvailable(self.full?.summary, filter))
                    }
                }
                .pickerStyle(.menu)
                .font(.caption)
                .fixedSize()
                OutputControls(preferences: self.preferences)
                Spacer()
            }
            Group {
                if let full = self.full {
                    OutputTextView(
                        rows: JobOutput.rows(full, filter: self.filter), preferences: self.preferences)
                } else if let error = self.error {
                    Text("Output unavailable: \(error)").foregroundStyle(.red)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    ProgressView("Loading output…").frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            .background(Color.secondary.opacity(0.06), in: .rect(cornerRadius: 4))
            .overlay { RoundedRectangle(cornerRadius: 4).stroke(Color.secondary.opacity(0.2)) }
            VStack(alignment: .leading, spacing: 2) {
                if let summary = self.full?.summary {
                    Text(
                        JobOutput.status(summary, finished: self.job.state == .finished).joined(
                            separator: " · ")
                    )
                    .font(.callout)
                }
                Text(JobOutput.viewerNote).font(.caption).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(12)
        .task {
            guard self.initial == nil else { return }
            do {
                let full = try await self.load()
                self.full = full
                self.filter = JobOutput.availableFilter(full.summary, self.filter)
            } catch {
                self.error = String(describing: error)
            }
        }
    }
}
