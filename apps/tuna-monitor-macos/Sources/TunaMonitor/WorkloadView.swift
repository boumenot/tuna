import Charts
import SwiftUI
import TunaContract
import TunaMonitorCore

#if DEBUG
    final class WorkloadWindowProbe {
        var selection: Binding<WorkloadWindow>?
    }

    extension EnvironmentValues {
        @Entry var workloadWindowProbe: WorkloadWindowProbe? = nil
    }
#endif

struct WorkloadView: View {
    let session: MonitorSession
    let state: MonitorState
    let live: Bool

    @Binding var window: WorkloadWindow
    #if DEBUG
        @Environment(\.workloadWindowProbe) private var windowProbe
    #endif

    var body: some View {
        let page = Workload.page(self.state, window: self.window)
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text("Last")
                Picker("Workload window", selection: self.$window) {
                    Text("24 hours").tag(WorkloadWindow.day)
                    Text("7 days").tag(WorkloadWindow.week)
                    Text("30 days").tag(WorkloadWindow.month)
                }
                .labelsHidden()
                .fixedSize()
                Text("· \(self.window.bucketTitle)")
                if let range = page.range {
                    Text("· \(range)").foregroundStyle(.secondary)
                }
                Spacer()
            }
            .font(.callout)
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            Divider()
            if let message = page.message {
                VStack {
                    Spacer()
                    Label(
                        message,
                        systemImage: self.state.analyticsLoad == .unsupported
                            ? "exclamationmark.triangle" : "chart.bar.xaxis"
                    )
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .padding(24)
                    Spacer()
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                GeometryReader { geometry in
                    HStack(alignment: .top, spacing: 0) {
                        VStack(alignment: .leading, spacing: 0) {
                            self.charts(page)
                                .padding(.horizontal, 12)
                                .padding(.vertical, 8)
                            Divider()
                            self.notes(page)
                        }
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        Divider()
                        ScrollView {
                            self.inspector(page)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .padding(12)
                        }
                        .frame(width: min(290, max(200, geometry.size.width * 0.3)))
                        .frame(maxHeight: .infinity)
                        .background(Color.secondary.opacity(0.06))
                    }
                }
            }
        }
        .task(id: "\(self.window.rawValue) \(self.state.isLive)") {
            guard self.live, self.state.isLive else { return }
            while !Task.isCancelled {
                await self.session.loadAnalytics(self.window)
                try? await Task.sleep(for: .seconds(60))
            }
        }
        #if DEBUG
            .onAppear { self.windowProbe?.selection = self.$window }
            .onDisappear { self.windowProbe?.selection = nil }
        #endif
    }

    // MARK: Charts

    private static let startedColor = Color.blue
    private static let finishedColor = Color.green
    private static let occupiedColor = Color.orange
    private static let capacityColor = Color.red
    private static let cpuColor = Color.blue
    private static let cpuPeakColor = Color.cyan
    private static let memoryColor = Color.purple

    @ViewBuilder
    private func charts(_ page: Workload.Page) -> some View {
        let labels = Self.axisLabels(page.buckets)
        VStack(alignment: .leading, spacing: 10) {
            self.chartTitle("Jobs started and finished")
            Chart {
                ForEach(page.buckets) { bucket in
                    BarMark(x: .value("Bucket", bucket.label), y: .value("Jobs", bucket.started))
                        .foregroundStyle(by: .value("Series", "Started"))
                        .position(by: .value("Series", "Started"))
                    BarMark(x: .value("Bucket", bucket.label), y: .value("Jobs", bucket.finished))
                        .foregroundStyle(by: .value("Series", "Finished"))
                        .position(by: .value("Series", "Finished"))
                }
            }
            .chartForegroundStyleScale(["Started": Self.startedColor, "Finished": Self.finishedColor])
            .chartXAxis { Self.xAxis(labels) }
            .chartLegend(position: .top, alignment: .trailing)
            self.chartTitle(page.capacity.map { "Concurrency · capacity \($0)" } ?? "Concurrency")
            Chart {
                ForEach(page.buckets) { bucket in
                    BarMark(x: .value("Bucket", bucket.label), y: .value("Jobs", bucket.activePeak))
                        .foregroundStyle(by: .value("Series", "Peak running jobs"))
                        .opacity(0.55)
                }
                ForEach(page.buckets) { bucket in
                    LineMark(x: .value("Bucket", bucket.label), y: .value("Units", bucket.occupied))
                        .foregroundStyle(by: .value("Series", "Average occupied units"))
                        .interpolationMethod(.monotone)
                }
                if let capacity = page.capacity {
                    RuleMark(y: .value("Capacity", capacity))
                        .foregroundStyle(Self.capacityColor)
                        .lineStyle(StrokeStyle(lineWidth: 1, dash: [4, 3]))
                }
            }
            .chartForegroundStyleScale([
                "Peak running jobs": Self.startedColor, "Average occupied units": Self.occupiedColor,
            ])
            .chartXAxis { Self.xAxis(labels) }
            .chartLegend(position: .top, alignment: .trailing)
            self.chartTitle("Host CPU and memory · whole machine")
            Chart {
                ForEach(Self.segments(page.buckets), id: \.id) { point in
                    LineMark(
                        x: .value("Bucket", point.label), y: .value("Percent", point.value),
                        series: .value("Segment", point.series)
                    )
                    .foregroundStyle(by: .value("Series", point.metric))
                    PointMark(x: .value("Bucket", point.label), y: .value("Percent", point.value))
                        .foregroundStyle(by: .value("Series", point.metric))
                        .symbolSize(10)
                }
            }
            .chartForegroundStyleScale([
                "CPU average": Self.cpuColor, "CPU peak": Self.cpuPeakColor, "Memory in use": Self.memoryColor,
            ])
            .chartYScale(domain: 0...100)
            .chartYAxis {
                AxisMarks(values: [0, 50, 100]) { value in
                    AxisGridLine()
                    AxisValueLabel { Text("\(value.as(Int.self) ?? 0)%") }
                }
            }
            .chartXScale(domain: page.buckets.map(\.label))
            .chartXAxis { Self.xAxis(labels) }
            .chartLegend(position: .top, alignment: .trailing)
        }
    }

    /// Untruncated labels: categorical slots are narrower than a time.
    private static func xAxis(_ labels: [String]) -> some AxisContent {
        AxisMarks(values: labels) { value in
            AxisGridLine()
            AxisTick()
            AxisValueLabel(anchor: .topLeading, collisionResolution: .disabled) {
                Text(value.as(String.self) ?? "").fixedSize()
            }
        }
    }

    private func chartTitle(_ title: String) -> some View {
        Text(title).font(.headline)
    }

    private static func axisLabels(_ buckets: [Workload.Bucket]) -> [String] {
        let step = max(1, Int((Double(buckets.count) / 8).rounded(.up)))
        return buckets.enumerated().filter { $0.offset % step == 0 }.map(\.element.label)
    }

    private struct Point {
        let id: String
        let label: String
        let metric: String
        let series: String
        let value: Double
    }

    /// Host series split at buckets without samples, so a gap is not drawn
    /// as a line between its neighbours.
    private static func segments(_ buckets: [Workload.Bucket]) -> [Point] {
        let metrics: [(String, (Workload.Bucket) -> Double?)] = [
            ("CPU peak", \.cpuPeak), ("CPU average", \.cpuAverage), ("Memory in use", \.memoryPercent),
        ]
        var points: [Point] = []
        for (metric, value) in metrics {
            var segment = 0
            for bucket in buckets {
                guard let value = value(bucket) else {
                    segment += 1
                    continue
                }
                points.append(
                    Point(
                        id: "\(metric) \(bucket.label)", label: bucket.label, metric: metric,
                        series: "\(metric) \(segment)", value: value))
            }
        }
        return points
    }

    // MARK: Notes and inspector

    private func notes(_ page: Workload.Page) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            ForEach(page.notes, id: \.self) { note in
                Text(note).fixedSize(horizontal: false, vertical: true)
            }
        }
        .font(.callout)
        .foregroundStyle(.secondary)
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
    }

    @ViewBuilder
    private func inspector(_ page: Workload.Page) -> some View {
        VStack(alignment: .leading, spacing: 7) {
            Text("Highlights").font(.headline)
            ForEach(page.highlights, id: \.self) { line in
                Text(line).font(.callout).fixedSize(horizontal: false, vertical: true)
            }
            Divider().padding(.vertical, 4)
            Text("Finished jobs").font(.headline)
            ForEach(page.summary, id: \.self) { item in
                VStack(alignment: .leading, spacing: 1) {
                    HStack(alignment: .firstTextBaseline) {
                        Text(item.label).foregroundStyle(.secondary)
                        Spacer()
                        if let coverage = item.coverage {
                            Text(coverage).font(.caption).foregroundStyle(.secondary)
                        }
                    }
                    Text(item.value)
                        .foregroundStyle(item.value == "not recorded" ? .secondary : .primary)
                }
                .font(.callout)
            }
            if !page.outcomes.isEmpty {
                Divider().padding(.vertical, 4)
                Text("By outcome").font(.headline)
                ForEach(page.outcomes, id: \.self) { row in
                    VStack(alignment: .leading, spacing: 1) {
                        HStack {
                            Text(row.title)
                            Spacer()
                            Text("\(row.count)").monospacedDigit()
                        }
                        Text("\(row.elapsed) · \(row.cpu)")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    .font(.callout)
                }
            }
        }
        .textSelection(.enabled)
    }
}
