import AppKit
import SwiftUI
import Testing
import TunaMonitorCore

@testable import TunaMonitor

@MainActor
struct MonitorNavigationTests {
    @Test func workloadWindowSurvivesLeavingThePage() throws {
        _ = NSApplication.shared
        let fixture = try MonitorFixture(
            data: Data(#"{"now":"2026-01-01T00:00:00Z","view":{"page":"workload","workloadWindow":"7d"}}"#.utf8),
            name: "workload-week-navigation")
        let host = NSHostingView(
            rootView: MonitorView(
                session: MonitorSession(showing: fixture.state), port: fixture.port, diagnostics: .off,
                metadata: .offline(), fixture: fixture
            )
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

        let picker = try #require(Self.control(NSPopUpButton.self, in: host))
        #expect(picker.titleOfSelectedItem == "7 days")
        let menu = try #require(picker.menu)
        let month = menu.indexOfItem(withTitle: "30 days")
        try #require(month >= 0)
        menu.performActionForItem(at: month)
        host.layoutSubtreeIfNeeded()
        try #require(picker.titleOfSelectedItem == "30 days")

        try show("Running & queued")
        try #require(Self.control(NSPopUpButton.self, in: host) == nil)

        try show("Workload")
        let restored = try #require(Self.control(NSPopUpButton.self, in: host))
        #expect(restored.titleOfSelectedItem == "30 days")
    }

    private static func control<T: NSControl>(_ type: T.Type, in root: NSView) -> T? {
        (root as? T) ?? root.subviews.lazy.compactMap { Self.control(type, in: $0) }.first
    }
}
