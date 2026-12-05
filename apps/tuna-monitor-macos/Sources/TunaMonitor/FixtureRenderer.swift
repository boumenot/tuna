import AppKit
import SwiftUI
import TunaMonitorCore

/// `--render-fixture <fixture.json> --output <image.png>` draws the monitor
/// window for a shared fixture into a PNG and exits, without contacting a
/// broker, starting diagnostics or running `gh`/`git`. The window size, clock,
/// time zone, locale, home directory and appearance are fixed, so renders of a
/// fixture are repeatable and pair with the Windows monitor's.
@MainActor
enum FixtureRenderer {
    static let scale = 2

    struct Request: Equatable {
        var fixture: String
        var output: String

        /// Nil unless `--render-fixture` is present; an incomplete request
        /// exits with usage.
        init?(arguments: [String]) {
            guard let index = arguments.firstIndex(of: "--render-fixture") else { return nil }
            guard index + 1 < arguments.count, let output = arguments.firstIndex(of: "--output"),
                output + 1 < arguments.count
            else {
                FixtureRenderer.fail("usage: TunaMonitor --render-fixture <fixture.json> --output <image.png>")
            }
            self.fixture = arguments[index + 1]
            self.output = arguments[output + 1]
        }
    }

    static func run(_ request: Request) -> Never {
        let fixture: MonitorFixture
        do {
            fixture = try MonitorFixture(contentsOf: URL(fileURLWithPath: request.fixture))
        } catch {
            fail("cannot load \(request.fixture): \(error)")
        }
        Presentation.displayTimeZone = TimeZone(identifier: "UTC")!
        Presentation.displayLocale = Locale(identifier: "en_US_POSIX")
        Presentation.displayHome = fixture.home

        let application = NSApplication.shared
        application.setActivationPolicy(.prohibited)
        application.appearance = NSAppearance(named: .aqua)

        let size = NSSize(width: fixture.width, height: fixture.height)
        let view = MonitorView(
            session: MonitorSession(showing: fixture.state), port: fixture.port, diagnostics: .off,
            metadata: .offline(), fixture: fixture
        )
        .environment(\.locale, Presentation.displayLocale)
        .environment(\.timeZone, Presentation.displayTimeZone)
        .frame(width: size.width, height: size.height)
        let host = NSHostingView(rootView: view)
        host.frame = NSRect(origin: .zero, size: size)
        let window = NSWindow(
            contentRect: host.frame, styleMask: [.titled, .closable, .miniaturizable, .resizable],
            backing: .buffered, defer: false)
        window.title = "Tuna Monitor"
        window.appearance = NSAppearance(named: .aqua)
        window.contentView = host

        // Lists lay out over several run-loop passes.
        for _ in 0..<10 {
            host.layoutSubtreeIfNeeded()
            RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        }
        let content = Self.bitmap(fixture, size, alpha: true)
        host.cacheDisplay(in: host.bounds, to: content)
        // The hosting view leaves the window background transparent; draw
        // over the opaque native background so the PNG reads on any viewer.
        let bitmap = Self.bitmap(fixture, size, alpha: false)
        guard let context = NSGraphicsContext(bitmapImageRep: bitmap) else {
            fail("cannot draw into a \(fixture.width)×\(fixture.height) bitmap")
        }
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = context
        NSAppearance(named: .aqua)!.performAsCurrentDrawingAppearance {
            NSColor.windowBackgroundColor.setFill()
            NSRect(origin: .zero, size: size).fill()
        }
        content.draw(in: NSRect(origin: .zero, size: size), from: .zero, operation: .sourceOver, fraction: 1,
            respectFlipped: false, hints: nil)
        context.flushGraphics()
        NSGraphicsContext.restoreGraphicsState()
        guard let png = bitmap.representation(using: .png, properties: [:]) else {
            fail("cannot encode \(request.output)")
        }
        do {
            try png.write(to: URL(fileURLWithPath: request.output))
        } catch {
            fail("cannot write \(request.output): \(error)")
        }
        exit(0)
    }

    /// A fixed 2× scale keeps the PNG size independent of the displays.
    private static func bitmap(_ fixture: MonitorFixture, _ size: NSSize, alpha: Bool) -> NSBitmapImageRep {
        guard
            let bitmap = NSBitmapImageRep(
                bitmapDataPlanes: nil, pixelsWide: fixture.width * Self.scale, pixelsHigh: fixture.height * Self.scale,
                bitsPerSample: 8, samplesPerPixel: alpha ? 4 : 3, hasAlpha: alpha, isPlanar: false,
                colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 32)
        else {
            fail("cannot allocate a \(fixture.width)×\(fixture.height) bitmap")
        }
        bitmap.size = size
        return bitmap
    }

    nonisolated static func fail(_ message: String) -> Never {
        FileHandle.standardError.write(Data(("TunaMonitor: " + message + "\n").utf8))
        exit(2)
    }
}
