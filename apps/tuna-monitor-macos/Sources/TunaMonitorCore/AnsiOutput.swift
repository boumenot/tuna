import Foundation

/// Bounded, presentation-only SGR parsing. Control strings never become text.
public enum AnsiOutput {
    public struct Style: Hashable, Sendable {
        public var bold = false
        public var dim = false
        public var italic = false
        public var underline = false
        public var inverse = false
        public var foreground: UInt32?
        public var background: UInt32?

        public init() {}
    }

    public struct Span: Equatable, Sendable {
        public var text: String
        public let style: Style

        public init(text: String, style: Style) {
            self.text = text
            self.style = style
        }
    }

    private static let basic: [UInt32] = [
        0x000000, 0xcd0000, 0x00cd00, 0xcdcd00, 0x0000ee, 0xcd00cd, 0x00cdcd, 0xe5e5e5,
        0x7f7f7f, 0xff0000, 0x00ff00, 0xffff00, 0x5c5cff, 0xff00ff, 0x00ffff, 0xffffff,
    ]

    public static func parse(_ text: String, style: inout Style) -> [Span] {
        let scalars = Array(text.unicodeScalars)
        var current = style
        defer { style = current }
        var spans: [Span] = []
        var cursor = 0
        var start = 0
        func emit(_ end: Int) {
            if start < end {
                spans.append(
                    Span(
                        text: String(String.UnicodeScalarView(scalars[start..<end])), style: current))
            }
        }
        func csi(sgr: Bool) {
            let begin = cursor
            while cursor < scalars.count, !(0x40...0x7e).contains(scalars[cursor].value),
                scalars[cursor].value != 0x1b
            {
                cursor += 1
            }
            if cursor < scalars.count, scalars[cursor].value != 0x1b {
                if sgr, scalars[cursor].value == 0x6d {
                    current = Self.apply(
                        String(String.UnicodeScalarView(scalars[begin..<cursor])), to: current)
                }
                cursor += 1
            }
        }
        func controlString(osc: Bool) {
            while cursor < scalars.count {
                let value = scalars[cursor].value
                if value == 0x9c || (osc && value == 7) {
                    cursor += 1
                    return
                }
                if value == 0x1b, cursor + 1 < scalars.count, scalars[cursor + 1].value == 0x5c {
                    cursor += 2
                    return
                }
                cursor += 1
            }
        }
        while cursor < scalars.count {
            let value = scalars[cursor].value
            if value == 0x1b {
                emit(cursor)
                cursor += 1
                if cursor < scalars.count {
                    switch scalars[cursor].value {
                    case 0x5b:
                        cursor += 1
                        csi(sgr: true)
                    case 0x5d:
                        cursor += 1
                        controlString(osc: true)
                    case 0x50, 0x58, 0x5e, 0x5f:
                        cursor += 1
                        controlString(osc: false)
                    default:
                        while cursor < scalars.count, (0x20...0x2f).contains(scalars[cursor].value) {
                            cursor += 1
                        }
                        if cursor < scalars.count, (0x30...0x7e).contains(scalars[cursor].value) {
                            cursor += 1
                        }
                    }
                }
                start = cursor
            } else if value == 0x9b || value == 0x9d || [0x90, 0x98, 0x9e, 0x9f].contains(value) {
                emit(cursor)
                cursor += 1
                if value == 0x9b { csi(sgr: false) } else { controlString(osc: value == 0x9d) }
                start = cursor
            } else if (value < 0x20 && value != 9) || (0x7f...0x9f).contains(value) {
                emit(cursor)
                cursor += 1
                start = cursor
            } else {
                cursor += 1
            }
        }
        emit(cursor)
        return Self.coalesced(spans)
    }

    static func coalesced(_ spans: [Span]) -> [Span] {
        guard let first = spans.first else { return [] }
        var result: [Span] = []
        var text = first.text
        var style = first.style
        for span in spans.dropFirst() {
            if span.style != style {
                result.append(Span(text: text, style: style))
                text = span.text
                style = span.style
            } else {
                text.append(contentsOf: span.text)
            }
        }
        result.append(Span(text: text, style: style))
        return result
    }

    private static func indexed(_ value: Int) -> UInt32 {
        if value < 16 { return Self.basic[value] }
        if value >= 232 {
            let gray = UInt32(8 + 10 * (value - 232))
            return (gray << 16) | (gray << 8) | gray
        }
        let levels: [UInt32] = [0, 95, 135, 175, 215, 255]
        let cube = value - 16
        return (levels[cube / 36] << 16) | (levels[cube / 6 % 6] << 8) | levels[cube % 6]
    }

    private static func color(_ values: [Substring]) -> UInt32? {
        let numbers = values.compactMap { Int($0) }
        guard numbers.count == values.count, numbers.allSatisfy({ (0...255).contains($0) }) else {
            return nil
        }
        if numbers.count == 1 { return Self.indexed(numbers[0]) }
        guard numbers.count == 3 else { return nil }
        return UInt32(numbers[0] << 16 | numbers[1] << 8 | numbers[2])
    }

    private static func apply(_ parameters: String, to original: Style) -> Style {
        if parameters.isEmpty { return Style() }
        guard
            parameters.unicodeScalars.allSatisfy({
                (0x30...0x39).contains($0.value) || $0 == ";" || $0 == ":"
            })
        else { return original }
        let parts = parameters.split(separator: ";", omittingEmptySubsequences: false)
        var style = original
        var index = 0
        while index < parts.count {
            let part = parts[index]
            if part.contains(":") {
                let fields = part.split(separator: ":", omittingEmptySubsequences: false)
                guard let command = Int(fields[0]), command == 38 || command == 48,
                    fields.count >= 3, let mode = Int(fields[1])
                else { return original }
                let components: [Substring]
                if mode == 5, fields.count == 3 {
                    components = [fields[2]]
                } else if mode == 2, fields.count == 5 {
                    components = Array(fields[2...])
                } else if mode == 2, fields.count == 6, fields[2].isEmpty {
                    components = Array(fields[3...])
                } else {
                    return original
                }
                guard let color = Self.color(components) else { return original }
                if command == 38 { style.foreground = color } else { style.background = color }
                index += 1
                continue
            }
            guard let code = part.isEmpty ? 0 : Int(part), code <= Int32.max else { return original }
            switch code {
            case 0: style = Style()
            case 1: style.bold = true
            case 2: style.dim = true
            case 3: style.italic = true
            case 4: style.underline = true
            case 7: style.inverse = true
            case 22:
                style.bold = false
                style.dim = false
            case 23: style.italic = false
            case 24: style.underline = false
            case 27: style.inverse = false
            case 30...37: style.foreground = Self.indexed(code - 30)
            case 90...97: style.foreground = Self.indexed(code - 90 + 8)
            case 40...47: style.background = Self.indexed(code - 40)
            case 100...107: style.background = Self.indexed(code - 100 + 8)
            case 39: style.foreground = nil
            case 49: style.background = nil
            case 38, 48:
                guard index + 1 < parts.count, let mode = Int(parts[index + 1]),
                    mode == 5 || mode == 2
                else { return original }
                let count = mode == 5 ? 1 : 3
                guard index + 1 + count < parts.count,
                    let color = Self.color(Array(parts[(index + 2)...(index + 1 + count)]))
                else { return original }
                if code == 38 { style.foreground = color } else { style.background = color }
                index += count + 1
            default: break
            }
            index += 1
        }
        return style
    }

    public static func blend(_ foreground: UInt32, over background: UInt32, opacity: Double) -> UInt32 {
        var result: UInt32 = 0
        for shift in [16, 8, 0] {
            let component =
                Double((foreground >> shift) & 255) * opacity
                + Double((background >> shift) & 255) * (1 - opacity)
            result |= UInt32(component.rounded()) << shift
        }
        return result
    }

    public static func contrast(_ foreground: UInt32, _ background: UInt32) -> Double {
        func luminance(_ rgb: UInt32) -> Double {
            let channels = [16, 8, 0].map { shift -> Double in
                let value = Double((rgb >> shift) & 255) / 255
                return value <= 0.04045 ? value / 12.92 : pow((value + 0.055) / 1.055, 2.4)
            }
            return channels[0] * 0.2126 + channels[1] * 0.7152 + channels[2] * 0.0722
        }
        let a = luminance(foreground)
        let b = luminance(background)
        return (max(a, b) + 0.05) / (min(a, b) + 0.05)
    }

    public static func colors(_ style: Style, foreground: UInt32, background: UInt32)
        -> (foreground: UInt32, background: UInt32)
    {
        var fg = style.foreground ?? foreground
        var bg = style.background ?? background
        if style.inverse { swap(&fg, &bg) }
        if style.dim { fg = Self.blend(fg, over: bg, opacity: 0.5) }
        if Self.contrast(fg, bg) < 4.5 {
            let candidates: [(color: UInt32, distance: Double)] = [UInt32(0), 0xffffff].compactMap {
                target in
                guard Self.contrast(target, bg) >= 4.5 else { return nil }
                var low = 0.0
                var high = 1.0
                for _ in 0..<24 {
                    let mid = (low + high) / 2
                    if Self.contrast(Self.blend(target, over: fg, opacity: mid), bg) >= 4.5 {
                        high = mid
                    } else {
                        low = mid
                    }
                }
                let color = Self.blend(target, over: fg, opacity: high)
                let distance = [16, 8, 0].reduce(0.0) { total, shift in
                    let delta = Double((color >> shift) & 255) - Double((fg >> shift) & 255)
                    return total + delta * delta
                }
                return (color, distance)
            }
            fg = candidates.min(by: { $0.distance < $1.distance })!.color
        }
        return (fg, bg)
    }
}
