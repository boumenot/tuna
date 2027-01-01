import AppKit
import ObjectiveC
import SwiftUI
import Testing
import TunaMonitorCore

@testable import TunaMonitor

@MainActor
@Suite(.serialized)
struct OutputTextViewTests {
    @Test func viewerPassesMouseEventsToOutput() throws {
        _ = NSApplication.shared
        let fixture = try MonitorFixture(
            data: Data(
                #"""
                {
                  "now":"2026-01-01T00:00:00Z",
                  "recent":{"jobs":[{"jobId":"copy","state":"JOB_STATE_FINISHED","command":"copy probe"}]},
                  "fullOutput":{"lines":[{"index":"0","text":"copy this output","newline":true}]}
                }
                """#.utf8), name: "copy")
        let preferences = OutputPreferences(fixture: fixture.view)
        let viewer = OutputViewer(
            job: try #require(fixture.state.recent.first), reason: nil, initial: fixture.fullOutput,
            preferences: preferences, load: { throw CancellationError() }, close: {})
        let host = NSHostingView(rootView: viewer.frame(width: 900, height: 640))
        host.frame = NSRect(x: 0, y: 0, width: 900, height: 640)
        let window = NSWindow(contentRect: host.frame, styleMask: [.titled], backing: .buffered, defer: false)
        window.contentView = host
        defer { window.contentView = nil }
        host.layoutSubtreeIfNeeded()
        let text = try #require(Self.findText(host))
        let point = text.convert(NSPoint(x: 80, y: 10), to: host.superview)
        let hit = host.hitTest(point)
        #expect(hit === text, "Output click hit \(String(describing: hit)) instead of the native text view")
    }

    @Test func nativeCopyWritesSelectedPlainText() throws {
        _ = NSApplication.shared
        let pasteboard = NSPasteboard.withUniqueName()
        defer { pasteboard.releaseGlobally() }
        let method = try #require(class_getClassMethod(NSPasteboard.self, #selector(getter: NSPasteboard.general)))
        let replacement = imp_implementationWithBlock(
            { (_: AnyObject) -> NSPasteboard in pasteboard }
                as @convention(block) (AnyObject) -> NSPasteboard)
        let original = method_setImplementation(method, replacement)
        defer {
            method_setImplementation(method, original)
            imp_removeBlock(replacement)
        }
        let control = NSTextView(frame: .zero)
        control.string = "control"
        control.selectAll(nil)
        control.copy(nil)
        #expect(pasteboard.string(forType: .string) == "control")
        let text = OutputNativeTextView(frame: .zero)
        text.isEditable = false
        text.isSelectable = true
        text.string = "copy this output"
        text.selectAll(nil)
        let item = NSMenuItem(title: "Copy", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        #expect(text.validateUserInterfaceItem(item))
        text.copy(nil)
        #expect(pasteboard.string(forType: .string) == text.string)
        #expect(pasteboard.types?.allSatisfy { $0 == .string || $0.rawValue == "NSStringPboardType" } == true)
        #expect(text.selectedRange().length == text.string.utf16.count)
    }

    @Test(arguments: [false, true])
    func selectionSurvivesIdenticalRefresh(wrapped: Bool) throws {
        _ = NSApplication.shared
        let fixture = try MonitorFixture(
            data: Data(
                #"""
                {
                  "now":"2026-01-01T00:00:00Z",
                  "fullOutput":{"lines":[
                    {"index":"0","stream":"OUTPUT_STREAM_STDOUT","text":"\u001b[31mcopy this output\u001b[0m","newline":true},
                    {"index":"1","stream":"OUTPUT_STREAM_STDERR","text":"error output","newline":true}
                  ]}
                }
                """#.utf8), name: "copy")
        let preferences = OutputPreferences(fixture: fixture.view)
        preferences.wrapLines = wrapped
        let rows = JobOutput.rows(try #require(fixture.fullOutput), filter: .all)
        let output = OutputTextView(rows: rows, preferences: preferences)
        let host = NSHostingView(rootView: output)
        host.frame = NSRect(x: 0, y: 0, width: 600, height: 300)
        let window = NSWindow(contentRect: host.frame, styleMask: [.titled], backing: .buffered, defer: false)
        window.contentView = host
        defer { window.contentView = nil }
        host.layoutSubtreeIfNeeded()
        let text = try #require(Self.findText(host))
        #expect(window.makeFirstResponder(text))
        let range = (text.string as NSString).range(of: "copy")
        text.setSelectedRange(range)
        var edits = 0
        let observer = NotificationCenter.default.addObserver(
            forName: NSTextStorage.didProcessEditingNotification, object: text.textStorage, queue: nil
        ) { _ in edits += 1 }
        host.rootView = OutputTextView(
            rows: rows, preferences: preferences, actionTitle: "Refreshed")
        host.layoutSubtreeIfNeeded()
        NotificationCenter.default.removeObserver(observer)
        #expect(edits == 0, "Identical refresh replaced the text storage \(edits) times")
        #expect(text.selectedRange() == range)
        #expect(window.firstResponder === text)
        let pasteboard = NSPasteboard.withUniqueName()
        defer { pasteboard.releaseGlobally() }
        pasteboard.declareTypes([.string], owner: nil)
        #expect(text.writeSelection(to: pasteboard, types: [.string]))
        #expect(pasteboard.string(forType: .string) == "copy")
    }

    @Test func sheetRoutesCopyToOutput() throws {
        let app = NSApplication.shared
        let fixture = try MonitorFixture(
            data: Data(
                #"""
                {
                  "now":"2026-01-01T00:00:00Z",
                  "recent":{"jobs":[{"jobId":"copy","state":"JOB_STATE_FINISHED","command":"copy probe"}]},
                  "fullOutput":{"lines":[{"index":"0","text":"copy this output","newline":true}]}
                }
                """#.utf8), name: "copy")
        let viewer = OutputViewer(
            job: try #require(fixture.state.recent.first), reason: nil, initial: fixture.fullOutput,
            preferences: OutputPreferences(fixture: fixture.view), load: { throw CancellationError() },
            close: {})
        let parent = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 1000, height: 700), styleMask: [.titled],
            backing: .buffered, defer: false)
        let host = NSHostingView(rootView: viewer.frame(width: 900, height: 640))
        let sheet = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 900, height: 640), styleMask: [.titled],
            backing: .buffered, defer: false)
        sheet.contentView = host
        parent.beginSheet(sheet)
        defer {
            parent.endSheet(sheet)
            sheet.contentView = nil
        }
        host.layoutSubtreeIfNeeded()
        let text = try #require(Self.findText(host))
        #expect(sheet.makeFirstResponder(text))
        text.selectAll(nil)
        #expect(sheet.firstResponder === text)
        let copy = #selector(NSText.copy(_:))
        #expect(sheet.firstResponder?.responds(to: copy) == true)
        if app.keyWindow === sheet {
            #expect(app.target(forAction: copy) as AnyObject? === text)
        }
    }

    @Test func copyDeclaresPlainTextOnFreshPasteboard() {
        _ = NSApplication.shared
        let text = OutputNativeTextView(frame: .zero)
        text.isEditable = false
        text.isSelectable = true
        text.string = "copy this output"
        text.selectAll(nil)
        let pasteboard = NSPasteboard.withUniqueName()
        defer { pasteboard.releaseGlobally() }
        #expect(text.writeSelection(to: pasteboard, types: text.writablePasteboardTypes))
        #expect(pasteboard.string(forType: .string) == text.string)
    }

    private static func findText(_ view: NSView) -> OutputNativeTextView? {
        if let text = view as? OutputNativeTextView { return text }
        return view.subviews.lazy.compactMap { Self.findText($0) }.first
    }
}
