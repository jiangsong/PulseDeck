import Charts
import SwiftUI

struct CPUExecutionHistoryChart: View {
    let user: AveragedHistorySeries
    let system: AveragedHistorySeries
    let userColor: Color
    let systemColor: Color
    let window: ClosedRange<Date>

    private let userLabel = String(localized: "CPU user time")
    private let systemLabel = String(localized: "CPU system time")

    var body: some View {
        let systemByDate = Dictionary(system.averages.map { ($0.date, $0.value) }, uniquingKeysWith: { _, last in last })
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 12) {
                legend(userLabel, color: userColor)
                legend(systemLabel, color: systemColor)
            }
            Chart {
                ForEach(user.averages) { sample in
                    if let systemValue = systemByDate[sample.date] {
                        let total = min(1, sample.value + systemValue)
                        BarMark(x: .value("Time", sample.date), yStart: .value("Idle", 0.0),
                                yEnd: .value("Usage", sample.value), width: .fixed(2))
                            .foregroundStyle(userColor)
                            .accessibilityLabel(userLabel)
                            .accessibilityValue(percent(sample.value))
                        BarMark(x: .value("Time", sample.date), yStart: .value("User", sample.value),
                                yEnd: .value("Usage", total), width: .fixed(2))
                            .foregroundStyle(systemColor)
                            .accessibilityLabel(systemLabel)
                            .accessibilityValue(percent(systemValue))
                    }
                }
                archivedMarks(user.legacyPeaks, label: userLabel, color: userColor)
                archivedMarks(system.legacyPeaks, label: systemLabel, color: systemColor)
            }
            .historyHover([HistoryHoverSeries(userLabel, user), HistoryHoverSeries(systemLabel, system)], format: percent)
            .chartXScale(domain: window)
            .chartYScale(domain: 0.0...1.0)
            .chartYAxis { AxisMarks(format: FloatingPointFormatStyle<Double>.Percent.percent) }
            .frame(height: 112)
        }
    }

    private func legend(_ label: String, color: Color) -> some View {
        HStack(spacing: 4) {
            Circle().fill(color).frame(width: 7, height: 7).accessibilityHidden(true)
            Text(verbatim: label)
        }
        .font(.caption)
    }

    @ChartContentBuilder
    private func archivedMarks(_ marks: [HistoryMark], label: String, color: Color) -> some ChartContent {
        ForEach(marks) { mark in
            PointMark(x: .value("Time", mark.date), y: .value("Usage", mark.value))
                .foregroundStyle(color)
                .symbol(.diamond)
                .accessibilityLabel(label)
                .accessibilityValue(percent(mark.value))
        }
    }
}
