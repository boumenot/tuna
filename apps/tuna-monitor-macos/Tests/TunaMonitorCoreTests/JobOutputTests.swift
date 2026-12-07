import Foundation
import SwiftProtobuf
import Testing
import TunaContract

@testable import TunaMonitorCore

/// Checks `docs/design/monitor/output-status.json`, which the Windows Core
/// and the CLI also check, and the output load and viewer rows.
@Suite struct JobOutputTests {
    static var file: [String: Any] {
        let url = MonitorFixtureTests.directory.deletingLastPathComponent().appendingPathComponent("output-status.json")
        guard let data = try? Data(contentsOf: url),
            let file = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        else { return [:] }
        return file
    }

    static func json(_ value: Any?) -> String {
        String(decoding: (try? JSONSerialization.data(withJSONObject: value ?? [:], options: [.fragmentsAllowed])) ?? Data(), as: UTF8.self)
    }

    @Test func sharedStatusCases() throws {
        let cases = Self.file["cases"] as? [[String: Any]] ?? []
        #expect(cases.count >= 8)
        for entry in cases {
            let name = entry["name"] as? String ?? ""
            let summary = try Tuna_OutputSummary(jsonString: Self.json(entry["summary"]))
            let finished = entry["finished"] as? Bool ?? true
            #expect(JobOutput.status(summary, finished: finished) == entry["status"] as? [String], "\(name)")
            let button = JobOutput.button(summary, finished: finished)
            #expect(button.title == entry["button"] as? String, "\(name)")
            #expect(button.enabled == entry["enabled"] as? Bool, "\(name)")
            #expect(JobOutput.note(summary) == entry["note"] as? String, "\(name)")
            if let marker = entry["marker"] as? String {
                #expect(JobOutput.skippedMarker(summary) == marker, "\(name)")
            }
        }
    }

    @Test func sharedFormattingCases() throws {
        for entry in Self.file["elapsed"] as? [[String: Any]] ?? [] {
            let duration = try Google_Protobuf_Duration(jsonString: Self.json(entry["elapsed"]))
            #expect(JobOutput.elapsed(duration) == entry["text"] as? String)
        }
        for entry in Self.file["bytes"] as? [[String: Any]] ?? [] {
            #expect(JobOutput.bytes(Int64(entry["bytes"] as? String ?? "") ?? -1) == entry["text"] as? String)
        }
    }

    static func line(_ index: UInt64, _ stream: Tuna_OutputStream, _ text: String, newline: Bool = true) -> Tuna_OutputLine {
        var line = Tuna_OutputLine()
        line.index = index
        line.stream = stream
        line.text = text
        line.newline = newline
        line.elapsed = Google_Protobuf_Duration(seconds: Int64(index), nanos: 0)
        return line
    }

    @Test func rowsJoinPartialRecordsAndKeepTheMarkerWhenFiltering() {
        var summary = Tuna_OutputSummary()
        summary.capture.stdout = .captured
        summary.capture.stderr = .captured
        summary.skippedFromIndex = 3
        summary.skippedRecords = 5
        summary.skippedBytes = 2048
        summary.skippedLines = 1234
        let full = JobOutput.Full(summary: summary, lines: [
            Self.line(0, .stdout, "a", newline: false), Self.line(1, .stdout, "b"), Self.line(2, .stderr, "e"),
            Self.line(8, .stdout, "c"), Self.line(9, .stderr, "f"),
        ])
        let all = JobOutput.rows(full, filter: .all).map(Self.describe)
        #expect(all == ["0 out ab", "2 err e", "··· 2 KiB, 1,234 lines skipped ···", "8 out c", "9 err f"])
        let errors = JobOutput.rows(full, filter: .stderr).map(Self.describe)
        #expect(errors == ["2 err e", "··· 2 KiB, 1,234 lines skipped ···", "9 err f"])
    }

    static func describe(_ row: JobOutput.Row) -> String {
        switch row {
        case .line(let line): "\(line.id) \(line.stderr ? "err" : "out") \(line.text)"
        case .skipped(let text): text
        }
    }

    @Test @MainActor func outputFromAnOlderBrokerIsUnsupported() async {
        let broker = FakeBroker()
        let session = MonitorSession(client: broker)
        await session.loadOutput("job-1")
        #expect(session.state.outputLoad == .unsupported)
        #expect(broker.snapshot.outputRequests.map(\.tail) == [JobOutput.tailLines])
        var job = Tuna_Job()
        job.jobID = "job-1"
        job.state = .finished
        #expect(JobOutput.panel(session.state, job: job)?.status == ["Output not available", "This broker does not record job output"])
    }

    @Test @MainActor func fullOutputFollowsPages() async throws {
        let broker = FakeBroker()
        var first = Tuna_GetJobOutputResponse()
        first.lines = [Self.line(0, .stdout, "a")]
        first.more = true
        first.nextIndex = 1
        var second = Tuna_GetJobOutputResponse()
        second.summary = Tuna_OutputSummary()
        second.lines = [Self.line(1, .stderr, "b")]
        broker.setOutput([.success(first), .success(second)])
        let session = MonitorSession(client: broker)
        let full = try await session.fullOutput("job-1")
        #expect(full.lines.map(\.text) == ["a", "b"])
        #expect(broker.snapshot.outputRequests.map(\.startIndex) == [0, 1])
        #expect(broker.snapshot.outputRequests.allSatisfy { $0.limit == JobOutput.pageLimit && $0.tail == 0 })
    }
}
