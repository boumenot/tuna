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
        Self.verifyOutput(host, fixture)
        if fixture.view.outputFocused { Self.focusTail(host, window, fixture) }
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
        content.draw(
            in: NSRect(origin: .zero, size: size), from: .zero, operation: .sourceOver, fraction: 1,
            respectFlipped: false, hints: nil)
        Self.drawScrollers(host, in: host, height: size.height)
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
        if fixture.name.hasPrefix("output-ansi"), fixture.view.outputViewer {
            // Selecting text can scroll and relayout it; probe copy only after capturing the viewport.
            Self.verifyCopy(host, fixture)
        }
        exit(0)
    }

    private static func verifyOutput(_ root: NSView, _ fixture: MonitorFixture) {
        if let scroll = root as? OutputScrollView {
            if fixture.name.hasPrefix("output-ansi") { Self.verifyAnsi(scroll.text, fixture) }
            if fixture.view.outputScrollX > 0 {
                let maximum = max(0, scroll.text.frame.width - scroll.contentSize.width)
                var requested = scroll.contentView.bounds
                requested.origin.x = fixture.view.outputScrollX
                // AppKit constrains and pixel-aligns the legal origin for fractional text widths.
                let expected = scroll.contentView.constrainBoundsRect(requested).minX
                guard maximum > 0,
                    expected > 0, abs(scroll.contentView.bounds.minX - expected) < 1,
                    scroll.horizontalScroller?.isHidden == false,
                    scroll.horizontalScroller?.isEnabled == true,
                    (scroll.horizontalScroller?.knobProportion ?? 1) < 1,
                    (scroll.horizontalScroller?.frame.height ?? 0) >= 10
                else {
                    fail(
                        "fixture \(fixture.name): long output did not scroll to the requested position "
                            + "(maximum: \(maximum), expected: \(expected), "
                            + "actual: \(scroll.contentView.bounds.minX), "
                            + "hidden: \(String(describing: scroll.horizontalScroller?.isHidden)), "
                            + "enabled: \(String(describing: scroll.horizontalScroller?.isEnabled)), "
                            + "knob: \(String(describing: scroll.horizontalScroller?.knobProportion)), "
                            + "height: \(String(describing: scroll.horizontalScroller?.frame.height)))")
                }
            }
            if fixture.view.wrapLines,
                fixture.name == "output-wrapped" || fixture.name == "output-ansi-wrapped",
                let manager = scroll.text.layoutManager,
                let container = scroll.text.textContainer
            {
                var continuations = 0
                manager.enumerateLineFragments(forGlyphRange: manager.glyphRange(for: container)) {
                    _, _, _, glyphs, _ in
                    let index = manager.characterIndexForGlyph(at: glyphs.location)
                    let paragraph = (scroll.text.string as NSString).paragraphRange(
                        for: NSRange(location: index, length: 0))
                    if index > paragraph.location { continuations += 1 }
                }
                guard continuations > 0, scroll.text.frame.width <= scroll.contentSize.width + 1
                else { fail("fixture \(fixture.name): output did not wrap to the viewport") }
            }
        }
        for child in root.subviews { Self.verifyOutput(child, fixture) }
    }

    private static func verifyAnsi(_ text: OutputNativeTextView, _ fixture: MonitorFixture) {
        guard !text.string.contains("\u{1b}"), !text.string.contains("https://example.invalid"),
            !text.string.contains("↪")
        else {
            fail(
                "fixture \(fixture.name): output contains controls, a hidden URL or a copied wrap marker")
        }
        let records =
            fixture.view.outputViewer
            ? fixture.fullOutput?.lines ?? [] : fixture.state.output?.lines ?? []
        let native = text.attributedString()
        let string = native.string as NSString
        var cursor = 0
        var foregrounds: Set<NSColor> = []
        func check(_ offset: Int, _ style: AnsiOutput.Style) {
            let attributes = native.attributes(at: offset, effectiveRange: nil)
            guard let font = attributes[.font] as? NSFont else {
                fail("fixture \(fixture.name): output has no font")
            }
            let traits = NSFontManager.shared.traits(of: font)
            let colors = fixture.view.colors
            guard traits.contains(.boldFontMask) == (colors && style.bold),
                traits.contains(.italicFontMask) == (colors && style.italic),
                ((attributes[.underlineStyle] as? Int ?? 0) != 0) == (colors && style.underline),
                (attributes[.backgroundColor] != nil)
                    == (colors && (style.background != nil || style.inverse))
            else {
                fail("fixture \(fixture.name): native SGR attributes or unstyled prefixes are incorrect")
            }
        }
        for line in JobOutput.lines(records) where !line.text.isEmpty {
            let range = string.range(
                of: line.text, range: NSRange(location: cursor, length: string.length - cursor))
            guard range.location != NSNotFound else {
                fail("fixture \(fixture.name): native output text differs")
            }
            check(string.paragraphRange(for: range).location, AnsiOutput.Style())
            var offset = range.location
            for span in line.spans {
                check(offset, span.style)
                if let color = native.attribute(.foregroundColor, at: offset, effectiveRange: nil) as? NSColor {
                    foregrounds.insert(color)
                }
                offset += (span.text as NSString).length
            }
            cursor = range.location + range.length
        }
        guard fixture.view.colors ? foregrounds.count >= 3 : foregrounds.count == 1
        else { fail("fixture \(fixture.name): native foreground colors do not match the Colors option") }
    }

    private static func tails(_ root: NSView) -> [OutputNativeTextView] {
        if let text = root as? OutputNativeTextView, text.activate != nil { return [text] }
        return root.subviews.flatMap { Self.tails($0) }
    }

    /// Focuses the inspector's tail and requires focus to leave its text
    /// pixels unchanged; a leaked focus-ring style smears every glyph.
    private static func focusTail(_ host: NSView, _ window: NSWindow, _ fixture: MonitorFixture) {
        guard let tail = Self.tails(host).first else { fail("fixture \(fixture.name): no output tail to focus") }
        func pixels() -> Data {
            let bitmap = tail.bitmapImageRepForCachingDisplay(in: tail.visibleRect)!
            tail.cacheDisplay(in: tail.visibleRect, to: bitmap)
            return Data(bytes: bitmap.bitmapData!, count: bitmap.bytesPerPlane)
        }
        let unfocused = pixels()
        guard window.makeFirstResponder(tail), window.firstResponder === tail
        else { fail("fixture \(fixture.name): output tail did not accept keyboard focus") }
        tail.needsDisplay = true
        guard pixels() == unfocused
        else { fail("fixture \(fixture.name): keyboard focus changed the output tail's text pixels") }
    }

    private static func verifyCopy(_ root: NSView, _ fixture: MonitorFixture) {
        if let scroll = root as? OutputScrollView {
            let text = scroll.text
            // A private pasteboard exercises native copy without changing the user's clipboard.
            let pasteboard = NSPasteboard.withUniqueName()
            defer { pasteboard.releaseGlobally() }
            // Stale rich data must be replaced, as on a clipboard that already holds another copy.
            pasteboard.clearContents()
            pasteboard.setData(Data(#"{\rtf1 stale}"#.utf8), forType: .rtf)
            text.setSelectedRange(NSRange(location: 0, length: (text.string as NSString).length))
            let copied = text.writeSelection(to: pasteboard, types: text.writablePasteboardTypes)
            guard copied, pasteboard.string(forType: .string) == text.string,
                pasteboard.types?.allSatisfy({ $0 == .string || $0.rawValue == "NSStringPboardType" }) == true
            else {
                fail(
                    "fixture \(fixture.name): native copy did not produce only plain text "
                        + "(written: \(copied), types: \(String(describing: pasteboard.types)))")
            }
        }
        for child in root.subviews { Self.verifyCopy(child, fixture) }
    }

    private static func drawScrollers(_ view: NSView, in host: NSView, height: CGFloat) {
        if let scroll = view as? OutputScrollView {
            for bar in [scroll.horizontalScroller, scroll.verticalScroller].compactMap({ $0 })
            where !bar.isHiddenOrHasHiddenAncestor {
                // NSScrollView's bitmap/printing path omits its chrome. Draw the
                // actual control's native slot and knob, with its live geometry.
                let rect = bar.convert(bar.bounds, to: host)
                NSGraphicsContext.saveGraphicsState()
                let transform = NSAffineTransform()
                transform.translateX(by: rect.minX, yBy: host.isFlipped ? height - rect.maxY : rect.minY)
                transform.concat()
                bar.drawKnobSlot(in: bar.bounds, highlight: false)
                if bar.isEnabled, bar.knobProportion > 0, bar.knobProportion < 1 { bar.drawKnob() }
                NSGraphicsContext.restoreGraphicsState()
            }
        }
        for child in view.subviews { Self.drawScrollers(child, in: host, height: height) }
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
