import AppKit
import SwiftUI
import Testing
import TunaMonitorCore

@testable import TunaMonitor

#if DEBUG
    @MainActor
    struct MonitorNavigationTests {
        @Test func workloadWindowSurvivesLeavingThePage() throws {
            _ = NSApplication.shared
            let fixture = try MonitorFixture(
                data: Data(#"{"now":"2026-01-01T00:00:00Z","view":{"page":"workload","workloadWindow":"7d"}}"#.utf8),
                name: "workload-week-navigation")
            let probe = WorkloadWindowProbe()
            let host = NSHostingView(
                rootView: MonitorView(
                    session: MonitorSession(showing: fixture.state), port: fixture.port, diagnostics: .off,
                    metadata: .offline(), fixture: fixture
                )
                .environment(\.workloadWindowProbe, probe)
                .frame(width: CGFloat(fixture.width), height: CGFloat(fixture.height))
            )
            host.frame = NSRect(x: 0, y: 0, width: fixture.width, height: fixture.height)
            let window = NSWindow(contentRect: host.frame, styleMask: [.titled], backing: .buffered, defer: false)
            window.contentView = host
            defer { window.contentView = nil }
            host.layoutSubtreeIfNeeded()

            let pages = try #require(Self.control(NSSegmentedControl.self, in: host))
            func show(_ label: String) throws {
                let segment = (0..<pages.segmentCount).first { pages.label(forSegment: $0) == label }
                pages.selectedSegment = try #require(segment)
                try #require(pages.sendAction(pages.action, to: pages.target))
                host.layoutSubtreeIfNeeded()
            }
            let selection = try #require(probe.selection)
            #expect(selection.wrappedValue == .week)
            selection.wrappedValue = .month
            host.layoutSubtreeIfNeeded()
            try #require(selection.wrappedValue == .month)

            try show("Running & queued")
            try #require(probe.selection == nil)

            try show("Workload")
            let restored = try #require(probe.selection)
            #expect(restored.wrappedValue == .month)
        }

        private static func control<T: NSControl>(_ type: T.Type, in root: NSView) -> T? {
            (root as? T) ?? root.subviews.lazy.compactMap { Self.control(type, in: $0) }.first
        }
    }
#endif
