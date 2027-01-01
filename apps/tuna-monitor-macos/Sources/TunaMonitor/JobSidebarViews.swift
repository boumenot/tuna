import AppKit
import SwiftUI
import TunaMonitorCore

struct SidebarCommandView: View {
    let command: JobSidebar.Command
    @State private var expanded = false

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            ScrollView(.horizontal) {
                VStack(alignment: .leading, spacing: 2) {
                    ForEach(0..<(self.expanded ? self.command.lines.count : self.command.initialLineCount), id: \.self)
                    { index in
                        let line = self.command.lines[index]
                        let flag = Text(verbatim: line.flag).foregroundColor(.secondary)
                        Text("\(flag)\(Text(verbatim: line.value))")
                            .fixedSize()
                            .padding(.leading, index == 0 ? 0 : 12)
                    }
                }
                .font(.callout.monospaced())
            }
            HStack {
                if self.command.initialLineCount < self.command.lines.count {
                    Button(self.expanded ? "Show fewer lines" : "Show all \(self.command.lines.count) lines") {
                        self.expanded.toggle()
                    }
                }
                Spacer()
                Button("Copy") { copySidebarText(self.command.original) }
                    .accessibilityLabel("Copy command")
            }
            .font(.callout)
            .buttonStyle(.borderless)
        }
        .padding(7)
        .background(Color.secondary.opacity(0.08), in: .rect(cornerRadius: 4))
        .overlay { RoundedRectangle(cornerRadius: 4).stroke(Color.secondary.opacity(0.2)) }
    }
}

struct SidebarHeading: View {
    let jobID: String?
    @State private var copied = false
    @State private var revert: Task<Void, Never>?

    var body: some View {
        HStack(spacing: 6) {
            Text("Selected job").font(.headline).help(self.jobID ?? "")
            if let jobID {
                Button {
                    if copySidebarText(jobID) { self.showCopied() }
                } label: {
                    Image(systemName: self.copied ? "checkmark" : "doc.on.doc")
                        .contentTransition(.symbolEffect(.replace))
                }
                .buttonStyle(.borderless)
                .foregroundStyle(self.copied ? AnyShapeStyle(.green) : AnyShapeStyle(.secondary))
                .help(self.copied ? "Copied" : "Copy job ID")
                .accessibilityLabel(self.copied ? "Copied job ID" : "Copy job ID")
            }
        }
        .onChange(of: self.jobID) {
            self.revert?.cancel()
            self.copied = false
        }
    }

    private func showCopied() {
        self.revert?.cancel()
        self.copied = true
        self.revert = Task {
            try? await Task.sleep(for: .seconds(1.5))
            if !Task.isCancelled { self.copied = false }
        }
    }
}

@MainActor
@discardableResult
func copySidebarText(_ text: String) -> Bool {
    NSPasteboard.general.clearContents()
    if NSPasteboard.general.setString(text, forType: .string) { return true }
    let alert = NSAlert()
    alert.messageText = "Could not copy to the clipboard"
    alert.runModal()
    return false
}

struct SidebarCheckoutView: View {
    let label: String
    let path: String
    @State private var error: String?

    var body: some View {
        Button {
            Task { await self.open() }
        } label: {
            Text(verbatim: self.label).lineLimit(1).foregroundStyle(Color(nsColor: .linkColor))
        }
        .buttonStyle(.borderless)
        .font(.callout)
        .help(self.path)
        .alert(
            "Could not open Terminal",
            isPresented: Binding(
                get: { self.error != nil },
                set: { if !$0 { self.error = nil } }
            )
        ) {
            Button("OK") { self.error = nil }
        } message: {
            Text(self.error ?? "")
        }
    }

    private func open() async {
        var isDirectory: ObjCBool = false
        guard self.path.hasPrefix("/"), !self.path.contains("\0"),
            FileManager.default.fileExists(atPath: self.path, isDirectory: &isDirectory), isDirectory.boolValue
        else {
            self.error = "The checkout directory no longer exists."
            return
        }
        let workspace = NSWorkspace.shared
        guard let terminal = workspace.urlForApplication(withBundleIdentifier: "com.apple.Terminal") else {
            self.error = "Terminal is unavailable."
            return
        }
        do {
            _ = try await workspace.open(
                [URL(fileURLWithPath: self.path, isDirectory: true)],
                withApplicationAt: terminal, configuration: NSWorkspace.OpenConfiguration())
        } catch {
            self.error = error.localizedDescription
        }
    }
}
