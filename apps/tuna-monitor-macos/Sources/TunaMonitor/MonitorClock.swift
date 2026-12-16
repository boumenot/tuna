import SwiftUI

/// A TimelineView schedule that redraws once a second only while the content
/// shows time-dependent text; otherwise it draws once and stays idle until the
/// view's inputs change (docs/design/monitor/README.md, Clock).
struct MonitorClock: TimelineSchedule {
    var ticking: Bool

    func entries(from startDate: Date, mode: TimelineScheduleMode) -> AnyIterator<Date> {
        var next: Date? = startDate
        return AnyIterator {
            defer { next = self.ticking ? next?.addingTimeInterval(1) : nil }
            return next
        }
    }
}

/// Counts evaluations of the monitor's content so tests can prove that clock
/// ticks redraw only time-dependent content.
@MainActor
enum RedrawProbe {
    enum Area: Hashable {
        case header
        case page
        case activeWorkClock
    }

    private(set) static var counts: [Area: Int] = [:]

    static func hit(_ area: Area) {
        Self.counts[area, default: 0] += 1
    }
}
