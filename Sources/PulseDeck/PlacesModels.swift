import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

struct SavedPlace: Codable, Identifiable, Sendable {
    let id: UUID
    var name: String
    var timeZoneID: String
    var latitude: Double?
    var longitude: Double?
    var countryCode: String? = nil

    var timeZone: TimeZone { TimeZone(identifier: timeZoneID) ?? .gmt }

    var countryFlag: String? {
        forecastRegion.map { code in
            String(String.UnicodeScalarView(code.unicodeScalars.compactMap {
                UnicodeScalar($0.value + 0x1F1E6 - 65)
            }))
        }
    }

    private var forecastRegion: String? {
        let code = countryCode?.uppercased()
        return code.flatMap { Self.regions.contains($0) ? $0 : nil } ?? Self.zoneRegions[timeZoneID]
    }

    private static let regions = Set(Locale.Region.isoRegions.map(\.identifier).filter {
        $0.utf8.count == 2 && $0.utf8.allSatisfy { (65...90).contains($0) }
    })

    private static let zoneRegions: [String: String] = {
        // zone.tab lists country-specific identifiers, including links with their own regions.
        guard let table = try? String(contentsOfFile: "/usr/share/zoneinfo/zone.tab", encoding: .utf8) else {
            return [:]
        }
        var codes: [String: Set<String>] = [:]
        for line in table.split(whereSeparator: \.isNewline) where !line.hasPrefix("#") {
            let columns = line.split(separator: "\t")
            guard columns.count >= 3, regions.contains(String(columns[0])) else { continue }
            codes[String(columns[2]), default: []].insert(String(columns[0]))
        }
        return codes.compactMapValues { $0.count == 1 ? $0.first : nil }
    }()

    var forecastLocation: ForecastLocation? {
        guard let latitude, let longitude,
              (-90...90).contains(latitude), (-180...180).contains(longitude) else { return nil }
        return ForecastLocation(latitude: latitude, longitude: longitude, timeZoneID: timeZone.identifier,
                                countryCode: forecastRegion)
    }

    static let examples = [
        SavedPlace(id: UUID(uuid: (0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 1)),
                   name: "New York", timeZoneID: "America/New_York", latitude: 40.713, longitude: -74.006, countryCode: "US"),
        SavedPlace(id: UUID(uuid: (0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 2)),
                   name: "Lisbon", timeZoneID: "Europe/Lisbon", latitude: 38.723, longitude: -9.139, countryCode: "PT"),
        SavedPlace(id: UUID(uuid: (0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 3)),
                   name: "Tokyo", timeZoneID: "Asia/Tokyo", latitude: 35.676, longitude: 139.650, countryCode: "JP")
    ]
}

enum PlacesPreferences {
    static let placesKey = "PulseDeck.Places.v1"
    static let selectionKey = "PulseDeck.Places.selection.v1"
    static let currentLocationID = "current-location"

    static func usesCurrentLocation(_ defaults: UserDefaults = .standard) -> Bool {
        defaults.string(forKey: selectionKey) == currentLocationID
    }

    static func places(from stored: Data) -> [SavedPlace] {
        (try? JSONDecoder().decode([SavedPlace].self, from: stored)) ?? SavedPlace.examples
    }

    static func selectedPlace(in places: [SavedPlace], id: String) -> SavedPlace? {
        places.first { $0.id.uuidString == id } ?? places.first
    }

    static func selectedForecastPlace(in defaults: UserDefaults, currentPlace: SavedPlace?) -> SavedPlace? {
        if usesCurrentLocation(defaults) { return currentPlace }
        let saved = places(from: defaults.data(forKey: placesKey) ?? Data())
        return selectedPlace(in: saved, id: defaults.string(forKey: selectionKey) ?? "")
    }
}

enum TemperatureUnit: String, CaseIterable, Identifiable {
    case celsius, fahrenheit, kelvin

    var id: Self { self }
    var symbol: String {
        switch self {
        case .celsius: "°C"
        case .fahrenheit: "°F"
        case .kelvin: "K"
        }
    }

    var label: String {
        switch self {
        case .celsius: "Celsius (°C)"
        case .fahrenheit: "Fahrenheit (°F)"
        case .kelvin: "Kelvin (K)"
        }
    }

    var alternate: Self { self == .celsius ? .fahrenheit : .celsius }

    func value(_ celsius: Double?) -> Double? {
        guard let celsius, celsius.isFinite else { return nil }
        let converted: Double
        switch self {
        case .celsius: converted = celsius
        case .fahrenheit: converted = celsius * 1.8 + 32
        case .kelvin: converted = celsius + 273.15
        }
        return converted.isFinite ? converted : nil
    }

    func celsiusValue(_ value: Double) -> Double? {
        guard value.isFinite else { return nil }
        if self == .celsius { return value }
        // Convert the entered decimal before comparing against a strict Celsius threshold.
        guard let decimal = Decimal(string: String(value), locale: Locale(identifier: "en_US_POSIX")) else { return nil }
        let converted: Decimal
        switch self {
        case .celsius: converted = decimal
        case .fahrenheit: converted = (decimal - 32) * 5 / 9
        case .kelvin: converted = decimal - (Decimal(27315) / 100)
        }
        return Double(NSDecimalNumber(decimal: converted).stringValue)
    }

    func text(_ celsius: Double?, decimals: Int = 0) -> String {
        guard let value = value(celsius) else { return "—" }
        return value.formatted(.number.precision(.fractionLength(decimals))) + " " + symbol
    }
}

typealias WeatherTemperatureUnit = TemperatureUnit

extension TemperatureUnit {
    static let defaultsKey = "PulseDeck.Weather.temperatureUnit"

    init(defaults: UserDefaults) {
        self = defaults.string(forKey: Self.defaultsKey).flatMap(Self.init(rawValue:)) ?? .celsius
    }
}

struct ForecastLocation: Hashable, Sendable {
    let latitude: Double
    let longitude: Double
    let timeZoneID: String
    var countryCode: String? = nil

    var timeZone: TimeZone { TimeZone(identifier: timeZoneID) ?? .gmt }

    private var endpoint: URLComponents {
        var url = URLComponents()
        url.scheme = "https"
        url.host = "api.open-meteo.com"
        url.path = "/v1/forecast"
        url.queryItems = [
            .init(name: "latitude", value: String(latitude)),
            .init(name: "longitude", value: String(longitude)),
            .init(name: "timezone", value: timeZoneID),
            .init(name: "timeformat", value: "unixtime")
        ]
        return url
    }

    func astronomyURL() throws -> URL {
        var url = endpoint
        url.queryItems?.append(contentsOf: [
            .init(name: "forecast_days", value: "3"),
            .init(name: "hourly", value: "cloud_cover")
        ])
        guard let request = url.url else { throw URLError(.badURL) }
        return request
    }

    func requestURL(currentOnly: Bool = false, astronomy: Bool = false) throws -> URL {
        var url = endpoint
        var current = "temperature_2m,apparent_temperature,weather_code,relative_humidity_2m,wind_speed_10m,is_day"
        if !currentOnly {
            current += ",wind_direction_10m,dew_point_2m,pressure_msl,visibility,uv_index"
        }
        url.queryItems?.append(contentsOf: [
            .init(name: "temperature_unit", value: "celsius"),
            .init(name: "wind_speed_unit", value: "kmh"),
            .init(name: "current", value: current)
        ])
        if currentOnly {
            url.queryItems?.append(contentsOf: [
                .init(name: "forecast_days", value: "1"),
                .init(name: "daily", value: "temperature_2m_max,temperature_2m_min")
            ])
        } else {
            url.queryItems?.append(contentsOf: [
                .init(name: "forecast_days", value: "7"),
                .init(name: "precipitation_unit", value: "mm"),
                .init(name: "hourly", value: "temperature_2m,weather_code,precipitation_probability,precipitation,snowfall,cloud_cover,visibility,is_day,wind_speed_10m,wind_direction_10m,relative_humidity_2m,dew_point_2m,pressure_msl,uv_index"),
                .init(name: "daily", value: "temperature_2m_max,temperature_2m_min,weather_code,precipitation_probability_max,precipitation_sum,snowfall_sum,sunrise,sunset,daylight_duration,moonrise,moonset,moon_phase,wind_speed_10m_max,wind_direction_10m_dominant,uv_index_max")
            ])
            if astronomy { url.queryItems?.append(.init(name: "past_days", value: "1")) }
        }
        guard let request = url.url else { throw URLError(.badURL) }
        return request
    }
}

struct PlacesForecast: Decodable, Sendable {
    struct SourceAttribution: Sendable {
        let legalURL: URL
        let lightMarkURL: URL
        let darkMarkURL: URL
    }

    let current: Current
    let hourly: Hourly
    let daily: Daily
    let utcOffsetSeconds: Int
    var sourceAttribution: SourceAttribution? = nil
    var dailyTimeZone: TimeZone? = nil
    var resolvedProvider: WeatherProvider? = nil

    enum CodingKeys: String, CodingKey {
        case current, hourly, daily
        case utcOffsetSeconds = "utc_offset_seconds"
    }

    static func load(_ location: ForecastLocation) async throws -> Self {
        try await load(location, astronomy: false)
    }

    static func load(_ location: ForecastLocation, astronomy: Bool) async throws -> Self {
        try decode(await fetch(location.requestURL(astronomy: astronomy)))
    }

    static func loadMenuWeather(_ location: ForecastLocation, now: Date) async throws -> WeatherMenuReading {
        struct Response: Decodable {
            let current: Current
            let daily: WeatherMenuReading.DailyTemperatures?
        }
        let data = try await fetch(location.requestURL(currentOnly: true))
        let response = try JSONDecoder().decode(Response.self, from: data)
        return WeatherMenuReading(current: response.current,
                                  today: response.daily?.bounds(at: now, in: location.timeZone))
    }

    static func fetch(_ url: URL, provider: WeatherProvider = .openMeteo) async throws -> Data {
        let request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 18)
        let (data, response) = try await URLSession.shared.data(for: request)
        guard let http = response as? HTTPURLResponse else { throw URLError(.badServerResponse) }
        guard (200..<300).contains(http.statusCode) else {
            throw ForecastError.httpStatus(provider, http.statusCode)
        }
        return data
    }

    static func decode(_ data: Data) throws -> Self {
        let forecast = try JSONDecoder().decode(Self.self, from: data)
        try forecast.hourly.validate()
        try forecast.daily.validate()
        return forecast
    }

    struct Current: Decodable, Sendable {
        let time: Int
        let temperature: Double?
        let feelsLike: Double?
        let code: Int?
        let humidity: Double?
        let wind: Double?
        let windDirection: Double?
        let dewPoint: Double?
        let pressure: Double?
        let visibility: Double?
        let uvIndex: Double?
        let isDay: Int?
        var providerLabel: WeatherLabel? = nil

        var label: WeatherLabel { providerLabel ?? WeatherLabel(code: code, isDay: isDay) }
        var hasCondition: Bool { providerLabel != nil || code != nil }

        enum CodingKeys: String, CodingKey {
            case time
            case temperature = "temperature_2m"
            case feelsLike = "apparent_temperature"
            case code = "weather_code"
            case humidity = "relative_humidity_2m"
            case wind = "wind_speed_10m"
            case windDirection = "wind_direction_10m"
            case dewPoint = "dew_point_2m"
            case pressure = "pressure_msl"
            case visibility
            case uvIndex = "uv_index"
            case isDay = "is_day"
        }
    }

    struct Hourly: Decodable, Sendable {
        let time: [Int]
        let temperature: [Double?]
        let code: [Int?]
        let precipitation: [Double?]
        let cloudCover: [Double?]
        let visibility: [Double?]
        let isDay: [Int?]
        let wind: [Double?]?
        let windDirection: [Double?]?
        let humidity: [Double?]?
        let dewPoint: [Double?]?
        let pressure: [Double?]?
        let uvIndex: [Double?]?
        var precipitationMillimeters: [Double?]? = nil
        var snowfallCentimeters: [Double?]? = nil
        var providerLabels: [WeatherLabel]? = nil
        var windSpeedRanges: [WeatherWindRange?]? = nil

        func label(at index: Int) -> WeatherLabel {
            providerLabels?[index] ?? WeatherLabel(code: code[index], isDay: isDay[index])
        }

        enum CodingKeys: String, CodingKey {
            case time, visibility
            case temperature = "temperature_2m"
            case code = "weather_code"
            case precipitation = "precipitation_probability"
            case precipitationMillimeters = "precipitation"
            case snowfallCentimeters = "snowfall"
            case cloudCover = "cloud_cover"
            case wind = "wind_speed_10m"
            case windDirection = "wind_direction_10m"
            case humidity = "relative_humidity_2m"
            case dewPoint = "dew_point_2m"
            case pressure = "pressure_msl"
            case uvIndex = "uv_index"
            case isDay = "is_day"
        }

        func validate() throws {
            try ForecastError.check(time, counts: [
                temperature.count, code.count, precipitation.count, cloudCover.count,
                visibility.count, isDay.count
            ] + [wind, windDirection, humidity, dewPoint, pressure, uvIndex,
                 precipitationMillimeters, snowfallCentimeters].compactMap { $0?.count }
                + [providerLabels?.count, windSpeedRanges?.count].compactMap { $0 })
        }

        func upcoming(from date: Date) -> [Int] {
            time.indices.filter { Double(time[$0]) >= date.timeIntervalSince1970 }
        }
    }

    struct Daily: Decodable, Sendable {
        let time: [Int]
        let high: [Double?]
        let low: [Double?]
        let code: [Int?]
        let precipitation: [Double?]
        let sunrise: [Int?]
        let sunset: [Int?]
        let daylight: [Double?]
        let moonrise: [Int?]
        let moonset: [Int?]
        let moonPhase: [Double?]
        let windMax: [Double?]?
        let windDirection: [Double?]?
        let uvMax: [Double?]?
        var precipitationMillimeters: [Double?]? = nil
        var snowfallCentimeters: [Double?]? = nil
        var providerLabels: [WeatherLabel]? = nil
        var rainfallAmounts: [RainfallAmount?]? = nil
        var forecastSummaries: [String?]? = nil
        var forecastConditions: [String?]? = nil

        func label(at index: Int) -> WeatherLabel {
            providerLabels?[index] ?? WeatherLabel(code: code[index])
        }

        func hasCondition(at index: Int) -> Bool { providerLabels != nil || code[index] != nil }

        func forecastText(at index: Int, mode: DailyForecastText) -> String? {
            guard mode != .off else { return nil }
            if mode == .long, let summary = forecastSummaries?[index] { return summary }
            if let condition = forecastConditions?[index] { return condition }
            let condition = label(at: index)
            return condition.name == WeatherLabel(code: nil).name ? nil : condition.localizedName
        }

        enum CodingKeys: String, CodingKey {
            case time, sunrise, sunset, moonrise, moonset
            case high = "temperature_2m_max"
            case low = "temperature_2m_min"
            case code = "weather_code"
            case precipitation = "precipitation_probability_max"
            case precipitationMillimeters = "precipitation_sum"
            case snowfallCentimeters = "snowfall_sum"
            case daylight = "daylight_duration"
            case moonPhase = "moon_phase"
            case windMax = "wind_speed_10m_max"
            case windDirection = "wind_direction_10m_dominant"
            case uvMax = "uv_index_max"
        }

        func validate() throws {
            try ForecastError.check(time, counts: [
                high.count, low.count, code.count, precipitation.count, sunrise.count,
                sunset.count, daylight.count, moonrise.count, moonset.count, moonPhase.count
            ] + [windMax, windDirection, uvMax, precipitationMillimeters, snowfallCentimeters].compactMap { $0?.count }
                + [providerLabels?.count, rainfallAmounts?.count, forecastSummaries?.count,
                   forecastConditions?.count].compactMap { $0 })
        }
    }
}

enum DailyForecastText: String, CaseIterable, Identifiable {
    case long, short, off

    static let defaultsKey = "PulseDeck.Weather.dailyForecastText"
    var id: Self { self }

    var label: String {
        switch self {
        case .long: "Full forecast text"
        case .short: "Brief conditions"
        case .off: "Hide forecast text"
        }
    }

    static func cleaned(_ text: String?) -> String? {
        guard let text = text?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty else { return nil }
        return text
    }
}

extension PlacesForecast.Current {
    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        time = try values.decode(Int.self, forKey: .time)
        temperature = try values.decode(Double?.self, forKey: .temperature)
        feelsLike = try values.decode(Double?.self, forKey: .feelsLike)
        code = try values.decode(Int?.self, forKey: .code)
        humidity = try values.decode(Double?.self, forKey: .humidity)
        wind = try values.decode(Double?.self, forKey: .wind)
        windDirection = try values.decodeIfPresent(Double.self, forKey: .windDirection)
        dewPoint = try values.decodeIfPresent(Double.self, forKey: .dewPoint)
        pressure = try values.decodeIfPresent(Double.self, forKey: .pressure)
        visibility = try values.decodeIfPresent(Double.self, forKey: .visibility)
        uvIndex = try values.decodeIfPresent(Double.self, forKey: .uvIndex)
        isDay = try values.decode(Int?.self, forKey: .isDay)
    }
}

enum ForecastError: LocalizedError {
    case httpStatus(WeatherProvider, Int)
    case invalidTimeline

    var errorDescription: String? {
        switch self {
        case .httpStatus(let provider, let status):
            let source = NSLocalizedString(provider.label, comment: "Weather provider")
            return String(localized: "\(source) returned HTTP \(status).")
        case .invalidTimeline: return String(localized: "The forecast contained incomplete time series.")
        }
    }

    static func check(_ times: [Int], counts: [Int]) throws {
        guard !times.isEmpty, counts.allSatisfy({ $0 == times.count }),
              zip(times, times.dropFirst()).allSatisfy({ $0.0 < $0.1 }) else {
            throw Self.invalidTimeline
        }
    }
}

enum PlacesMoon {
    static func summary(_ phase: Double?) -> String? {
        guard let phase, (0...1).contains(phase) else { return nil }
        let names = ["New moon", "Waxing crescent", "First quarter", "Waxing gibbous",
                     "Full moon", "Waning gibbous", "Last quarter", "Waning crescent"]
        let index = Int((phase * 8).rounded()) % names.count
        let illumination = (1 - cos(2 * .pi * phase)) / 2
        let phaseName = NSLocalizedString(names[index], comment: "Phase of the Moon")
        let percent = illumination.formatted(.percent.precision(.fractionLength(0)))
        return String(localized: "\(phaseName) · \(percent) illuminated")
    }
}

enum PlacesSky {
    static func outlook(cloud: Double?, visibility: Double?, precipitation: Double?) -> String {
        guard let cloud, let visibility, let precipitation else { return String(localized: "Limited forecast data") }
        if cloud >= 65 || visibility < 5_000 || precipitation >= 50 { return String(localized: "Poor") }
        if cloud <= 25 && visibility >= 15_000 && precipitation <= 20 { return String(localized: "Promising") }
        return String(localized: "Mixed")
    }
}

struct WeatherLabel: Sendable {
    let name: String
    let symbol: String
    private let isStandardCondition: Bool

    var localizedName: String {
        isStandardCondition ? NSLocalizedString(name, comment: "Standard weather condition") : name
    }

    init(name: String, symbol: String) {
        self.name = name
        self.symbol = symbol
        isStandardCondition = false
    }

    init(code: Int?, isDay: Int? = nil) {
        isStandardCondition = true
        switch code {
        case 0: (name, symbol) = ("Clear", isDay == 0 ? "moon.stars" : "sun.max")
        case 1: (name, symbol) = ("Mostly clear", isDay == 0 ? "cloud.moon" : "cloud.sun")
        case 2: (name, symbol) = ("Partly cloudy", isDay == 0 ? "cloud.moon" : "cloud.sun")
        case 3: (name, symbol) = ("Overcast", "cloud")
        case 45, 48: (name, symbol) = ("Fog", "cloud.fog")
        case 51, 53, 55: (name, symbol) = ("Drizzle", "cloud.drizzle")
        case 56, 57, 66, 67: (name, symbol) = ("Freezing precipitation", "cloud.sleet")
        case 61, 63, 65: (name, symbol) = ("Rain", "cloud.rain")
        case 71, 73, 75, 77, 85, 86: (name, symbol) = ("Snow", "cloud.snow")
        case 80, 81, 82: (name, symbol) = ("Showers", "cloud.heavyrain")
        case 95, 96, 99: (name, symbol) = ("Thunderstorms", "cloud.bolt.rain")
        default: (name, symbol) = ("Conditions unavailable", "questionmark.circle")
        }
    }
}
