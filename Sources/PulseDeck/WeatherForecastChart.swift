import Charts
import SwiftUI

enum WeatherForecastMetric: String, CaseIterable, Identifiable {
    static let defaultsKey = "PulseDeck.Weather.forecastGraph"
    static let dateKey = "PulseDeck.Weather.showForecastDates"

    case temperature = "Temperature", precipitation = "Precipitation chance", cloudCover = "Cloud cover"

    var id: Self { self }
    var isPercentage: Bool { self != .temperature }

    func hourlyValue(_ hours: PlacesForecast.Hourly, at index: Int) -> Double? {
        switch self {
        case .temperature: hours.temperature[index]
        case .precipitation: hours.precipitation[index]
        case .cloudCover: hours.cloudCover[index]
        }
    }
}

struct WeatherForecastSeries {
    struct Sample: Identifiable {
        let date: Date
        let value: Double?
        var low: Double? = nil
        var id: Date { date }
    }

    let samples: [Sample]
    let metric: WeatherForecastMetric
    let isDaily: Bool
    let temperatureUnit: WeatherTemperatureUnit

    static func hourly(_ hours: PlacesForecast.Hourly, indices: [Int], metric: WeatherForecastMetric,
                       temperatureUnit: WeatherTemperatureUnit = .celsius) -> Self {
        let samples = indices.map { index in
            let reading = metric.hourlyValue(hours, at: index)
            let value = metric.isPercentage ? percentage(reading) : temperatureUnit.value(reading)
            return Sample(date: date(hours.time[index]), value: value)
        }
        return Self(samples: samples, metric: metric, isDaily: false, temperatureUnit: temperatureUnit)
    }

    static func daily(_ forecast: PlacesForecast, zone: TimeZone, metric: WeatherForecastMetric,
                      temperatureUnit: WeatherTemperatureUnit = .celsius) -> Self {
        let days = forecast.daily
        var dailyCloudCover: [Date: [Double]] = [:]
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = zone
        if metric == .cloudCover {
            let hours = forecast.hourly
            for index in hours.time.indices {
                guard let value = percentage(hours.cloudCover[index]) else { continue }
                dailyCloudCover[calendar.startOfDay(for: date(hours.time[index])), default: []].append(value)
            }
        }
        let samples = days.time.indices.map { index in
            // Open-Meteo daily timestamps use the API's midnight offset. Midday keeps the local date across DST.
            let localDay = date(days.time[index]).addingTimeInterval(12 * 3_600)
            let start = calendar.startOfDay(for: localDay)
            switch metric {
            case .temperature:
                return Sample(date: localDay, value: temperatureUnit.value(days.high[index]),
                              low: temperatureUnit.value(days.low[index]))
            case .precipitation:
                return Sample(date: localDay, value: percentage(days.precipitation[index]))
            case .cloudCover:
                let readings = dailyCloudCover[start]
                let mean = readings.map { $0.reduce(0, +) / Double($0.count) }
                return Sample(date: localDay, value: mean)
            }
        }
        return Self(samples: samples, metric: metric, isDaily: true, temperatureUnit: temperatureUnit)
    }

    struct Point: Identifiable {
        let id: Date
        let value: Double
        let segment: Int
    }

    var line: [Point] {
        var segment = 0
        return samples.compactMap { sample in
            guard let value = sample.value else {
                segment += 1
                return nil
            }
            return Point(id: sample.date, value: value, segment: segment)
        }
    }

    var xDomain: ClosedRange<Date>? {
        guard let first = samples.first?.date, let last = samples.last?.date else { return nil }
        let padding: TimeInterval = isDaily ? 12 * 3_600 : 1_800
        return first.addingTimeInterval(-padding)...last.addingTimeInterval(padding)
    }

    var yDomain: ClosedRange<Double>? {
        let values = samples.flatMap { [$0.value, $0.low].compactMap { $0 } }
        guard let lower = values.min(), let upper = values.max() else { return nil }
        if metric.isPercentage { return 0...100 }
        let padding = max((upper - lower) * 0.12, 1)
        return (lower - padding)...(upper + padding)
    }

    private static func date(_ timestamp: Int) -> Date { Date(timeIntervalSince1970: Double(timestamp)) }

    private static func percentage(_ reading: Double?) -> Double? {
        guard let reading, (0...100).contains(reading) else { return nil }
        return reading
    }
}

struct WeatherForecastChart: View {
    let series: WeatherForecastSeries
    let zone: TimeZone
    let showDates: Bool
    var temperatureDecimals = 0

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            Text(title).font(.caption.weight(.medium)).foregroundStyle(.secondary)
            plot
        }
    }

    private var title: LocalizedStringKey {
        guard series.isDaily else { return LocalizedStringKey(series.metric.rawValue) }
        switch series.metric {
        case .temperature: return "Temperature range"
        case .precipitation: return "Peak precipitation chance"
        case .cloudCover: return "Average cloud cover"
        }
    }

    @ViewBuilder
    private var plot: some View {
        if let xDomain = series.xDomain, let yDomain = series.yDomain {
            Chart {
                if series.isDaily && series.metric == .temperature {
                    ForEach(series.samples) { sample in
                        if let low = sample.low, let high = sample.value {
                            RuleMark(x: .value("Time", sample.date),
                                     yStart: .value("Low", low), yEnd: .value("High", high))
                                .lineStyle(StrokeStyle(lineWidth: 5, lineCap: .round))
                        } else if let available = sample.low ?? sample.value {
                            PointMark(x: .value("Time", sample.date), y: .value("Temperature", available))
                        }
                    }
                } else {
                    ForEach(series.line) { point in
                        LineMark(x: .value("Time", point.id), y: .value(series.metric.rawValue, point.value),
                                 series: .value("Segment", point.segment))
                        PointMark(x: .value("Time", point.id), y: .value(series.metric.rawValue, point.value))
                            .symbolSize(12)
                    }
                }
            }
            .foregroundStyle(Color.teal)
            .chartXScale(domain: xDomain)
            .chartYScale(domain: yDomain)
            .chartXAxis {
                let step = series.isDaily ? 1 : 6
                AxisMarks(values: series.samples.enumerated().compactMap { $0.offset.isMultiple(of: step) ? $0.element.date : nil }) {
                    axis in
                    AxisTick()
                    if let date = axis.as(Date.self) {
                        AxisValueLabel(anchor: series.isDaily ? .top : .topLeading) {
                            Text(axisLabel(date)).fixedSize()
                        }
                    }
                }
            }
            .chartYAxis {
                AxisMarks(values: series.metric.isPercentage ? .stride(by: 25.0) : .automatic(desiredCount: 4)) { axis in
                    AxisGridLine()
                    if let value = axis.as(Double.self) {
                        AxisValueLabel {
                            Text(valueLabel(value))
                        }
                    }
                }
            }
            .frame(height: 112)
            .accessibilityLabel(Text(title))
        } else {
            let metric = NSLocalizedString(series.metric.rawValue, comment: "Forecast graph metric")
            Text("\(metric) unavailable for this forecast").foregroundStyle(.secondary)
        }
    }

    func axisLabel(_ date: Date) -> String {
        let style = Date.FormatStyle(timeZone: zone)
        if series.isDaily {
            return date.formatted(showDates ? style.day() : style.weekday(.abbreviated))
        }
        if showDates && date == series.samples.first?.date {
            return date.formatted(style.month(.abbreviated).day().hour())
        }
        return date.formatted(style.hour())
    }

    func valueLabel(_ value: Double) -> String {
        let decimals = series.metric.isPercentage ? 0 : temperatureDecimals
        let unit = series.metric.isPercentage ? "%" : series.temperatureUnit.symbol
        return value.formatted(.number.precision(.fractionLength(decimals))) + unit
    }
}
