import Foundation
import SwiftProtobuf
import Testing
import TunaContract

@testable import TunaMonitorCore

/// Checks `docs/design/monitor/output-status.json`, which the Windows Core
/// and the CLI also check, and the output load and viewer rows.
@Suite struct JobOutputTests {
    static var file: [String: Any] {
        let url = MonitorFixtureTests.directory.deletingLastPathComponent().appendingPathComponent(
            "output-status.json")
        guard let data = try? Data(contentsOf: url),
            let file = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        else { return [:] }
        return file
    }

    static func json(_ value: Any?) -> String {
        String(
            decoding: (try? JSONSerialization.data(
                withJSONObject: value ?? [:], options: [.fragmentsAllowed])) ?? Data(), as: UTF8.self)
    }

    @Test func sharedStatusCases() throws {
        let cases = Self.file["cases"] as? [[String: Any]] ?? []
        #expect(cases.count >= 8)
        for entry in cases {
            let name = entry["name"] as? String ?? ""
            let summary = try Tuna_OutputSummary(jsonString: Self.json(entry["summary"]))
            let finished = entry["finished"] as? Bool ?? true
            #expect(
                JobOutput.status(summary, finished: finished) == entry["status"] as? [String], "\(name)")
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
            #expect(
                JobOutput.bytes(Int64(entry["bytes"] as? String ?? "") ?? -1) == entry["text"] as? String)
        }
    }

    @Test func ansiControlBytesAreNotDisplayOrCopyText() {
        let line = JobOutput.lines([
            Self.line(0, .stdout, "\u{1b}[31mred\u{1b}[0m \u{1b}]8;;https://example.invalid\u{7}link\u{1b}]8;;\u{7}")
        ])[0]
        #expect(line.text == "red link")
    }

    @Test func wallTimesUseCaptureStartAndTruncateAcrossMidnight() throws {
        var summary = Tuna_OutputSummary()
        summary.capture.startedAt = Google_Protobuf_Timestamp(
            seconds: 1_796_428_799, nanos: 999_999_000)
        var record = Self.line(0, .stderr, "first", newline: false)
        record.elapsed = Google_Protobuf_Duration(seconds: 0, nanos: 2_999)
        var continuation = Self.line(1, .stderr, " second")
        continuation.elapsed = Google_Protobuf_Duration(seconds: 1, nanos: 0)
        let line = try #require(
            JobOutput.lines([record, continuation], startedAt: summary.capture.startedAt).first)
        let utc = JobOutput.timestamp(line, mode: .utc, timeZone: TimeZone(secondsFromGMT: 0)!)
        #expect(utc.text == "2026-12-05 00:00:00.000001Z")
        #expect(utc.tooltip?.contains("UTC: 2026-12-05 00:00:00.000001Z") == true)
        let local = JobOutput.timestamp(
            line, mode: .local, timeZone: TimeZone(secondsFromGMT: -28_800)!)
        #expect(local.text == "16:00:00.000001")
        #expect(local.tooltip?.contains("Local: 2026-12-04 16:00:00.000001 -08:00") == true)
        #expect(line.text == "first second")
        #expect(JobOutput.timestamp(line, mode: .off).text == nil)
        #expect(JobOutput.timestamp(line, mode: .elapsed).text == "+0:00.000002")
        let missing = try #require(JobOutput.lines([record]).first)
        #expect(JobOutput.timestamp(missing, mode: .utc).text == "not recorded")
        record.clearElapsed()
        let missingElapsed = try #require(
            JobOutput.lines([record], startedAt: summary.capture.startedAt).first)
        #expect(JobOutput.timestamp(missingElapsed, mode: .utc).text == "not recorded")
    }

    static func line(
        _ index: UInt64, _ stream: Tuna_OutputStream, _ text: String, newline: Bool = true
    ) -> Tuna_OutputLine {
        var line = Tuna_OutputLine()
        line.index = index
        line.stream = stream
        line.text = text
        line.newline = newline
        line.elapsed = Google_Protobuf_Duration(seconds: Int64(index), nanos: 0)
        return line
    }

    @Test func localMidnightUsesTheDisplayedZoneAndPreviousLine() {
        let zone = TimeZone(secondsFromGMT: -28_800)!
        let start = Google_Protobuf_Timestamp(seconds: 1_796_457_599, nanos: 999_999_000)
        var first = Self.line(0, .stdout, "before")
        first.elapsed = Google_Protobuf_Duration(seconds: 0, nanos: 0)
        var next = Self.line(1, .stdout, "after")
        next.elapsed = Google_Protobuf_Duration(seconds: 0, nanos: 2_000)
        var last = Self.line(2, .stdout, "same day")
        last.elapsed = Google_Protobuf_Duration(seconds: 1, nanos: 0)
        let lines = JobOutput.lines([first, next, last], startedAt: start)
        #expect(
            JobOutput.timestamp(lines[1], mode: .local, previous: lines[0], timeZone: zone).text
                == "2026-12-05 00:00:00.000001")
        #expect(
            JobOutput.timestamp(lines[2], mode: .local, previous: lines[1], timeZone: zone).text == "00:00:00.999999")
        #expect(
            JobOutput.timestamp(lines[1], mode: .utc, previous: lines[0], timeZone: zone).text == "08:00:00.000001Z")
    }

    @Test func emptyCapturedOutputCannotOpenAViewer() {
        var state = MonitorState()
        var job = Tuna_Job()
        job.jobID = "empty"
        job.state = .finished
        state.outputJobID = job.jobID
        state.outputLoad = .available
        var response = Tuna_GetJobOutputResponse()
        response.summary.capture.stdout = .captured
        response.summary.complete = true
        state.output = response
        #expect(JobOutput.panel(state, job: job)?.enabled == false)
        response.lines = [Self.line(0, .stdout, "recorded")]
        state.output = response
        #expect(JobOutput.panel(state, job: job)?.enabled == true)
        response.summary.expiredAt = Google_Protobuf_Timestamp(seconds: 1, nanos: 0)
        state.output = response
        #expect(JobOutput.panel(state, job: job)?.enabled == false)
    }

    @Test func rowsJoinPartialRecordsAndKeepTheMarkerWhenFiltering() {
        var summary = Tuna_OutputSummary()
        summary.capture.stdout = .captured
        summary.capture.stderr = .captured
        summary.skippedFromIndex = 3
        summary.skippedRecords = 5
        summary.skippedBytes = 2048
        summary.skippedLines = 1234
        let full = JobOutput.Full(
            summary: summary,
            lines: [
                Self.line(0, .stdout, "a", newline: false), Self.line(1, .stdout, "b"), Self.line(2, .stderr, "e"),
                Self.line(8, .stdout, "c"), Self.line(9, .stderr, "f"),
            ])
        let all = JobOutput.rows(full, filter: .all).map(Self.describe)
        #expect(
            all == ["0 out ab", "2 err e", "··· 2 KiB, 1,234 lines skipped ···", "8 out c", "9 err f"])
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
        #expect(
            JobOutput.panel(session.state, job: job)?.status == [
                "Output not available", "This broker does not record job output",
            ])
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
        #expect(
            broker.snapshot.outputRequests.allSatisfy { $0.limit == JobOutput.pageLimit && $0.tail == 0 })
    }
}
