import AppKit
import SwiftUI
import TunaMonitorCore

/// Native text layout keeps selection and accessibility on logical lines,
/// while the gutter and full-width backgrounds follow visual fragments.
struct OutputTextView: NSViewRepresentable {
    let rows: [JobOutput.Row]
    let timestampMode: JobOutput.TimestampMode
    let wrapLines: Bool
    let colors: Bool
    @Environment(\.colorScheme) private var colorScheme
    let timeZone: TimeZone
    let scrollX: Double
    var tail = false
    var actionTitle = "Show full output"
    var activate: (() -> Void)?

    init(rows: [JobOutput.Row], preferences: OutputPreferences, tail: Bool = false,
        actionTitle: String = "Show full output", activate: (() -> Void)? = nil)
    {
        self.rows = rows
        self.timestampMode = preferences.timestampMode
        self.wrapLines = preferences.wrapLines
        self.colors = preferences.colors
        self.timeZone = preferences.timeZone
        self.scrollX = preferences.scrollX
        self.tail = tail
        self.actionTitle = actionTitle
        self.activate = activate
    }

    func makeNSView(context: Context) -> OutputScrollView {
        let view = OutputScrollView()
        view.drawsBackground = false
        view.hasVerticalScroller = !self.tail
        view.autohidesScrollers = false
        view.scrollerStyle = .legacy
        view.text.drawsBackground = false
        view.text.isEditable = false
        view.text.isHorizontallyResizable = true
        view.text.isVerticallyResizable = true
        view.text.minSize = .zero
        view.text.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        view.text.textContainerInset = NSSize(width: 4, height: 4)
        view.text.textContainer?.lineFragmentPadding = 0
        view.documentView = view.text
        view.fixtureOffset = self.scrollX
        return view
    }

    func updateNSView(_ view: OutputScrollView, context: Context) {
        view.wrap = self.wrapLines
        view.hasVerticalScroller = !self.tail || view.wrap
        view.hasHorizontalScroller = !view.wrap
        view.horizontalScroller?.controlSize = .regular
        view.text.activate = self.activate
        view.text.isSelectable = !self.tail
        view.text.setAccessibilityRole(self.activate == nil ? .textArea : .button)
        view.text.setAccessibilityLabel(self.tail ? self.actionTitle : "Retained output")
        view.appearance = NSAppearance(named: self.colorScheme == .dark ? .darkAqua : .aqua)
        if self.tail, self.activate != nil {
            view.text.hoverChanged = { [weak view] in
                if let view { self.updateContent(view) }
            }
        } else {
            view.text.hoverChanged = nil
        }
        self.updateContent(view)
    }

    private func updateContent(_ view: OutputScrollView) {
        let font = NSFont.monospacedSystemFont(ofSize: 11, weight: .regular)
        let appearance = view.effectiveAppearance
        let window = Self.components(.windowBackgroundColor, appearance: appearance)
        let secondary = Self.components(.secondaryLabelColor, appearance: appearance)
        let label = Self.components(.labelColor, appearance: appearance)
        let red = Self.components(.systemRed, appearance: appearance)
        let accent = Self.components(.controlAccentColor, appearance: appearance)
        var background = AnsiOutput.blend(
            secondary.rgb, over: window.rgb, opacity: secondary.alpha * 0.06)
        if self.tail, self.activate != nil, view.text.hovered {
            background = AnsiOutput.blend(accent.rgb, over: background, opacity: 0.06)
        }
        let errorBackground = AnsiOutput.blend(red.rgb, over: background, opacity: 0.08)
        var styles: [Bool: [AnsiOutput.Style: [NSAttributedString.Key: Any]]] = [:]
        func styledAttributes(_ style: AnsiOutput.Style, stderr: Bool) -> [NSAttributedString.Key: Any] {
            if let cached = styles[stderr]?[style] { return cached }
            let rowBackground = stderr ? errorBackground : background
            let colors = AnsiOutput.colors(
                style, foreground: AnsiOutput.blend(label.rgb, over: rowBackground, opacity: label.alpha),
                background: rowBackground)
            var traits: NSFontTraitMask = []
            if style.bold { traits.insert(.boldFontMask) }
            if style.italic { traits.insert(.italicFontMask) }
            var result: [NSAttributedString.Key: Any] = [
                .font: traits.isEmpty ? font : NSFontManager.shared.convert(font, toHaveTrait: traits),
                .foregroundColor: Self.color(colors.foreground),
            ]
            if style.underline { result[.underlineStyle] = NSUnderlineStyle.single.rawValue }
            if style.background != nil || style.inverse {
                result[.backgroundColor] = Self.color(colors.background)
            }
            styles[stderr, default: [:]][style] = result
            return result
        }
        var previous: JobOutput.Line?
        let labels = self.rows.map { row -> JobOutput.TimestampLabel? in
            guard case .line(let line) = row else { return nil }
            defer { previous = line }
            return JobOutput.timestamp(
                line, mode: self.timestampMode, previous: previous,
                timeZone: self.timeZone)
        }
        let timeWidth =
            labels.compactMap { $0?.text }.map {
                ($0 as NSString).size(withAttributes: [.font: font]).width + 8
            }.max() ?? 0
        let gutter = timeWidth + 26
        view.text.gutter = gutter
        let content = NSMutableAttributedString()
        for (index, row) in self.rows.enumerated() {
            let paragraph = NSMutableParagraphStyle()
            paragraph.lineBreakMode = self.wrapLines ? .byCharWrapping : .byClipping
            paragraph.headIndent = gutter
            paragraph.tabStops =
                timeWidth > 0
                ? [
                    NSTextTab(textAlignment: .left, location: timeWidth),
                    NSTextTab(textAlignment: .left, location: gutter),
                ]
                : [NSTextTab(textAlignment: .left, location: gutter)]
            var attributes: [NSAttributedString.Key: Any] = [
                .font: font, .foregroundColor: NSColor.labelColor, .paragraphStyle: paragraph,
            ]
            let value: String
            switch row {
            case .line(let line):
                let label = labels[index]
                value =
                    (label?.text.map { $0 + "\t" } ?? "") + (line.stderr ? "err" : "") + "\t" + line.text
                attributes[.outputStderr] = line.stderr
                if let tooltip = label?.tooltip { attributes[.toolTip] = tooltip }
            case .skipped(let marker):
                value = marker
                paragraph.headIndent = 0
                attributes[.foregroundColor] = NSColor.secondaryLabelColor
                attributes[.outputMarker] = true
            }
            let part = NSMutableAttributedString(
                string: value + (index + 1 < self.rows.count ? "\n" : ""), attributes: attributes)
            if case .line(let line) = row {
                if self.colors {
                    var offset = (value as NSString).length - (line.text as NSString).length
                    for span in line.spans {
                        let length = (span.text as NSString).length
                        part.addAttributes(
                            styledAttributes(span.style, stderr: line.stderr),
                            range: NSRange(location: offset, length: length))
                        offset += length
                    }
                }
                if timeWidth > 0, let text = labels[index]?.text {
                    part.addAttribute(
                        .foregroundColor, value: NSColor.secondaryLabelColor,
                        range: NSRange(location: 0, length: (text as NSString).length))
                }
                if line.stderr {
                    part.addAttribute(
                        .foregroundColor, value: NSColor.systemRed,
                        range: NSRange(
                            location: (labels[index]?.text.map { ($0 as NSString).length + 1 } ?? 0), length: 3))
                }
            }
            content.append(part)
        }
        if view.text.attributedString() != content {
            view.text.textStorage?.setAttributedString(content)
        }
        view.needsLayout = true
    }

    private static func components(_ color: NSColor, appearance: NSAppearance) -> (
        rgb: UInt32, alpha: Double
    ) {
        var result: (UInt32, Double) = (0, 1)
        appearance.performAsCurrentDrawingAppearance {
            let value = color.usingColorSpace(.sRGB)!
            func channel(_ component: CGFloat) -> UInt32 {
                UInt32((max(0, min(1, component)) * 255).rounded())
            }
            result = (
                channel(value.redComponent) << 16 | channel(value.greenComponent) << 8
                    | channel(value.blueComponent),
                Double(value.alphaComponent)
            )
        }
        return result
    }

    private static func color(_ rgb: UInt32) -> NSColor {
        NSColor(
            srgbRed: CGFloat(rgb >> 16 & 255) / 255, green: CGFloat(rgb >> 8 & 255) / 255,
            blue: CGFloat(rgb & 255) / 255, alpha: 1)
    }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView: OutputScrollView, context: Context)
        -> CGSize?
    {
        guard self.tail else { return nil }
        let width = proposal.width.flatMap { $0.isFinite ? $0 : nil } ?? 280
        nsView.frame.size.width = width
        nsView.layout()
        return CGSize(
            width: width,
            height: min(
                340, nsView.text.layoutManager?.usedRect(for: nsView.text.textContainer!).height ?? 20)
                + (nsView.hasHorizontalScroller ? 24 : 8))
    }
}

extension NSAttributedString.Key {
    fileprivate static let outputStderr = NSAttributedString.Key("tuna.stderr")
    fileprivate static let outputMarker = NSAttributedString.Key("tuna.skipped")
}

final class OutputScrollView: NSScrollView {
    let text = OutputNativeTextView(frame: .zero)
    var wrap = false
    var fixtureOffset = 0.0
    private var appliedOffset = false

    override func layout() {
        super.layout()
        guard let container = self.text.textContainer, let manager = self.text.layoutManager else {
            return
        }
        let viewport = self.contentSize
        container.widthTracksTextView = false
        container.containerSize = NSSize(
            width: self.wrap ? max(1, viewport.width - 8) : 10_000_000, height: .greatestFiniteMagnitude)
        manager.ensureLayout(for: container)
        let used = manager.usedRect(for: container)
        self.text.setFrameSize(
            NSSize(
                width: max(viewport.width, self.wrap ? viewport.width : used.maxX + 8),
                height: max(viewport.height, used.maxY + 8)))
        if !self.appliedOffset, viewport.width > 0, used.width > 0 {
            self.appliedOffset = true
            self.contentView.scroll(
                to: NSPoint(
                    x: min(self.fixtureOffset, max(0, self.text.frame.width - viewport.width)), y: 0))
        }
        self.reflectScrolledClipView(self.contentView)
    }

    override func reflectScrolledClipView(_ clipView: NSClipView) {
        super.reflectScrolledClipView(clipView)
        // The tail's focus ring follows its visible rectangle.
        if self.text.activate != nil { self.text.noteFocusRingMaskChanged() }
    }
}

final class OutputNativeTextView: NSTextView {
    var activate: (() -> Void)?
    var gutter: CGFloat = 26
    private(set) var hovered = false
    var hoverChanged: (() -> Void)?

    override var writablePasteboardTypes: [NSPasteboard.PasteboardType] { [.string] }

    override func writeSelection(to pasteboard: NSPasteboard, types: [NSPasteboard.PasteboardType]) -> Bool {
        guard types.contains(.string) else { return false }
        let string = self.string as NSString
        let selections = self.selectedRanges.map(\.rangeValue).filter { $0.length > 0 }
        guard !selections.isEmpty else { return false }
        return pasteboard.setString(
            selections.map { string.substring(with: $0) }.joined(separator: "\n"), forType: .string)
    }

    override var acceptsFirstResponder: Bool { true }

    override func resetCursorRects() {
        if self.activate != nil {
            self.addCursorRect(self.bounds, cursor: .pointingHand)
        } else {
            super.resetCursorRects()
        }
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        for area in self.trackingAreas { self.removeTrackingArea(area) }
        self.addTrackingArea(
            NSTrackingArea(
                rect: .zero, options: [.mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect],
                owner: self))
    }

    override func mouseEntered(with event: NSEvent) {
        self.hovered = true
        self.hoverChanged?()
        self.needsDisplay = true
    }
    override func mouseExited(with event: NSEvent) {
        self.hovered = false
        self.hoverChanged?()
        self.needsDisplay = true
    }

    override func mouseDown(with event: NSEvent) {
        if let activate = self.activate {
            self.window?.makeFirstResponder(self)
            activate()
        } else {
            super.mouseDown(with: event)
        }
    }

    override func keyDown(with event: NSEvent) {
        if let activate = self.activate,
            [" ", "\r", "\u{3}"].contains(event.charactersIgnoringModifiers ?? "")
        {
            activate()
        } else {
            super.keyDown(with: event)
        }
    }

    override func accessibilityPerformPress() -> Bool {
        guard let activate = self.activate else { return false }
        activate()
        return true
    }

    override func drawBackground(in rect: NSRect) {
        super.drawBackground(in: rect)
        if self.activate != nil, self.hovered {
            NSColor.controlAccentColor.withAlphaComponent(0.06).setFill()
            rect.fill()
        }
        guard let manager = self.layoutManager, let storage = self.textStorage,
            let container = self.textContainer
        else { return }
        let visible = self.visibleRect.offsetBy(dx: -self.textContainerOrigin.x, dy: -self.textContainerOrigin.y)
        manager.enumerateLineFragments(forGlyphRange: manager.glyphRange(forBoundingRect: visible, in: container)) {
            fragment, _, _, glyphs, _ in
            let character = manager.characterIndexForGlyph(at: glyphs.location)
            guard character < storage.length else { return }
            let stderr =
                storage.attribute(.outputStderr, at: character, effectiveRange: nil) as? Bool ?? false
            let marker =
                storage.attribute(.outputMarker, at: character, effectiveRange: nil) as? Bool ?? false
            if stderr || marker {
                (stderr
                    ? NSColor.systemRed.withAlphaComponent(0.08)
                    : NSColor.secondaryLabelColor.withAlphaComponent(0.12)).setFill()
                NSRect(x: 0, y: fragment.minY + 4, width: self.bounds.width, height: fragment.height).fill()
            }
            let paragraph = (storage.string as NSString).paragraphRange(
                for: NSRange(location: character, length: 0))
            if character > paragraph.location {
                ("↪" as NSString).draw(
                    at: NSPoint(x: self.gutter - 18 + 4, y: fragment.minY + 4),
                    withAttributes: [
                        .font: NSFont.monospacedSystemFont(ofSize: 11, weight: .regular),
                        .foregroundColor: NSColor.secondaryLabelColor,
                    ])
            }
        }
    }

    // AppKit draws the ring from this mask in its own graphics state; setting a
    // focus-ring style while drawing the background would halo every glyph.
    override var focusRingMaskBounds: NSRect { self.activate != nil ? self.visibleRect : .zero }

    override func drawFocusRingMask() {
        if self.activate != nil { self.visibleRect.insetBy(dx: 2, dy: 2).fill() }
    }
}
