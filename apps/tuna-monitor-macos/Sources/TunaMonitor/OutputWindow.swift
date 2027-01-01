import Observation
import SwiftUI
import TunaContract
import TunaMonitorCore

@MainActor
@Observable
final class OutputWindows {
    static let id = "output"
    let preferences: OutputPreferences
    private(set) var jobs: [String: Tuna_Job] = [:]

    init(preferences: OutputPreferences) {
        self.preferences = preferences
    }

    func open(_ job: Tuna_Job, with openWindow: OpenWindowAction) {
        self.jobs[job.jobID] = job
        openWindow(id: Self.id, value: job.jobID)
    }

    func closeAll(with dismissWindow: DismissWindowAction) {
        for jobID in self.jobs.keys { dismissWindow(id: Self.id, value: jobID) }
        self.jobs.removeAll()
    }
}

struct OutputWindow: View {
    let jobID: String
    let outputs: OutputWindows
    let session: MonitorSession
    @Environment(\.dismissWindow) private var dismissWindow

    var body: some View {
        Group {
            if let job = self.outputs.jobs[self.jobID] {
                let session = self.session
                let jobID = self.jobID
                OutputViewer(
                    job: job, reason: FailureReason.of(job)?.reason, preferences: self.outputs.preferences,
                    load: { try await session.fullOutput(jobID) },
                    close: { self.dismissWindow() }
                )
                .navigationTitle("Output · \(Presentation.row(job, capacity: nil, now: nil).command)")
            } else {
                Text("This job's output is no longer available.")
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .navigationTitle("Output")
            }
        }
        .frame(minWidth: 760, minHeight: 480)
    }
}
