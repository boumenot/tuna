import AppKit
import SwiftUI
import Testing
import TunaMonitorCore

@testable import TunaMonitor

/// The monitor must do no periodic redraw when nothing on screen depends on
/// time, and clock ticks must redraw only time-dependent content
/// (docs/design/monitor/README.md, Clock). Counts are compared over several
/// seconds of real run-loop time; nothing is measured in CPU time.
@MainActor
@Suite(.serialized)
struct RedrawTests {
    static let fixtures = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        .deletingLastPathComponent().deletingLastPathComponent()
        .appendingPathComponent("docs/design/monitor/fixtures")

    @Test(arguments: ["recently-finished", "empty"])
    func idlePagesDoNotRedrawOnTicks(_ name: String) throws {
        let redraws = try Self.redraws(name)
        #expect(redraws[.header, default: 0] == 0)
        #expect(redraws[.page, default: 0] == 0)
        #expect(redraws[.activeWorkClock, default: 0] == 0)
    }

    @Test func runningWorkRedrawsOnlyItsTimes() throws {
        let redraws = try Self.redraws("running-queued")
        #expect(redraws[.activeWorkClock, default: 0] >= 4, "running times stopped updating: \(redraws)")
        #expect(redraws[.page, default: 0] == 0)
        #expect(redraws[.header, default: 0] == 0)
    }

    @Test func unavailableBrokerRedrawsOnlyTheHeaderAge() throws {
        let redraws = try Self.redraws("disconnected")
        #expect(redraws[.header, default: 0] >= 2, "the last-known age stopped updating: \(redraws)")
        #expect(redraws[.page, default: 0] == 0)
        #expect(redraws[.activeWorkClock, default: 0] == 0)
    }

    /// Redraws per area over 3.5 s after the first layout settles.
    private static func redraws(_ name: String) throws -> [RedrawProbe.Area: Int] {
        _ = NSApplication.shared
        let fixture = try MonitorFixture(contentsOf: Self.fixtures.appendingPathComponent("\(name).json"))
        let view = MonitorView(
            session: MonitorSession(showing: fixture.state), port: fixture.port, diagnostics: .off,
            metadata: .offline(), fixture: fixture
        )
        .frame(width: CGFloat(fixture.width), height: CGFloat(fixture.height))
        let host = NSHostingView(rootView: view)
        host.frame = NSRect(x: 0, y: 0, width: fixture.width, height: fixture.height)
        let window = NSWindow(contentRect: host.frame, styleMask: [.titled], backing: .buffered, defer: false)
        window.contentView = host
        defer { window.contentView = nil }
        Self.pump(seconds: 0.5)
        let before = RedrawProbe.counts
        Self.pump(seconds: 3.5)
        return RedrawProbe.counts.reduce(into: [:]) { result, entry in
            result[entry.key] = entry.value - before[entry.key, default: 0]
        }
    }

    private static func pump(seconds: TimeInterval) {
        let end = Date().addingTimeInterval(seconds)
        while Date() < end {
            RunLoop.main.run(until: min(end, Date().addingTimeInterval(0.05)))
        }
    }
}
