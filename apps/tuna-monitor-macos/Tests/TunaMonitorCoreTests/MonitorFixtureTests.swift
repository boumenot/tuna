import Foundation
import Testing
import TunaContract

@testable import TunaMonitorCore

/// Loads every shared fixture in `docs/design/monitor/fixtures` and checks
/// its `expect` block against what this Core presents. The Windows Core
/// checks the same blocks, so a difference between the monitors fails one
/// of them.
@Suite struct MonitorFixtureTests {
    static let directory = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        .deletingLastPathComponent().deletingLastPathComponent()
        .appendingPathComponent("docs/design/monitor/fixtures")

    static var names: [String] {
        ((try? FileManager.default.contentsOfDirectory(atPath: Self.directory.path)) ?? [])
            .filter { $0.hasSuffix(".json") }
            .map { String($0.dropLast(5)) }
            .sorted()
    }

    @Test func fixturesExist() {
        #expect(Self.names.count >= 8)
    }

    @Test(arguments: Self.names) func fixtureMatchesItsExpectations(_ name: String) throws {
        let fixture = try MonitorFixture(contentsOf: Self.directory.appendingPathComponent("\(name).json"))
        #expect(fixture.width == MonitorFixture.fixedWidth)
        #expect(fixture.height == MonitorFixture.fixedHeight)
        let observed = Self.observed(fixture)
        if let output = ProcessInfo.processInfo.environment["TUNA_FIXTURE_OBSERVED_DIR"] {
            let data = try JSONSerialization.data(
                withJSONObject: observed, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes])
            try data.write(to: URL(fileURLWithPath: output).appendingPathComponent("\(name).json"))
        }
        #expect(!fixture.expect.isEmpty, "\(name) has no expect block")
        var mismatches: [String] = []
        Self.match(fixture.expect, observed, path: "expect", into: &mismatches)
        #expect(mismatches.isEmpty, Comment(rawValue: "\(name):\n" + mismatches.joined(separator: "\n")))
    }

    @Test func rejectsEventsThatDoNotApply() {
        let json = """
            {"now": "2026-12-04T14:30:00Z", "events": [{"eventSeq": "3", "jobChanged": {"jobId": "a"}}]}
            """
        #expect(throws: MonitorFixture.LoadError.self) {
            try MonitorFixture(data: Data(json.utf8), name: "gap")
        }
    }

    @Test func withdrawnWindowFallsBackToTheDefault() throws {
        let json = """
            {"now": "2026-12-04T14:30:00Z", "view": {"finishedLimit": 20}}
            """
        let fixture = try MonitorFixture(data: Data(json.utf8), name: "window")
        #expect(fixture.view.finishedLimit == 50)
    }

    /// What the Core presents for a fixture, in the shape of its `expect` block.
    static func observed(_ fixture: MonitorFixture) -> [String: Any] {
        let state = fixture.state
        let now = fixture.observedAt
        let banner = Presentation.banner(state, port: fixture.port, now: fixture.now)
        let tile = Presentation.dockTile(state)
        let counts = ActiveWork.counts(state, now: now)
        var result: [String: Any] = [
            "banner": ["title": banner.title, "detail": banner.detail as Any? ?? NSNull(), "tone": "\(banner.tone)"],
            "statusLine": Presentation.statusLine(state, now: fixture.now, timeZone: TimeZone(identifier: "UTC")!)
                as Any? ?? NSNull(),
            "indicator": [
                "style": "\(tile.style)", "label": tile.label, "otherRunning": tile.otherRunning,
                "badge": tile.badge as Any? ?? NSNull(), "light": "\(tile.light)",
            ],
            "tabs": Dictionary(uniqueKeysWithValues: ActiveTab.allCases.map { ($0.rawValue, counts[$0] ?? 0) }),
            "rows": ActiveWork.jobs(state, tab: fixture.view.tab, now: now).map {
                let row = ActiveWork.compactRow($0, state: state, now: now)
                return [
                    "id": row.id, "command": row.command, "position": row.position as Any? ?? NSNull(),
                    "priority": row.priority.map { Int($0) } as Any? ?? NSNull(), "forced": row.forced,
                    "weight": Int(row.weight), "status": row.status, "attention": row.attention,
                    "seconds": row.secondsText as Any? ?? NSNull(),
                ] as [String: Any]
            },
            "queueChips": ActiveWork.queueChips(state, now: now).map(\.text),
            "slots": ActiveWork.slots(state, now: now).map { "\($0.text) \($0.kind.rawValue)" },
            "slotSummary": ActiveWork.slotSummary(state) as Any? ?? NSNull(),
            "overview": {
                let overview = ActiveWork.overview(state, now: now)
                return [overview.title] + overview.items.map { "\($0.label): \($0.value)\($0.attention ? " ⚠" : "")" }
            }(),
            "activity": ActiveWork.activity(state, finishedLimit: fixture.view.finishedLimit).map {
                [
                    "label": $0.worklog.displayLabel(home: fixture.home), "running": $0.running,
                    "queued": $0.queued, "finished": $0.finished,
                ] as [String: Any]
            },
        ]
        let history = FinishedHistory(jobs: state.recent, limit: fixture.view.finishedLimit)
        result["finished"] = [
            "total": history.summary.total,
            "counts": Dictionary(
                uniqueKeysWithValues: FinishedHistory.Outcome.allCases.map {
                    ($0.rawValue, history.summary.counts[$0] ?? 0)
                }),
            "measured": history.summary.measured,
            "mean": FinishedHistory.formatElapsed(history.summary.mean),
            "median": FinishedHistory.formatElapsed(history.summary.median),
            "longest": FinishedHistory.formatElapsed(history.summary.longest),
            "groups": history.groups.map { ["label": $0.displayLabel(home: fixture.home), "total": $0.total] },
            "visible": history.visible(outcome: fixture.view.outcome, worklog: nil).map {
                [
                    "id": $0.id, "outcome": $0.outcome.rawValue,
                    "elapsed": FinishedHistory.formatElapsed($0.elapsed),
                    "reason": $0.reason?.reason as Any? ?? NSNull(),
                    "detail": $0.reason?.detail as Any? ?? NSNull(),
                ]
            },
        ]
        let workload = Workload.page(
            state, window: fixture.view.workloadWindow,
            clock: Workload.Clock(timeZone: TimeZone(identifier: "UTC")!, locale: Locale(identifier: "en_US_POSIX")))
        result["workload"] = [
            "title": workload.title,
            "range": workload.range as Any? ?? NSNull(),
            "message": workload.message as Any? ?? NSNull(),
            "buckets": workload.buckets.map {
                [
                    "label": $0.label, "started": $0.started, "finished": $0.finished, "activePeak": $0.activePeak,
                    "occupied": $0.occupiedText, "cpu": $0.cpuText, "memory": $0.memoryText,
                ] as [String: Any]
            },
            "notes": workload.notes,
            "highlights": workload.highlights,
            "summary": workload.summary.map { "\($0.label): \($0.value)" + ($0.coverage.map { " (\($0))" } ?? "") },
            "outcomes": workload.outcomes.map { "\($0.title): \($0.count) · \($0.elapsed) · \($0.cpu)" },
        ]
        let jobs = state.active + state.queue + state.recent
        if let id = fixture.view.selectedJobID, let job = jobs.first(where: { $0.jobID == id }) {
            let row = Presentation.row(job, capacity: state.status?.capacity, now: now, home: fixture.home)
            let reason = job.state == .finished ? FailureReason.of(job) : nil
            let command = JobSidebar.Command(job.command, home: fixture.home)
            result["selected"] = [
                "id": row.id, "command": row.command, "summary": row.summary, "warnings": row.warnings,
                "weight": Presentation.weightDetails(job),
                "cwd": row.cwdDisplay as Any? ?? NSNull(),
                "actions": ControlAction.jobActions(for: job, in: state.queue).map(\.title),
                "headline": job.state == .finished
                    ? NSNull() : ActiveWork.headline(job, state: state, now: now) as Any,
                "reason": reason?.reason as Any? ?? NSNull(), "detail": reason?.detail as Any? ?? NSNull(),
                "sidebar": [
                    "worklog": row.worklog.map(JobSidebar.worklogLabel) as Any? ?? NSNull(),
                    "title": JobSidebar.issueTitle(fixture.sidebarIssueTitle) as Any? ?? NSNull(),
                    "branch": JobSidebar.branch(job) as Any? ?? NSNull(),
                    "directory": row.cwd as Any? ?? NSNull(),
                    "platform": JobSidebar.platform(
                        job, brokerVersion: state.health?.serviceVersion, os: .macos,
                        architecture: .arm64, osVersion: "26.1") as Any? ?? NSNull(),
                    "lines": command.lines.map { [$0.flag, $0.value] },
                    "initialLineCount": command.initialLineCount,
                    "copy": command.original,
                    "details": JobSidebar.extraDetails(job, worklog: row.worklog),
                    "context": JobSidebar.context(job).map {
                        "\($0.label): \($0.value)" + ($0.url.map { " · link \($0.absoluteString)" } ?? "")
                            + ($0.help.map { " · hover \($0)" } ?? "")
                    },
                ] as [String: Any],
                "context": JobOutput.context(job).map { "\($0.label): \($0.value)" },
                "output": (job.state == .finished ? JobOutput.panel(state, job: job) : nil).map { panel in
                    [
                        "subtitle": panel.subtitle as Any? ?? NSNull(),
                        "lines": panel.lines.map { ($0.stderr ? "err " : "") + $0.text },
                        "status": panel.status, "button": panel.button as Any? ?? NSNull(),
                        "enabled": panel.enabled, "note": panel.note as Any? ?? NSNull(),
                        "colors": fixture.view.colors,
                    ] as [String: Any]
                } as Any? ?? NSNull(),
            ]
        } else {
            result["selected"] = NSNull()
        }
        if let full = fixture.fullOutput {
            let view = fixture.view
            let filter = JobOutput.availableFilter(full.summary, view.outputFilter)
            var previous: JobOutput.Line?
            result["viewer"] =
                [
                    "filter": filter.rawValue,
                    "filterTitles": JobOutput.Filter.allCases.map(\.title),
                    "timestampMode": view.timestampMode.rawValue,
                    "wrapLines": view.wrapLines,
                    "colors": view.colors,
                    "streams": Dictionary(
                        uniqueKeysWithValues: JobOutput.Filter.allCases.map {
                            ($0.rawValue, JobOutput.streamAvailable(full.summary, $0))
                        }),
                    "rows": JobOutput.rows(full, filter: filter).map { row -> String in
                        switch row {
                        case .line(let line):
                            let label = JobOutput.timestamp(
                                line, mode: view.timestampMode, previous: previous, timeZone: view.outputTimeZone)
                            previous = line
                            return (label.text.map { $0 + " " } ?? "") + (line.stderr ? "err " : "") + line.text
                        case .skipped(let text): return text
                        }
                    },
                ] as [String: Any]
        } else {
            result["viewer"] = NSNull()
        }
        return result
    }

    static func match(_ expected: Any, _ observed: Any, path: String, into mismatches: inout [String]) {
        switch (expected, observed) {
        case (let expected as [String: Any], let observed as [String: Any]):
            for (key, value) in expected {
                guard let actual = observed[key] else {
                    mismatches.append("\(path).\(key): not observed")
                    continue
                }
                Self.match(value, actual, path: "\(path).\(key)", into: &mismatches)
            }
        case (let expected as [Any], let observed as [Any]):
            guard expected.count == observed.count else {
                mismatches.append(
                    "\(path): expected \(expected.count) items, observed \(observed.count): \(observed)")
                return
            }
            for (index, pair) in zip(expected, observed).enumerated() {
                Self.match(pair.0, pair.1, path: "\(path)[\(index)]", into: &mismatches)
            }
        case (is NSNull, is NSNull):
            break
        case (let expected as NSNumber, let observed as NSNumber)
        where CFGetTypeID(expected) == CFBooleanGetTypeID() || CFGetTypeID(observed) == CFBooleanGetTypeID():
            if CFGetTypeID(expected) != CFGetTypeID(observed) || expected != observed {
                mismatches.append("\(path): expected \(expected), observed \(observed)")
            }
        case (let expected as NSNumber, let observed as NSNumber):
            if expected.doubleValue != observed.doubleValue {
                mismatches.append("\(path): expected \(expected), observed \(observed)")
            }
        case (let expected as String, let observed as String):
            if expected != observed {
                mismatches.append(
                    "\(path): expected \(expected.debugDescription), observed \(observed.debugDescription)")
            }
        default:
            mismatches.append("\(path): expected \(expected), observed \(observed)")
        }
    }
}
