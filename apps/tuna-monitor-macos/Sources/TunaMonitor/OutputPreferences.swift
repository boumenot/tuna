import Foundation
import Observation
import TunaMonitorCore

@MainActor @Observable
final class OutputPreferences {
    var timestampMode: JobOutput.TimestampMode {
        didSet { self.defaults?.set(self.timestampMode.rawValue, forKey: "outputTimestampMode") }
    }
    var wrapLines: Bool {
        didSet { self.defaults?.set(self.wrapLines, forKey: "outputWrapLines") }
    }
    var colors: Bool {
        didSet { self.defaults?.set(self.colors, forKey: "outputColors") }
    }
    let timeZone: TimeZone
    let scrollX: Double
    private let defaults: UserDefaults?

    init(fixture: MonitorFixture.View? = nil) {
        self.defaults = fixture == nil ? .standard : nil
        self.timestampMode =
            fixture?.timestampMode
            ?? JobOutput.TimestampMode(
                rawValue: UserDefaults.standard.string(forKey: "outputTimestampMode") ?? "off") ?? .off
        self.wrapLines = fixture?.wrapLines ?? UserDefaults.standard.bool(forKey: "outputWrapLines")
        self.colors = fixture?.colors ?? (UserDefaults.standard.object(forKey: "outputColors") as? Bool ?? true)
        self.timeZone = fixture?.outputTimeZone ?? .current
        self.scrollX = fixture?.outputScrollX ?? 0
    }
}
