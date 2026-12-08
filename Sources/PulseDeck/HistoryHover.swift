import Charts
import SwiftUI

struct HistoryHoverSeries {
    let name: String
    let marks: [HistoryMark]
    let archivedPeaks: [HistoryMark]

    init(_ name: String, _ marks: [HistoryMark], archivedPeaks: [HistoryMark] = []) {
        self.name = name
        self.marks = marks
        self.archivedPeaks = archivedPeaks
    }

    init(_ name: String, _ series: AveragedHistorySeries) {
        self.init(name, series.averages, archivedPeaks: series.legacyPeaks)
    }

    struct Reading: Identifiable {
        let name: String
        let mark: HistoryMark
        let archivedPeak: Bool

        var id: String { name }
        var label: String { archivedPeak ? name + " · archived peak" : name }
    }

    func reading(at date: Date, tolerance: TimeInterval) -> Reading? {
        let regular = nearest(in: marks, to: date, tolerance: tolerance, withinSegment: true)
        let peak = nearest(in: archivedPeaks, to: date, tolerance: tolerance, withinSegment: false)
        if let peak, regular.map({ distance(peak, from: date) < distance($0, from: date) }) ?? true {
            return Reading(name: name, mark: peak, archivedPeak: true)
        }
        return regular.map { Reading(name: name, mark: $0, archivedPeak: false) }
    }

    private func nearest(in points: [HistoryMark], to date: Date, tolerance: TimeInterval,
                         withinSegment: Bool) -> HistoryMark? {
        var low = 0
        var high = points.count
        while low < high {
            let middle = low + (high - low) / 2
            if points[middle].date < date { low = middle + 1 }
            else { high = middle }
        }
        let before = low > 0 ? points[low - 1] : nil
        let after = low < points.count ? points[low] : nil
        let connected = withinSegment && before != nil && before?.segment == after?.segment
        let nearby = [before, after].compactMap { $0 }.min { distance($0, from: date) < distance($1, from: date) }
        guard let nearby, connected || distance(nearby, from: date) <= tolerance else { return nil }
        return nearby
    }

    private func distance(_ mark: HistoryMark, from date: Date) -> TimeInterval {
        abs(mark.date.timeIntervalSince(date))
    }
}

struct HistoryReadout: View {
    let date: Date
    let readings: [HistoryHoverSeries.Reading]
    let format: (Double) -> String

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(date.formatted(.dateTime.month(.abbreviated).day().hour().minute().second()))
                .fontWeight(.semibold)
            ForEach(readings) { reading in
                HStack(spacing: 8) {
                    Text(reading.label).lineLimit(1)
                    Spacer(minLength: 0)
                    if reading.mark.date != date {
                        Text(reading.mark.date.formatted(
                            date: Calendar.current.isDate(reading.mark.date, inSameDayAs: date) ? .omitted : .abbreviated,
                            time: .standard
                        ))
                            .lineLimit(1)
                            .foregroundStyle(.secondary)
                    }
                    Text(format(reading.mark.value)).monospacedDigit()
                }
            }
        }
        .font(.caption)
        .padding(6)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 6))
        .overlay { RoundedRectangle(cornerRadius: 6).strokeBorder(.secondary.opacity(0.25)) }
    }
}

extension View {
    func historyHover(_ series: [HistoryHoverSeries], format: @escaping (Double) -> String) -> some View {
        chartOverlay { proxy in HistoryHoverOverlay(proxy: proxy, series: series, format: format) }
    }
}

extension ChartProxy {
    func plotBounds(in geometry: GeometryProxy) -> CGRect? {
        if #available(macOS 14.0, *) {
            return plotFrame.map { geometry[$0] }
        }
        return geometry[plotAreaFrame]
    }
}

private struct HistoryHoverOverlay: View {
    let proxy: ChartProxy
    let series: [HistoryHoverSeries]
    let format: (Double) -> String
    @State private var pointer: CGPoint?

    var body: some View {
        GeometryReader { geometry in
            if let frame = proxy.plotBounds(in: geometry) {
                Color.clear
                    .contentShape(Rectangle())
                    .onContinuousHover { phase in
                        switch phase {
                        case .active(let point): pointer = point
                        case .ended: pointer = nil
                        }
                    }
                if let pointer, frame.contains(pointer), let selection = selection(at: pointer.x - frame.minX, width: frame.width),
                   let sampleX = proxy.position(forX: selection.date) {
                    Rectangle()
                        .fill(.secondary.opacity(0.6))
                        .frame(width: 1, height: frame.height)
                        .offset(x: frame.minX + sampleX, y: frame.minY)
                        .allowsHitTesting(false)
                        .accessibilityHidden(true)
                    let width = min(250, max(0, frame.width - 8))
                    HistoryReadout(date: selection.date, readings: selection.readings, format: format)
                        .frame(width: width)
                        .offset(x: sampleX < frame.width / 2 ? frame.maxX - width - 4 : frame.minX + 4, y: frame.minY + 3)
                        .allowsHitTesting(false)
                }
            }
        }
    }

    private func selection(at x: CGFloat, width: CGFloat) -> (date: Date, readings: [HistoryHoverSeries.Reading])? {
        guard let date: Date = proxy.value(atX: x) else { return nil }
        let start: Date = proxy.value(atX: max(0, x - 4)) ?? date
        let end: Date = proxy.value(atX: min(width, x + 4)) ?? date
        let tolerance = max(date.timeIntervalSince(start), end.timeIntervalSince(date))
        let readings = series.compactMap { $0.reading(at: date, tolerance: tolerance) }
        let anchor = readings.min { abs($0.mark.date.timeIntervalSince(date)) < abs($1.mark.date.timeIntervalSince(date)) }
        return anchor.map { ($0.mark.date, readings) }
    }
}
