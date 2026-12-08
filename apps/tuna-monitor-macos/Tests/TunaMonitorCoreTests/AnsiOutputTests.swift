import Foundation
import Testing
import TunaContract

@testable import TunaMonitorCore

@Suite struct AnsiOutputTests {
    @Test func sharedParserContract() throws {
        let url = MonitorFixtureTests.directory.deletingLastPathComponent().appendingPathComponent(
            "ansi-output.json")
        let data = try Data(contentsOf: url)
        let root = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
        let cases = try #require(root["cases"] as? [[String: Any]])
        #expect(!cases.isEmpty)
        for entry in cases {
            let name = try #require(entry["name"] as? String)
            let records = try #require(entry["records"] as? [[String: Any]]).map {
                try Tuna_OutputLine(jsonString: JobOutputTests.json($0))
            }
            let expected = try #require(entry["lines"] as? [[String: Any]])
            let lines = JobOutput.lines(records)
            let actual = lines.map(Self.describe)
            #expect(
                NSArray(array: actual).isEqual(to: expected), "\(name): \(JobOutputTests.json(actual))")
            for line in lines {
                #expect(line.text == line.spans.map(\.text).joined(), "\(name)")
                #expect(!line.text.contains("\u{1b}"), "\(name)")
            }
            let filtered = JobOutput.rows(JobOutput.Full(summary: nil, lines: records), filter: .stderr)
                .compactMap { row -> JobOutput.Line? in
                    if case .line(let line) = row { return line }
                    return nil
                }
            #expect(filtered == lines.filter(\.stderr), "\(name): filtering must not change style state")
        }
    }

    @Test func contrastOnLightDarkStderrAndMidtoneSurfaces() {
        for background in [UInt32(0xffffff), 0xf2f2f7, 0xffeded, 0x1e1e1e, 0x352425, 0x757575] {
            let foreground: UInt32 = background == 0x1e1e1e || background == 0x352425 ? 0xffffff : 0
            for index in 0..<256 {
                var style = AnsiOutput.Style()
                _ = AnsiOutput.parse("\u{1b}[38;5;\(index)mX", style: &style)
                for variant in 0..<3 {
                    style.dim = variant == 1
                    style.inverse = variant == 2
                    let colors = AnsiOutput.colors(style, foreground: foreground, background: background)
                    #expect(Self.ratio(colors.foreground, colors.background) >= 4.5 - 1e-10)
                    let expectedBackground = style.inverse ? style.foreground! : background
                    #expect(colors.background == expectedBackground)
                    if variant == 0, Self.ratio(style.foreground!, background) >= 4.5 {
                        #expect(colors.foreground == style.foreground)
                    }
                }
            }
        }
        var nearBlack = AnsiOutput.Style()
        nearBlack.foreground = 0x050505
        let adjusted = AnsiOutput.colors(nearBlack, foreground: 0, background: 0x757575)
        #expect(
            adjusted.foreground < 0x050505,
            "prefer the nearby black solution, not an unnecessary flip to white")
        var custom = AnsiOutput.Style()
        custom.foreground = 0xfefefe
        custom.background = 0x010203
        #expect(AnsiOutput.colors(custom, foreground: 0, background: 0xffffff).background == 0x010203)
    }

    @Test func repeatedCommandsAtTheRecordLimitRemainOneTextSpan() {
        var style = AnsiOutput.Style()
        let spans = AnsiOutput.parse(
            String(repeating: "\u{1b}[31m", count: 13_000) + "end", style: &style)
        #expect(spans.count == 1)
        #expect(spans.first?.text == "end")
        #expect(spans.first?.style.foreground == 0xcd0000)
        let repeated = AnsiOutput.parse(String(repeating: "\u{1b}[31mx", count: 10_000), style: &style)
        #expect(repeated.count == 1)
        #expect(repeated.first?.text == String(repeating: "x", count: 10_000))
        #expect(
            AnsiOutput.parse("\u{1b}]" + String(repeating: "x", count: 65_534), style: &style).isEmpty)
        #expect(AnsiOutput.parse("next", style: &style).first?.text == "next")
    }

    private static func describe(_ line: JobOutput.Line) -> [String: Any] {
        [
            "text": line.text,
            "spans": line.spans.map { span -> [String: Any] in
                var value: [String: Any] = ["text": span.text]
                if span.style.bold { value["bold"] = true }
                if span.style.dim { value["dim"] = true }
                if span.style.italic { value["italic"] = true }
                if span.style.underline { value["underline"] = true }
                if span.style.inverse { value["inverse"] = true }
                if let color = span.style.foreground { value["foreground"] = String(format: "%06x", color) }
                if let color = span.style.background { value["background"] = String(format: "%06x", color) }
                return value
            },
        ]
    }

    private static func ratio(_ a: UInt32, _ b: UInt32) -> Double {
        func luminance(_ rgb: UInt32) -> Double {
            func linear(_ component: UInt32) -> Double {
                let c = Double(component) / 255
                return c <= 0.04045 ? c / 12.92 : pow((c + 0.055) / 1.055, 2.4)
            }
            return 0.2126 * linear(rgb >> 16 & 255) + 0.7152 * linear(rgb >> 8 & 255) + 0.0722
                * linear(rgb & 255)
        }
        let x = luminance(a)
        let y = luminance(b)
        return (max(x, y) + 0.05) / (min(x, y) + 0.05)
    }
}
