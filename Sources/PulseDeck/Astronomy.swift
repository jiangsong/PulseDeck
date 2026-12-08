import Foundation
import SwiftUI

enum SolarPosition {
    struct Coordinates {
        let latitude: Double
        let longitude: Double
    }

    static let astronomicalTwilight = -18.0
    private static let utc = TimeZone(secondsFromGMT: 0)!

    // NOAA's fractional-year approximation evaluated in UTC with longitude positive east.
    static func subsolarPoint(at date: Date) -> Coordinates {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = utc
        let day = calendar.ordinality(of: .day, in: .year, for: date) ?? 1
        let daysInYear = calendar.range(of: .day, in: .year, for: date)?.count ?? 365
        let minutes = date.timeIntervalSince(calendar.startOfDay(for: date)) / 60
        let angle = 2 * Double.pi / Double(daysInYear) * (Double(day - 1) + (minutes / 60 - 12) / 24)
        let (cosine, sine) = (cos(angle), sin(angle))
        let (cosine2, sine2) = (cos(2 * angle), sin(2 * angle))
        let equation = 229.18 * (0.000075 + 0.001868 * cosine - 0.032077 * sine
                                 - 0.014615 * cosine2 - 0.040849 * sine2)
        let declination = 0.006918 - 0.399912 * cosine + 0.070257 * sine
            - 0.006758 * cosine2 + 0.000907 * sine2 - 0.002697 * cos(3 * angle) + 0.00148 * sin(3 * angle)
        let longitude = ((720 - minutes - equation) / 4).remainder(dividingBy: 360)
        return Coordinates(latitude: declination * 180 / .pi, longitude: longitude)
    }

    static func altitude(at date: Date, latitude: Double, longitude: Double) -> Double {
        let sun = subsolarPoint(at: date)
        let radians = Double.pi / 180
        let latitudeRadians = latitude * radians
        let declination = sun.latitude * radians
        let hourAngle = (longitude - sun.longitude) * radians
        let altitudeSine = sin(latitudeRadians) * sin(declination)
            + cos(latitudeRadians) * cos(declination) * cos(hourAngle)
        return asin(min(1, max(-1, altitudeSine))) / radians
    }
}

struct AstronomyNight: Identifiable {
    struct Darkness {
        let night: DateInterval
        let windows: [DateInterval]

        var duration: TimeInterval { windows.reduce(0) { $0 + $1.duration } }
    }

    let id: Date
    var indices: [Int]

    private static func localCalendar(at location: ForecastLocation) -> Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = location.timeZone
        return calendar
    }

    static func date(containing date: Date, at location: ForecastLocation) -> Date {
        nightDate(containing: date, calendar: localCalendar(at: location))
    }

    private static func nightDate(containing date: Date, calendar: Calendar) -> Date {
        let day = calendar.startOfDay(for: date)
        // Pre-dawn times belong to the night that began on the previous local date.
        if calendar.component(.hour, from: date) < 12,
           let previous = calendar.date(byAdding: .day, value: -1, to: day) {
            return calendar.startOfDay(for: previous)
        }
        return day
    }

    static func darkness(startingOn date: Date, at location: ForecastLocation) -> Darkness? {
        let calendar = localCalendar(at: location)
        guard let noon = calendar.date(bySettingHour: 12, minute: 0, second: 0, of: date),
              let nextNoon = calendar.date(byAdding: .day, value: 1, to: noon) else { return nil }
        let night = DateInterval(start: noon, end: nextNoon)
        func altitude(_ date: Date) -> Double {
            SolarPosition.altitude(at: date, latitude: location.latitude, longitude: location.longitude)
        }
        let track = AltitudeTrack(day: night, altitude: altitude)
        let crossings = track.crossings(at: SolarPosition.astronomicalTwilight)
        let edges = [night.start] + crossings.map(\.date) + [night.end]
        let windows = zip(edges, edges.dropFirst()).compactMap { start, end -> DateInterval? in
            let duration = end.timeIntervalSince(start)
            guard duration > 0, altitude(start.addingTimeInterval(duration / 2)) <= SolarPosition.astronomicalTwilight
            else { return nil }
            return DateInterval(start: start, end: end)
        }
        return Darkness(night: night, windows: windows)
    }

    static func upcoming(in hours: PlacesForecast.Hourly, at location: ForecastLocation,
                         now: Date) -> [Self] {
        upcoming(dates: hours.time.map { Date(timeIntervalSince1970: Double($0)) }, at: location, now: now)
    }

    static func upcoming(dates: [Date], at location: ForecastLocation, now: Date) -> [Self] {
        let calendar = localCalendar(at: location)
        var nights: [Self] = []
        for (index, date) in dates.enumerated() {
            guard date >= now, location.isAstronomicallyDark(at: date) else { continue }
            let day = nightDate(containing: date, calendar: calendar)
            if nights.last?.id != day {
                if nights.count == 3 { break }
                nights.append(Self(id: day, indices: []))
            }
            nights[nights.count - 1].indices.append(index)
        }
        return nights
    }
}

private extension ForecastLocation {
    func isAstronomicallyDark(at date: Date) -> Bool {
        SolarPosition.altitude(at: date, latitude: latitude, longitude: longitude) <= SolarPosition.astronomicalTwilight
    }
}

struct AstronomyDewRisk {
    enum Level: Equatable {
        case low, possible, likely

        var label: String {
            switch self {
            case .low: String(localized: "Low dew risk")
            case .possible: String(localized: "Dew possible")
            case .likely: String(localized: "Dew likely")
            }
        }
    }

    let spread: Double

    var level: Level {
        if spread <= 1 { return .likely }
        if spread <= 2 { return .possible }
        return .low
    }

    init?(temperature: Double?, dewPoint: Double?) {
        guard let temperature, let dewPoint else { return nil }
        let spread = temperature - dewPoint
        guard spread.isFinite else { return nil }
        self.spread = spread
    }

    static func hour(_ hours: PlacesForecast.Hourly, at index: Int) -> Self? {
        Self(temperature: hours.temperature[index], dewPoint: hours.dewPoint?[index])
    }

    static func peak(_ hours: PlacesForecast.Hourly, indices: [Int]) -> Self? {
        indices.compactMap { hour(hours, at: $0) }.min { $0.spread < $1.spread }
    }

    func description(in unit: TemperatureUnit) -> String {
        let difference = unit == .fahrenheit ? spread * 1.8 : spread
        let value = difference.formatted(.number.precision(.fractionLength(0...1))) + " " + unit.symbol
        return String(localized: "\(level.label) · Dew-point spread \(value)")
    }
}

struct AstronomyDarknessView: View {
    let date: Date
    let location: ForecastLocation
    let now: Date
    var optics: AstronomyOptics? = nil
    @State private var result: (request: Request, darkness: AstronomyNight.Darkness)?

    private struct Request: Equatable {
        let date: Date
        let location: ForecastLocation
    }

    var body: some View {
        let request = Request(date: date, location: location)
        VStack(alignment: .leading, spacing: 3) {
            if let result, result.request == request {
                let darkness = result.darkness
                ForEach(darkness.windows, id: \.start) { window in
                    windowLabel(window, night: darkness.night)
                        .monospacedDigit()
                }
                if darkness.windows.isEmpty {
                    Text("No astronomical darkness")
                } else if let duration = durationLabel(darkness.duration) {
                    Text("Dark for \(duration)")
                        .foregroundStyle(.secondary)
                }
                if let stats = optics?.nightStatistics(in: darkness, after: now) {
                    if let seeing = stats.seeing {
                        let (start, end) = windowTimes(seeing.bestWindow)
                        VStack(alignment: .leading, spacing: 3) {
                            Text("Typical seeing \(seeing.typical)")
                            Text("Best seeing \(seeing.best) from \(start) to \(end)")
                                .foregroundStyle(.secondary)
                        }
                        .padding(.top, 5)
                    }
                    if let transparency = stats.transparency {
                        let (start, end) = windowTimes(transparency.bestWindow)
                        VStack(alignment: .leading, spacing: 3) {
                            Text("Typical transparency \(transparency.typical)")
                            Text("Best transparency \(transparency.best) from \(start) to \(end)")
                                .foregroundStyle(.secondary)
                        }
                        .padding(.top, 5)
                    }
                }
            }
        }
        .font(.callout)
        .accessibilityElement(children: .combine)
        .task(id: request) {
            guard let darkness = AstronomyNight.darkness(startingOn: date, at: location),
                  !Task.isCancelled else { return }
            result = (request, darkness)
        }
    }

    private func windowLabel(_ window: DateInterval, night: DateInterval) -> Text {
        if window == night { return Text("Dark throughout the observing night") }
        let (start, end) = windowTimes(window)
        if window.start == night.start { return Text("Dark until \(end)") }
        if window.end == night.end { return Text("Dark from \(start)") }
        return Text("Dark from \(start) to \(end)")
    }

    private func windowTimes(_ window: DateInterval) -> (String, String) {
        var style = Date.FormatStyle(timeZone: location.timeZone).hour().minute()
        let zone = location.timeZone
        if zone.secondsFromGMT(for: window.start) != zone.secondsFromGMT(for: window.end) {
            style = style.timeZone(.localizedGMT(.short))
        }
        return (window.start.formatted(style), window.end.formatted(style))
    }

    private func durationLabel(_ duration: TimeInterval) -> String? {
        if duration < 60 { return String(localized: "Less than 1 minute") }
        let formatter = DateComponentsFormatter()
        formatter.allowedUnits = [.hour, .minute]
        formatter.unitsStyle = .full
        formatter.zeroFormattingBehavior = .dropAll
        return formatter.string(from: duration)
    }
}

struct AstronomyCloudForecast: Sendable {
    struct Reading: Sendable {
        let date: Date
        let cloud: String?
    }

    let hours: [Reading]
    let lastForecastTime: Date
    let interval: TimeInterval

    static func load(_ location: ForecastLocation) async throws -> Self {
        let primary: Self
        do {
            primary = try await loadOpenMeteo(location)
        } catch {
            try Task.checkCancellation()
            return try await loadOptics(location)
        }
        let now = Date.now
        guard primary.hours.contains(where: { now.timeIntervalSince($0.date) < primary.interval }),
              !primary.hasCloud(at: now) else { return primary }
        do {
            let backup = try await loadOptics(location)
            return backup.hasCloud(at: now) ? backup : primary
        } catch {
            try Task.checkCancellation()
            return primary
        }
    }

    private static func loadOptics(_ location: ForecastLocation) async throws -> Self {
        let optics = try await AstronomyOptics.load(location)
        guard let last = optics.readings.last else { throw ForecastError.invalidTimeline }
        let hours = optics.readings.compactMap { reading -> Reading? in
            guard location.isAstronomicallyDark(at: reading.date) else { return nil }
            return Reading(date: reading.date, cloud: reading.cloudDescription)
        }
        return Self(hours: hours, lastForecastTime: last.date, interval: 3 * 3_600)
    }

    private func hasCloud(at now: Date) -> Bool {
        now < lastForecastTime && hours.first { now.timeIntervalSince($0.date) < interval }?.cloud != nil
    }

    private static func loadOpenMeteo(_ location: ForecastLocation) async throws -> Self {
        struct Hourly: Decodable {
            let time: [Int]
            let cloudCover: [Double?]

            enum CodingKeys: String, CodingKey {
                case time
                case cloudCover = "cloud_cover"
            }
        }
        struct Response: Decodable { let hourly: Hourly }
        let data = try await PlacesForecast.fetch(location.astronomyURL())
        let response = try JSONDecoder().decode(Response.self, from: data).hourly
        try ForecastError.check(response.time, counts: [response.cloudCover.count])
        guard let lastTimestamp = response.time.last else { throw ForecastError.invalidTimeline }
        let daylightFiltered = zip(response.time, response.cloudCover).compactMap { timestamp, cloud -> Reading? in
            let date = Date(timeIntervalSince1970: Double(timestamp))
            guard location.isAstronomicallyDark(at: date) else { return nil }
            let description = cloud.flatMap { value in
                (0...100).contains(value) ? (value / 100).formatted(.percent.precision(.fractionLength(0))) : nil
            }
            return Reading(date: date, cloud: description)
        }
        return Self(hours: daylightFiltered, lastForecastTime: Date(timeIntervalSince1970: Double(lastTimestamp)),
                    interval: 3_600)
    }

    func summary(at date: Date) -> String? {
        guard date < lastForecastTime else { return nil }
        guard let next = hours.first(where: { date.timeIntervalSince($0.date) < interval }) else {
            return String(localized: "No dark hours")
        }
        return next.cloud.map { cloud in String(localized: "Cloud \(cloud)") }
    }
}

@MainActor final class AstronomyStatus: ObservableObject {
    @Published private(set) var summary: String?
    private var forecast: AstronomyCloudForecast?
    private var location: ForecastLocation?
    private var nextRefresh = Date.distantPast
    private var validUntil = Date.distantPast
    private var request: Task<Void, Never>?

    func cancelRefresh() {
        request?.cancel()
        request = nil
    }

    func update(now: Date, defaults: UserDefaults, currentPlace: SavedPlace?) {
        let selected = MenuLayout.usesAstronomy(defaults)
            ? PlacesPreferences.selectedForecastPlace(in: defaults, currentPlace: currentPlace)?.forecastLocation : nil
        if selected != location {
            cancelRefresh()
            forecast = nil
            location = selected
            nextRefresh = .distantPast
            validUntil = .distantPast
        }
        if now >= validUntil { forecast = nil }
        updateSummary(now)
        guard let location, request == nil, now >= nextRefresh else { return }

        request = Task { [weak self] in
            do {
                let forecast = try await AstronomyCloudForecast.load(location)
                guard !Task.isCancelled, let self else { return }
                let now = Date.now
                self.forecast = forecast
                self.validUntil = now.addingTimeInterval(45 * 60)
                self.nextRefresh = now.addingTimeInterval(15 * 60)
                self.updateSummary(now)
                self.request = nil
            } catch {
                guard !Task.isCancelled, let self else { return }
                self.nextRefresh = .now.addingTimeInterval(60)
                self.request = nil
            }
        }
    }

    private func updateSummary(_ date: Date) {
        let value = forecast?.summary(at: date)
        if value != summary { summary = value }
    }
}
