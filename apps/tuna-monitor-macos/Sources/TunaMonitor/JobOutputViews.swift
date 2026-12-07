import SwiftUI
import TunaContract
import TunaMonitorCore

/// The selected finished job's **Job context** list (C20).
struct JobContextView: View {
    let items: [JobOutput.ContextItem]

    var body: some View {
        if !self.items.isEmpty {
            VStack(alignment: .leading, spacing: 3) {
                Text("Job context").font(.callout.bold()).padding(.top, 6)
                Grid(alignment: .leadingFirstTextBaseline, horizontalSpacing: 8, verticalSpacing: 2) {
                    ForEach(self.items, id: \.label) { item in
                        GridRow {
                            Text(item.label).foregroundStyle(.secondary)
                            Text(item.value)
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
        ["Cwd", "Branch", "Agent session", "Commit"].contains(label)
    }
}

/// The selected finished job's **Output** block (C20).
struct OutputPanelView: View {
    let panel: JobOutput.Panel
    let show: () -> Void

    static let anchor = "output-panel"

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(alignment: .firstTextBaseline) {
                Text("Output").font(.callout.bold())
                Spacer()
                if let subtitle = self.panel.subtitle {
                    Text(subtitle).font(.caption).foregroundStyle(.secondary)
                }
            }
            .padding(.top, 6)
            if !self.panel.lines.isEmpty {
                ScrollView(.horizontal) {
                    VStack(alignment: .leading, spacing: 0) {
                        ForEach(self.panel.lines) { line in
                            OutputLineView(line: line, timestamps: false)
                        }
                    }
                    .padding(4)
                }
                .background(Color.secondary.opacity(0.06), in: .rect(cornerRadius: 4))
                .overlay { RoundedRectangle(cornerRadius: 4).stroke(Color.secondary.opacity(0.2)) }
                .accessibilityLabel(self.panel.subtitle ?? "Output")
            }
            if let headline = self.panel.status.first {
                Text(headline).font(.callout.bold())
                ForEach(Array(self.panel.status.dropFirst()), id: \.self) { detail in
                    Text(detail).font(.callout).foregroundStyle(.secondary)
                }
            }
            if let button = self.panel.button {
                Button(button, action: self.show).disabled(!self.panel.enabled)
            }
            if let note = self.panel.note {
                Text(note).font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
        }
        .id(Self.anchor)
    }
}

/// One output line: an optional elapsed column, the `err` badge and the
/// unwrapped text. Escape sequences are shown as received.
struct OutputLineView: View {
    let line: JobOutput.Line
    let timestamps: Bool

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 4) {
            if self.timestamps {
                Text(self.line.elapsed)
                    .foregroundStyle(.secondary)
                    .frame(width: 92, alignment: .trailing)
            }
            Text(self.line.stderr ? "err" : "")
                .font(.system(size: 9, weight: .semibold).monospaced())
                .foregroundStyle(.red)
                .frame(width: 20, alignment: .leading)
            Text(self.line.text)
                .lineLimit(1)
                .fixedSize(horizontal: true, vertical: false)
        }
        .font(.system(size: 11).monospaced())
        .padding(.vertical, 1)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(self.line.stderr ? Color.red.opacity(0.08) : .clear)
    }
}

/// The full-output viewer: header, stream filter, timestamps toggle, the
/// retained lines with the skipped marker, and the status and receive note.
struct OutputViewer: View {
    let job: Tuna_Job
    let reason: String?
    /// Set for fixture renders; otherwise `load` supplies the output.
    let initial: JobOutput.Full?
    let load: () async throws -> JobOutput.Full
    let close: () -> Void
    @State private var full: JobOutput.Full?
    @State private var error: String?
    @State private var filter: JobOutput.Filter
    @State private var timestamps: Bool

    init(
        job: Tuna_Job, reason: String?, initial: JobOutput.Full? = nil, filter: JobOutput.Filter = .all,
        timestamps: Bool = false, load: @escaping () async throws -> JobOutput.Full, close: @escaping () -> Void
    ) {
        self.job = job
        self.reason = reason
        self.initial = initial
        self.load = load
        self.close = close
        self._full = State(initialValue: initial)
        self._filter = State(initialValue: filter)
        self._timestamps = State(initialValue: timestamps)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .firstTextBaseline) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(([Presentation.row(self.job, capacity: nil, now: nil).command] + [self.reason].compactMap { $0 })
                        .joined(separator: " · "))
                        .font(.headline.monospaced())
                        .lineLimit(1)
                    Text(([self.job.jobID] + [WorklogReference(self.job)?.qualifiedLabel].compactMap { $0 })
                        .joined(separator: " · "))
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
                .pickerStyle(.segmented)
                .labelsHidden()
                .fixedSize()
                Toggle("Timestamps", isOn: self.$timestamps).toggleStyle(.checkbox)
                Spacer()
            }
            Group {
                if let full = self.full {
                    ScrollView([.vertical, .horizontal]) {
                        LazyVStack(alignment: .leading, spacing: 0) {
                            ForEach(JobOutput.rows(full, filter: self.filter)) { row in
                                switch row {
                                case .line(let line):
                                    OutputLineView(line: line, timestamps: self.timestamps)
                                case .skipped(let marker):
                                    Text(marker)
                                        .font(.system(size: 11).monospaced())
                                        .foregroundStyle(.secondary)
                                        .frame(maxWidth: .infinity)
                                        .padding(.vertical, 4)
                                        .background(Color.secondary.opacity(0.12))
                                }
                            }
                        }
                        .padding(4)
                        .textSelection(.enabled)
                    }
                    .defaultScrollAnchor(.topLeading)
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
                    Text(JobOutput.status(summary, finished: self.job.state == .finished).joined(separator: " · "))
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
                self.full = try await self.load()
            } catch {
                self.error = String(describing: error)
            }
        }
    }
}
