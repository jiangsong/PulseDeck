import Foundation
import SwiftUI

enum WeatherMenuValue: String, CaseIterable, Identifiable {
    case current = "Current temperature"
    case high = "Today's high"
    case low = "Today's low"
    case highAndLow = "Today's high and low"

    static let defaultsKey = "PulseDeck.Weather.menuValue"
    var id: Self { self }

    func text(current: PlacesForecast.Current?, today: WeatherMenuReading.Bounds?,
              unit: WeatherTemperatureUnit, decimals: Int) -> String {
        func format(_ temperature: Double?) -> String { unit.text(temperature, decimals: decimals) }
        switch self {
        case .current: return format(current?.temperature)
        case .high: return format(today?.high)
        case .low: return format(today?.low)
        case .highAndLow:
            guard let today, today.high != nil || today.low != nil else { return "—" }
            return format(today.high) + " / " + format(today.low)
        }
    }
}

struct WeatherMenuReading: Sendable {
    struct Bounds: Sendable {
        let high: Double?
        let low: Double?
        let day: DateInterval
    }

    struct DailyTemperatures: Decodable, Sendable {
        let time: [Int]
        let high: [Double?]
        let low: [Double?]

        enum CodingKeys: String, CodingKey {
            case time
            case high = "temperature_2m_max"
            case low = "temperature_2m_min"
        }

        func bounds(at now: Date, in timeZone: TimeZone) -> Bounds? {
            var calendar = Calendar(identifier: .gregorian)
            calendar.timeZone = timeZone
            guard let day = calendar.dateInterval(of: .day, for: now),
                  let index = time.firstIndex(where: { timestamp in
                      let date = Date(timeIntervalSince1970: Double(timestamp))
                      return date >= day.start && date < day.end
                  }), high.indices.contains(index), low.indices.contains(index) else { return nil }
            return Bounds(high: high[index], low: low[index], day: day)
        }
    }

    let current: PlacesForecast.Current
    let today: Bounds?
    var resolvedProvider: WeatherProvider? = nil

    init(current: PlacesForecast.Current, today: Bounds?) {
        self.current = current
        self.today = today
    }

    init(forecast: PlacesForecast, now: Date, timeZone: TimeZone) {
        let daily = DailyTemperatures(time: forecast.daily.time, high: forecast.daily.high, low: forecast.daily.low)
        self.init(current: forecast.current, today: daily.bounds(at: now, in: forecast.dailyTimeZone ?? timeZone))
    }
}

enum WeatherRefreshInterval: String, CaseIterable, Identifiable {
    case quarterHourly, hourly, off

    static let defaultsKey = "PulseDeck.Weather.refreshInterval"
    static let standard = Self.quarterHourly

    var id: Self { self }

    var label: String {
        switch self {
        case .quarterHourly: return "Every 15 minutes"
        case .hourly: return "Every hour"
        case .off: return "Off"
        }
    }

    var seconds: TimeInterval? {
        switch self {
        case .quarterHourly: return 15 * 60
        case .hourly: return 60 * 60
        case .off: return nil
        }
    }

    static func selection(in defaults: UserDefaults) -> Self {
        defaults.string(forKey: defaultsKey).flatMap(Self.init(rawValue:)) ?? standard
    }
}

enum WeatherMenuSource: Equatable {
    case shared(WeatherProvider)
    case accuWeather

    static func selection(in defaults: UserDefaults) -> Self {
        let provider = WeatherProvider.selection(in: defaults)
        if defaults.bool(forKey: AccuWeather.menuEnabledKey) || provider == .accuWeather { return .accuWeather }
        return .shared(provider)
    }
}

@MainActor final class WeatherStatus: ObservableObject {
    @Published private var reading: WeatherMenuReading?
    var usesAccuWeather: Bool { source == .accuWeather && reading != nil }
    var usesWillyWeather: Bool {
        reading?.resolvedProvider == .willyWeather || (source == .shared(.willyWeather) && reading != nil)
    }
    var usesChinaWeather: Bool {
        reading?.resolvedProvider == .chinaWeather || (source == .shared(.chinaWeather) && reading != nil)
    }
    var hasAttribution: Bool { usesAccuWeather || usesWillyWeather || usesChinaWeather }
    var current: PlacesForecast.Current? { reading?.current }
    var today: WeatherMenuReading.Bounds? {
        guard let today = reading?.today, Date.now < today.day.end else { return nil }
        return today
    }
    private var location: ForecastLocation?
    private var source = WeatherMenuSource.shared(.automatic)
    private var interval = WeatherRefreshInterval.standard
    private var nextRefresh = Date.distantPast
    private var validUntil = Date.distantPast
    private var request: Task<Void, Never>?
    private let loadReading: @MainActor (ForecastLocation, WeatherMenuSource, Date) async throws -> WeatherMenuReading

    init(loadReading: @escaping @MainActor (ForecastLocation, WeatherMenuSource, Date) async throws -> WeatherMenuReading = {
        location, source, now in
        switch source {
        case .shared(let provider):
            return try await provider.menuWeather(at: location, now: now)
        case .accuWeather:
            return try await WeatherProvider.accuWeather.menuWeather(at: location, now: now)
        }
    }) {
        self.loadReading = loadReading
    }

    convenience init(loadCurrent: @escaping (ForecastLocation, WeatherProvider) async throws -> PlacesForecast.Current) {
        self.init(loadReading: { location, source, _ in
            guard case .shared(let provider) = source else { throw AccuWeather.Failure.unavailable }
            return .init(current: try await loadCurrent(location, provider), today: nil)
        })
    }

    convenience init(loadCurrent: @escaping (ForecastLocation) async throws -> PlacesForecast.Current) {
        self.init(loadCurrent: { location, _ in try await loadCurrent(location) })
    }

    func cancelRefresh() {
        request?.cancel()
        request = nil
    }

    func update(now: Date, defaults: UserDefaults = .standard, currentPlace: SavedPlace? = nil) {
        let selectedInterval = WeatherRefreshInterval.selection(in: defaults)
        let selectedSource = WeatherMenuSource.selection(in: defaults)
        let selectedLocation: ForecastLocation?
        if selectedInterval != .off, MenuLayout.usesWeather(defaults) {
            selectedLocation = PlacesPreferences.selectedForecastPlace(in: defaults, currentPlace: currentPlace)?.forecastLocation
        } else {
            selectedLocation = nil
        }

        if selectedLocation != location || selectedSource != source {
            cancelRefresh()
            location = selectedLocation
            source = selectedSource
            if reading != nil { reading = nil }
            validUntil = .distantPast
            nextRefresh = .distantPast
        }
        if selectedInterval != interval {
            cancelRefresh()
            interval = selectedInterval
            nextRefresh = .distantPast
        }
        if reading != nil, now >= validUntil { reading = nil }
        guard let location, let seconds = interval.seconds, request == nil, now >= nextRefresh else { return }

        request = Task { [weak self, loadReading, source] in
            do {
                let conditions = try await loadReading(location, source, now)
                guard !Task.isCancelled, let self else { return }
                self.reading = conditions
                let completedAt = Date.now
                self.validUntil = completedAt.addingTimeInterval(3 * seconds)
                let next = completedAt.addingTimeInterval(seconds)
                self.nextRefresh = min(next, conditions.today?.day.end ?? next)
                self.request = nil
            } catch {
                guard !Task.isCancelled, let self else { return }
                self.nextRefresh = .now.addingTimeInterval(60)
                self.request = nil
            }
        }
    }
}
