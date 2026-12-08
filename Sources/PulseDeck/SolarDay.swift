import Charts
import SwiftUI

struct AltitudeTrack {
    struct Sample: Identifiable {
        let date: Date
        let altitude: Double
        var id: Date { date }
    }

    let samples: [Sample]
    private let altitude: (Date) -> Double

    init(day: DateInterval, altitude: @escaping (Date) -> Double) {
        self.altitude = altitude
        func sample(at date: Date) -> Sample { Sample(date: date, altitude: altitude(date)) }
        let step = 10 * 60.0
        let grid = stride(from: 0.0, to: day.duration, by: step).map {
            sample(at: day.start.addingTimeInterval($0))
        } + [sample(at: day.end)]
        // Refine extrema so a short band near polar noon or midnight survives sampling.
        var extrema: [Sample] = []
        for index in grid.indices.dropFirst().dropLast() {
            let left = grid[index - 1]
            let middle = grid[index]
            let right = grid[index + 1]
            let isPeak = middle.altitude > left.altitude && middle.altitude >= right.altitude
            let isTrough = middle.altitude < left.altitude && middle.altitude <= right.altitude
            guard isPeak || isTrough else { continue }
            var low = left.date
            var high = right.date
            while high.timeIntervalSince(low) > 1 {
                let third = high.timeIntervalSince(low) / 3
                let first = sample(at: low.addingTimeInterval(third))
                let second = sample(at: high.addingTimeInterval(-third))
                if (first.altitude < second.altitude) == isPeak { low = first.date } else { high = second.date }
            }
            let extremum = sample(at: low.addingTimeInterval(high.timeIntervalSince(low) / 2))
            if extremum.date != middle.date { extrema.append(extremum) }
        }
        samples = (grid + extrema).sorted { $0.date < $1.date }
    }

    func crossings(at threshold: Double) -> [(date: Date, rising: Bool)] {
        zip(samples, samples.dropFirst()).compactMap { left, right in
            let startsAbove = left.altitude >= threshold
            guard startsAbove != (right.altitude >= threshold) else { return nil }
            var low = left.date
            var high = right.date
            while high.timeIntervalSince(low) > 1 {
                let middle = low.addingTimeInterval(high.timeIntervalSince(low) / 2)
                if (altitude(middle) >= threshold) == startsAbove { low = middle } else { high = middle }
            }
            return (high, !startsAbove)
        }
    }

    static func duration(in day: DateInterval, crossings: [(date: Date, rising: Bool)],
                         startsAbove: Bool) -> TimeInterval {
        var start: Date? = startsAbove ? day.start : nil
        var duration: TimeInterval = 0
        for crossing in crossings {
            if crossing.rising {
                start = crossing.date
            } else if let intervalStart = start {
                duration += crossing.date.timeIntervalSince(intervalStart)
                start = nil
            }
        }
        if let start { duration += day.end.timeIntervalSince(start) }
        return duration
    }
}

struct SolarDay {
    private static let horizon = -0.833

    enum Twilight: String, CaseIterable {
        case civil = "Civil twilight"
        case nautical = "Nautical twilight"
        case astronomical = "Astronomical twilight"

        var altitude: Double {
            switch self {
            case .civil: -6
            case .nautical: -12
            case .astronomical: SolarPosition.astronomicalTwilight
            }
        }
    }

    enum Light: String, CaseIterable {
        case blue = "Blue hour"
        case golden = "Golden hour"

        var bounds: Range<Double> {
            switch self {
            case .blue: -6 ..< -4
            case .golden: -4 ..< 6
            }
        }
    }

    let day: DateInterval
    let samples: [AltitudeTrack.Sample]
    let sunrise: [Date]
    let sunset: [Date]
    let noon: AltitudeTrack.Sample?
    let twilight: [Twilight: [(date: Date, rising: Bool)]]
    let windows: [Light: [DateInterval]]
    let daylightDuration: TimeInterval
    let daylightChange: TimeInterval?

    static func interval(containing date: Date, in zone: TimeZone) -> DateInterval? {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = zone
        return calendar.dateInterval(of: .day, for: date)
    }

    private static func altitude(at date: Date, location: ForecastLocation) -> Double {
        SolarPosition.altitude(at: date, latitude: location.latitude, longitude: location.longitude)
    }

    static func crossings(in day: DateInterval, location: ForecastLocation) -> [(date: Date, rising: Bool)] {
        AltitudeTrack(day: day) { altitude(at: $0, location: location) }.crossings(at: horizon)
    }

    init(day: DateInterval, location: ForecastLocation) {
        self.day = day
        func altitude(_ date: Date) -> Double {
            Self.altitude(at: date, location: location)
        }
        let track = AltitudeTrack(day: day, altitude: altitude)
        samples = track.samples
        noon = track.samples.lazy.filter { $0.date < day.end }.max { $0.altitude < $1.altitude }
        let crossings = track.crossings(at: Self.horizon)
        sunrise = crossings.filter(\.rising).map(\.date)
        sunset = crossings.filter { !$0.rising }.map(\.date)
        twilight = Dictionary(uniqueKeysWithValues: Twilight.allCases.map { kind in
            (kind, track.crossings(at: kind.altitude).filter { $0.date < day.end })
        })
        let duration = AltitudeTrack.duration(in: day, crossings: crossings,
                                             startsAbove: altitude(day.start) >= Self.horizon)
        daylightDuration = duration
        daylightChange = Self.interval(containing: day.start.addingTimeInterval(-1), in: location.timeZone).map { previous in
            let track = AltitudeTrack(day: previous, altitude: altitude)
            return duration - AltitudeTrack.duration(in: previous, crossings: track.crossings(at: Self.horizon),
                                                    startsAbove: altitude(previous.start) >= Self.horizon)
        }
        var lightWindows: [Light: [DateInterval]] = [:]
        for light in Light.allCases {
            let bounds = light.bounds
            let edges = [day.start] + (track.crossings(at: bounds.lowerBound) + track.crossings(at: bounds.upperBound))
                .map(\.date).sorted() + [day.end]
            lightWindows[light] = zip(edges, edges.dropFirst()).compactMap { start, end in
                let duration = end.timeIntervalSince(start)
                guard duration > 0, bounds.contains(altitude(start.addingTimeInterval(duration / 2))) else {
                    return nil
                }
                return DateInterval(start: start, end: end)
            }
        }
        windows = lightWindows
    }
}

struct SkyHorizonEvent: Sendable {
    let date: Date
    let rising: Bool

    static func next(after reference: Date, rises: [Date], sets: [Date], followingDay: Self?) -> Self? {
        let rise = rises.first { $0 > reference }.map { Self(date: $0, rising: true) }
        let set = sets.first { $0 > reference }.map { Self(date: $0, rising: false) }
        return [rise, set].compactMap { $0 }.min { $0.date < $1.date }
            ?? followingDay.flatMap { $0.date > reference ? $0 : nil }
    }

    static func firstAfterDay(_ day: DateInterval, location: ForecastLocation, isMoon: Bool) -> Self? {
        var start = day.end
        // One solar year includes the seasonal crossing even at a pole.
        for _ in 0..<(isMoon ? 40 : 370) {
            guard !Task.isCancelled,
                  let nextDay = SolarDay.interval(containing: start, in: location.timeZone),
                  nextDay.end > start else { return nil }
            let crossings = isMoon ? LunarDay.crossings(in: nextDay, location: location)
                : SolarDay.crossings(in: nextDay, location: location)
            if let first = crossings.first {
                return Self(date: first.date, rising: first.rising)
            }
            start = nextDay.end
        }
        return nil
    }

    func countdown(from reference: Date, locale: Locale) -> String {
        let seconds = date.timeIntervalSince(reference)
        if seconds >= 86_400 {
            let days = (seconds / 86_400).rounded(.down)
            return Duration.seconds(days * 86_400).formatted(.units(allowed: [.days], width: .abbreviated).locale(locale))
        }
        let minutes = max(1, (seconds / 60).rounded(.down))
        let units: Set<Duration.UnitsFormatStyle.Unit> = minutes >= 60 ? [.hours, .minutes] : [.minutes]
        return Duration.seconds(minutes * 60).formatted(.units(allowed: units, width: .abbreviated).locale(locale))
    }
}

struct SkyDayView: View {
    let location: ForecastLocation
    let date: Date
    var countdownReference: Date? = nil
    @State private var sky: (key: DayKey, solar: SolarDay, lunar: LunarDay)?
    @State private var futureEvents: (key: DayKey, sun: SkyHorizonEvent?, moon: SkyHorizonEvent?)?
    @State private var selectedTime: Date?
    @State private var twilightExpanded = false

    private struct DayKey: Equatable, Sendable {
        let day: DateInterval
        let location: ForecastLocation
    }

    var body: some View {
        let day = SolarDay.interval(containing: date, in: location.timeZone)
        let key = day.map { DayKey(day: $0, location: location) }
        let liveKey = countdownReference.flatMap { reference in
            key.flatMap { $0.day.start <= reference && reference < $0.day.end ? $0 : nil }
        }
        VStack(alignment: .leading, spacing: 8) {
            if let sky, sky.key == key {
                let future = futureEvents.flatMap { $0.key == liveKey ? $0 : nil }
                details(sky.solar, lunar: sky.lunar, selection: $selectedTime, twilightExpanded: $twilightExpanded,
                        reference: liveKey == nil ? nil : countdownReference, futureSun: future?.sun, futureMoon: future?.moon)
            }
        }
        .task(id: key) {
            selectedTime = nil
            sky = key.map { key in
                (key, SolarDay(day: key.day, location: key.location),
                 LunarDay(day: key.day, location: key.location))
            }
        }
        .task(id: liveKey) {
            guard let liveKey else { return }
            let search = Task.detached(priority: .utility) {
                (SkyHorizonEvent.firstAfterDay(liveKey.day, location: liveKey.location, isMoon: false),
                 SkyHorizonEvent.firstAfterDay(liveKey.day, location: liveKey.location, isMoon: true))
            }
            let (sun, moon) = await withTaskCancellationHandler(operation: { await search.value },
                                                                onCancel: { search.cancel() })
            guard !Task.isCancelled else { return }
            futureEvents = (liveKey, sun, moon)
        }
    }

    func details(_ solar: SolarDay, lunar: LunarDay, selection: Binding<Date?> = .constant(nil),
                 twilightExpanded: Binding<Bool> = .constant(false), reference: Date? = nil,
                 futureSun: SkyHorizonEvent? = nil, futureMoon: SkyHorizonEvent? = nil) -> some View {
        let style = Date.FormatStyle(timeZone: location.timeZone).hour().minute()
        return VStack(alignment: .leading, spacing: 8) {
            Label("Sun & moon", systemImage: "sun.horizon").font(.headline)
            SkyAltitudeChart(solar: solar, lunar: lunar, location: location, reference: reference,
                             futureSun: futureSun, futureMoon: futureMoon, selectedTime: selection)
            row("Sunrise", values: solar.sunrise.map { $0.formatted(style) })
            row("Solar noon", values: solar.noon.map { [transitReading($0, style: style)] } ?? [])
            row("Sunset", values: solar.sunset.map { $0.formatted(style) })
            row("Daylight", values: [Duration.seconds(solar.daylightDuration.rounded()).formatted(
                .units(allowed: [.hours, .minutes, .seconds], width: .abbreviated))])
            if let change = solar.daylightChange {
                row("Change from previous day", values: [daylightChange(change)])
            }
            DisclosureGroup("Twilight", isExpanded: twilightExpanded) {
                VStack(alignment: .leading, spacing: 8) {
                    ForEach(SolarDay.Twilight.allCases, id: \.self) { kind in
                        row(kind.rawValue, values: (solar.twilight[kind] ?? []).map { event in
                            let time = event.date.formatted(style)
                            return event.rising ? String(localized: "Dawn \(time)") : String(localized: "Dusk \(time)")
                        })
                    }
                }
                .padding(.top, 5)
            }
            .font(.caption)
            ForEach(SolarDay.Light.allCases, id: \.self) { light in
                row(light.rawValue, values: (solar.windows[light] ?? []).map { window in
                    let end = window.end == solar.day.end ? String(localized: "End of day") : window.end.formatted(style)
                    return "\(window.start.formatted(style))–\(end)"
                })
            }
            row("Moonrise", values: lunar.moonrise.map { $0.formatted(style) })
            row("Moon transit", values: lunar.transits.map { transitReading($0, style: style) })
            row("Moonset", values: lunar.moonset.map { $0.formatted(style) })
            row("Moon above horizon", values: [Duration.seconds(lunar.moonlightDuration.rounded()).formatted(
                .units(allowed: [.hours, .minutes, .seconds], width: .abbreviated))])
            if let phase = PlacesMoon.summary(lunar.phase) {
                row("Moon phase", values: [phase])
            }
        }
    }

    private func transitReading(_ sample: AltitudeTrack.Sample, style: Date.FormatStyle) -> String {
        let degrees = sample.altitude.formatted(.number.precision(.fractionLength(1)))
        return "\(sample.date.formatted(style)) · \(degrees)°"
    }

    private func daylightChange(_ seconds: TimeInterval) -> String {
        let rounded = seconds.rounded()
        guard rounded != 0 else { return String(localized: "Same duration") }
        let amount = Duration.seconds(abs(rounded)).formatted(
            .units(allowed: [.hours, .minutes, .seconds], width: .abbreviated))
        return rounded > 0 ? String(localized: "\(amount) longer") : String(localized: "\(amount) shorter")
    }

    private func row(_ title: String, values: [String]) -> some View {
        HStack(alignment: .firstTextBaseline) {
            Text(LocalizedStringKey(title)).foregroundStyle(.secondary)
            Spacer()
            VStack(alignment: .trailing, spacing: 3) {
                if values.isEmpty { Text("—").accessibilityLabel("No occurrence") }
                ForEach(Array(values.enumerated()), id: \.offset) { _, value in Text(value) }
            }
            .monospacedDigit()
        }
        .font(.caption)
        .accessibilityElement(children: .combine)
    }
}

struct SkyAltitudeReading {
    let date: Date
    let sun: Double
    let moon: Double

    init?(at date: Date, day: DateInterval, location: ForecastLocation) {
        guard day.contains(date) else { return nil }
        self.date = date
        sun = SolarPosition.altitude(at: date, latitude: location.latitude, longitude: location.longitude)
        moon = LunarPosition.at(date, location: location).altitude
    }
}

private struct SkyAltitudeChart: View {
    let solar: SolarDay
    let lunar: LunarDay
    let location: ForecastLocation
    let reference: Date?
    let futureSun: SkyHorizonEvent?
    let futureMoon: SkyHorizonEvent?
    @Binding var selectedTime: Date?
    @Environment(\.locale) private var locale

    var body: some View {
        let style = Date.FormatStyle(timeZone: location.timeZone).hour().minute()
        let reading = selectedTime.flatMap { SkyAltitudeReading(at: $0, day: solar.day, location: location) }
        let altitudes = (solar.samples + lunar.samples).map(\.altitude)
        let lower = min(-15, floor((altitudes.min() ?? 0) / 15) * 15)
        let upper = max(15, ceil((altitudes.max() ?? 0) / 15) * 15)
        return VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 12) {
                Label(legend("Sun", altitude: reading?.sun), systemImage: "sun.max").foregroundStyle(Color.orange)
                Label(legend("Moon", altitude: reading?.moon), systemImage: "moon").foregroundStyle(Color.purple)
                if let reading {
                    Spacer(minLength: 0)
                    Text(reading.date.formatted(style.timeZone(.specificName(.short)))).foregroundStyle(.secondary)
                }
            }
            .font(.caption)
            .monospacedDigit()
            .accessibilityElement(children: .combine)
            Chart {
                RuleMark(y: .value("Horizon", 0))
                    .foregroundStyle(.secondary)
                    .lineStyle(.init(dash: [3, 3]))
                ForEach(solar.samples) { point in
                    LineMark(x: .value("Time", point.date), y: .value("Altitude", point.altitude),
                             series: .value("Body", "Sun"))
                        .foregroundStyle(Color.orange)
                }
                ForEach(lunar.samples) { point in
                    LineMark(x: .value("Time", point.date), y: .value("Altitude", point.altitude),
                             series: .value("Body", "Moon"))
                        .foregroundStyle(Color.purple)
                        .lineStyle(.init(dash: [4, 3]))
                }
                if let reading {
                    RuleMark(x: .value("Selected time", reading.date))
                        .foregroundStyle(.secondary)
                    PointMark(x: .value("Time", reading.date), y: .value("Sun altitude", reading.sun))
                        .foregroundStyle(Color.orange)
                    PointMark(x: .value("Time", reading.date), y: .value("Moon altitude", reading.moon))
                        .foregroundStyle(Color.purple)
                }
            }
            .chartXScale(domain: solar.day.start...solar.day.end)
            .chartYScale(domain: lower...upper)
            .chartXAxis {
                AxisMarks(values: [0.25, 0.5, 0.75].map { solar.day.start.addingTimeInterval(solar.day.duration * $0) }) { value in
                    AxisGridLine()
                    AxisValueLabel {
                        if let date = value.as(Date.self) { Text(date.formatted(style)) }
                    }
                }
            }
            .chartYAxis {
                AxisMarks(position: .leading, values: .automatic(desiredCount: 4)) { value in
                    AxisGridLine()
                    AxisValueLabel {
                        if let degrees = value.as(Double.self) { Text(degrees.formatted(.number.precision(.fractionLength(0))) + "°") }
                    }
                }
            }
            .chartOverlay { proxy in
                GeometryReader { geometry in
                    Color.clear
                        .contentShape(Rectangle())
                        .onContinuousHover { phase in
                            guard case .active(let point) = phase,
                                  let frame = proxy.plotBounds(in: geometry), frame.contains(point),
                                  let date: Date = proxy.value(atX: point.x - frame.minX)
                            else {
                                selectedTime = nil
                                return
                            }
                            let minutes = (date.timeIntervalSince(solar.day.start) / 60).rounded()
                            selectedTime = solar.day.start.addingTimeInterval(min(solar.day.duration, max(0, minutes * 60)))
                        }
                }
                .accessibilityHidden(true)
            }
            .frame(height: 96)
            .accessibilityLabel("Sun and moon altitude during the day")
            if let reference {
                let sun = SkyHorizonEvent.next(after: reference, rises: solar.sunrise, sets: solar.sunset,
                                               followingDay: futureSun)
                let moon = SkyHorizonEvent.next(after: reference, rises: lunar.moonrise, sets: lunar.moonset,
                                                followingDay: futureMoon)
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    eventLabel(sun, from: reference, isMoon: false).frame(maxWidth: .infinity, alignment: .leading)
                    eventLabel(moon, from: reference, isMoon: true).frame(maxWidth: .infinity, alignment: .leading)
                }
                .font(.caption)
                .monospacedDigit()
            }
        }
    }

    private func eventLabel(_ event: SkyHorizonEvent?, from reference: Date, isMoon: Bool) -> some View {
        let symbol = isMoon ? "moon" : "sun.max"
        return Label {
            if let event {
                let amount = event.countdown(from: reference, locale: locale)
                switch (isMoon, event.rising) {
                case (false, true): Text("Sunrise in \(amount)")
                case (false, false): Text("Sunset in \(amount)")
                case (true, true): Text("Moonrise in \(amount)")
                case (true, false): Text("Moonset in \(amount)")
                }
            } else if isMoon {
                Text("Next moon event unavailable")
            } else {
                Text("Next sun event unavailable")
            }
        } icon: {
            Image(systemName: symbol).foregroundStyle(isMoon ? Color.purple : Color.orange)
        }
    }

    private func legend(_ body: String, altitude: Double?) -> String {
        let name = NSLocalizedString(body, comment: "Celestial body in the altitude chart")
        guard let altitude else { return name }
        return "\(name) \(altitude.formatted(.number.precision(.fractionLength(1))))°"
    }
}
