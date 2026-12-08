import Foundation
import NotificationDelivery
import Security

enum AccuWeather {
    static let panelEnabledKey = "PulseDeck.Weather.accuWeatherPanel"
    static let menuEnabledKey = "PulseDeck.Weather.accuWeatherMenu"
    static let attributionURL = WeatherAlertLink.accuWeather
    static var logoURL: URL? {
        Bundle.main.url(forResource: "Logo", withExtension: "png", subdirectory: "AccuWeather")
    }

    enum Failure: LocalizedError {
        case keyRequired, invalidKey, keychain, accessDenied, quota, unavailable, missingLogo

        var errorDescription: String? {
            switch self {
            case .keyRequired: String(localized: "Enter your AccuWeather API key in PulseDeck Settings.")
            case .invalidKey: String(localized: "Enter a valid AccuWeather API key.")
            case .keychain: String(localized: "PulseDeck could not access the AccuWeather API key in your Keychain.")
            case .accessDenied: String(localized: "AccuWeather rejected the request. Check your API key and subscription.")
            case .quota: String(localized: "AccuWeather's request limit was reached. Try again later.")
            case .unavailable: String(localized: "AccuWeather data is currently unavailable.")
            case .missingLogo: String(localized: "The AccuWeather logo is missing from this installation.")
            }
        }
    }

    private static let keychainItem: [String: String] = [
        kSecClass as String: kSecClassGenericPassword as String,
        kSecAttrService as String: "local.pulsedeck.monitor.accuweather",
        kSecAttrAccount as String: "Weather API"
    ]

    private static func checkedKey(_ key: String) throws -> String {
        let key = key.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !key.isEmpty, key.utf8.allSatisfy({ (33...126).contains($0) }) else { throw Failure.invalidKey }
        return key
    }

    static func saveKey(_ key: String) throws {
        let data = Data(try checkedKey(key).utf8)
        var attributes: [String: Any] = keychainItem
        attributes[kSecValueData as String] = data
        let status = SecItemAdd(attributes as CFDictionary, nil)
        if status == errSecDuplicateItem {
            let update = [kSecValueData as String: data]
            guard SecItemUpdate(keychainItem as CFDictionary, update as CFDictionary) == errSecSuccess else {
                throw Failure.keychain
            }
        } else if status != errSecSuccess {
            throw Failure.keychain
        }
    }

    static func removeKey() throws {
        let status = SecItemDelete(keychainItem as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else { throw Failure.keychain }
    }

    private static func loadKey() throws -> String {
        var query: [String: Any] = keychainItem
        query[kSecReturnData as String] = true
        var result: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        if status == errSecItemNotFound { throw Failure.keyRequired }
        guard status == errSecSuccess, let data = result as? Data,
              let key = String(data: data, encoding: .utf8) else { throw Failure.keychain }
        return key
    }

    private final class NoRedirects: NSObject, URLSessionTaskDelegate {
        func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                        newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
            completionHandler(nil)
        }
    }

    private static let session = URLSession(configuration: .ephemeral, delegate: NoRedirects(), delegateQueue: nil)
    private static let forecastQuery = [URLQueryItem(name: "details", value: "true"),
                                        URLQueryItem(name: "metric", value: "true")]

    static func load(_ location: ForecastLocation, key: String? = nil,
                     session: URLSession? = nil) async throws -> PlacesForecast {
        let key = try checkedKey(key ?? loadKey())
        let session = session ?? Self.session
        let (locationKey, zone) = try await resolve(location, key: key, session: session)
        let decoder = makeDecoder()
        async let currentData = request("/currentconditions/v1/\(locationKey)", query: [forecastQuery[0]],
                                        key: key, session: session)
        async let hourlyData = request("/forecasts/v1/hourly/12hour/\(locationKey)", query: forecastQuery,
                                       key: key, session: session)
        async let dailyData = request("/forecasts/v1/daily/5day/\(locationKey)", query: forecastQuery,
                                      key: key, session: session)
        let (conditions, hours, days) = try await (currentData, hourlyData, dailyData)
        guard let current = try decoder.decode([Conditions].self, from: conditions).first?.reading else {
            throw Failure.unavailable
        }
        let hourly = makeHourly(try decoder.decode([Hour].self, from: hours))
        let daily = makeDaily(try decoder.decode(DailyResponse.self, from: days).dailyForecasts)
        try hourly.validate()
        try daily.validate()
        return .init(current: current, hourly: hourly, daily: daily,
                     utcOffsetSeconds: zone.secondsFromGMT(for: Date(timeIntervalSince1970: Double(current.time))),
                     dailyTimeZone: zone)
    }

    static func menuWeather(_ location: ForecastLocation, now: Date, key: String? = nil,
                            session: URLSession? = nil) async throws -> WeatherMenuReading {
        let key = try checkedKey(key ?? loadKey())
        let session = session ?? Self.session
        let (locationKey, zone) = try await resolve(location, key: key, session: session)
        async let currentData = request("/currentconditions/v1/\(locationKey)", query: [forecastQuery[0]],
                                        key: key, session: session)
        async let dailyData = request("/forecasts/v1/daily/5day/\(locationKey)", query: forecastQuery,
                                      key: key, session: session)
        let decoder = makeDecoder()
        guard let current = try decoder.decode([Conditions].self, from: await currentData).first?.reading else {
            throw Failure.unavailable
        }
        // A failed daily endpoint should not hide a usable current observation.
        let days = try? decoder.decode(DailyResponse.self, from: await dailyData).dailyForecasts
        try Task.checkCancellation()
        let today = days.map { forecasts in
            WeatherMenuReading.DailyTemperatures(time: forecasts.map(\.epochDate),
                                                  high: forecasts.map { $0.temperature?.maximum?.celsius },
                                                  low: forecasts.map { $0.temperature?.minimum?.celsius })
        }?.bounds(at: now, in: zone)
        return .init(current: current, today: today)
    }

    static func alertForecast(_ location: ForecastLocation, key: String? = nil,
                              session: URLSession? = nil) async throws -> WeatherAlertForecast {
        let key = try checkedKey(key ?? loadKey())
        let session = session ?? Self.session
        let (locationKey, zone) = try await resolve(location, key: key, session: session)
        async let currentData = request("/currentconditions/v1/\(locationKey)", query: [forecastQuery[0]],
                                        key: key, session: session)
        async let dailyData = request("/forecasts/v1/daily/5day/\(locationKey)", query: forecastQuery,
                                      key: key, session: session)
        let decoder = makeDecoder()
        let current = try? decoder.decode([Conditions].self, from: await currentData).first?.reading
        let days = try? decoder.decode(DailyResponse.self, from: await dailyData).dailyForecasts
        try Task.checkCancellation()
        let daily = days.map(makeDaily)
        let validDaily = daily.flatMap { forecast in
            (try? forecast.validate()).map { forecast }
        }
        guard current != nil || validDaily != nil else { throw Failure.unavailable }
        return .init(current: current, daily: validDaily, timeZone: zone)
    }

    private static func resolve(_ location: ForecastLocation, key: String,
                                session: URLSession) async throws -> (String, TimeZone) {
        let query = [URLQueryItem(name: "q", value: "\(location.latitude),\(location.longitude)")]
        let data = try await request("/locations/v1/geoposition/search", query: query, key: key, session: session)
        let decoder = makeDecoder()
        let resolved: Location?
        if let locations = try? decoder.decode([Location].self, from: data) {
            resolved = locations.first
        } else {
            resolved = try? decoder.decode(Location.self, from: data)
        }
        guard let resolved, !resolved.key.isEmpty, resolved.key.utf8.allSatisfy({
            (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0) || $0 == 45 || $0 == 95
        }) else { throw Failure.unavailable }
        let zone = resolved.timeZone.flatMap { TimeZone(identifier: $0.name) } ?? location.timeZone
        return (resolved.key, zone)
    }

    private static func request(_ path: String, query: [URLQueryItem], key: String,
                                session: URLSession) async throws -> Data {
        var address = URLComponents()
        address.scheme = "https"
        address.host = "dataservice.accuweather.com"
        address.path = path
        address.queryItems = query
        guard let url = address.url else { throw Failure.unavailable }
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 18)
        request.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
        let (data, response) = try await session.data(for: request)
        switch (response as? HTTPURLResponse)?.statusCode {
        case 200: return data
        case 401, 403: throw Failure.accessDenied
        case 429: throw Failure.quota
        default: throw Failure.unavailable
        }
    }

    private static func makeHourly(_ hours: [Hour]) -> PlacesForecast.Hourly {
        .init(time: hours.map(\.epochDateTime), temperature: hours.map { $0.temperature?.celsius },
              code: hours.map { code($0.weatherIcon) }, precipitation: hours.map(\.precipitationProbability),
              cloudCover: hours.map(\.cloudCover), visibility: hours.map { $0.visibility?.meters },
              isDay: hours.map { $0.isDaylight.map { $0 ? 1 : 0 } },
              wind: hours.map { $0.wind?.speed?.kph }, windDirection: hours.map { $0.wind?.direction?.degrees },
              humidity: hours.map(\.relativeHumidity), dewPoint: hours.map { $0.dewPoint?.celsius },
              pressure: nil, uvIndex: hours.map(\.uvIndex),
              precipitationMillimeters: hours.map { $0.totalLiquid?.millimeters },
              snowfallCentimeters: hours.map { $0.snow?.millimeters.map { $0 / 10 } },
              providerLabels: hours.map { label($0.iconPhrase, icon: $0.weatherIcon, isDay: $0.isDaylight) })
    }

    private static func makeDaily(_ days: [Day]) -> PlacesForecast.Daily {
        .init(time: days.map(\.epochDate), high: days.map { $0.temperature?.maximum?.celsius },
              low: days.map { $0.temperature?.minimum?.celsius },
              code: days.map { code($0.day?.icon ?? $0.night?.icon) },
              precipitation: days.map(\.probability), sunrise: days.map { $0.sun?.epochRise },
              sunset: days.map { $0.sun?.epochSet }, daylight: days.map(\.daylight),
              moonrise: days.map { $0.moon?.epochRise }, moonset: days.map { $0.moon?.epochSet },
              moonPhase: days.map { _ in nil }, windMax: days.map { $0.strongerWind?.speed?.kph },
              windDirection: days.map { $0.strongerWind?.direction?.degrees },
              uvMax: days.map { $0.airAndPollen?.first { $0.name == "UVIndex" }?.value },
              precipitationMillimeters: days.map { total($0.day?.totalLiquid, $0.night?.totalLiquid) },
              snowfallCentimeters: days.map { total($0.day?.snow, $0.night?.snow).map { $0 / 10 } },
              providerLabels: days.map {
                  label($0.day?.iconPhrase ?? $0.night?.iconPhrase, icon: $0.day?.icon ?? $0.night?.icon,
                        isDay: $0.day != nil)
              },
              forecastSummaries: days.map { DailyForecastText.cleaned(($0.day ?? $0.night)?.longPhrase) },
              forecastConditions: days.map { DailyForecastText.cleaned(($0.day ?? $0.night)?.shortPhrase) })
    }

    private static func total(_ first: Measurement?, _ second: Measurement?) -> Double? {
        guard let first = first?.millimeters, let second = second?.millimeters else { return nil }
        return first + second
    }

    private static func label(_ phrase: String?, icon: Int?, isDay: Bool?) -> WeatherLabel {
        let daylight = isDay ?? !(33...44).contains(icon ?? 0)
        let fallback: WeatherLabel
        switch icon {
        case 30: fallback = .init(name: "Hot", symbol: "thermometer.sun")
        case 31: fallback = .init(name: "Cold", symbol: "thermometer.snowflake")
        case 32: fallback = .init(name: "Windy", symbol: "wind")
        default: fallback = WeatherLabel(code: code(icon), isDay: daylight ? 1 : 0)
        }
        return .init(name: phrase.flatMap { $0.isEmpty ? nil : $0 } ?? fallback.name, symbol: fallback.symbol)
    }

    private static func code(_ icon: Int?) -> Int? {
        switch icon {
        case 1, 33: 0
        case 2, 5, 34, 37: 1
        case 3, 4, 35, 36: 2
        case 6, 7, 8, 38: 3
        case 11: 45
        case 12, 13, 14, 39, 40: 80
        case 15, 16, 17, 41, 42: 95
        case 18: 61
        case 19, 20, 21, 22, 23, 43, 44: 71
        case 24, 25, 26, 29: 66
        default: nil
        }
    }

    // The API uses PascalCase, including the acronym in UVIndex.
    private struct ResponseKey: CodingKey {
        let stringValue: String
        var intValue: Int? { nil }
        init(stringValue: String) { self.stringValue = stringValue }
        init?(intValue: Int) { return nil }
    }

    private static func makeDecoder() -> JSONDecoder {
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .custom { path in
            let key = path.last?.stringValue ?? ""
            return ResponseKey(stringValue: key == "UVIndex" ? "uvIndex" : key.prefix(1).lowercased() + key.dropFirst())
        }
        return decoder
    }

    private struct Location: Decodable {
        struct Zone: Decodable { let name: String }
        let key: String
        let timeZone: Zone?
    }

    private struct Measurement: Decodable {
        let value: Double?
        let unit: String?

        var celsius: Double? { unit == "C" ? value : nil }
        var kph: Double? { unit == "km/h" ? value : nil }
        var meters: Double? {
            switch unit {
            case "km": value.map { $0 * 1_000 }
            case "m": value
            default: nil
            }
        }
        var hectopascals: Double? {
            switch unit {
            case "mb", "hPa": value
            case "kPa": value.map { $0 * 10 }
            default: nil
            }
        }
        var millimeters: Double? {
            guard let value, value >= 0 else { return nil }
            switch unit {
            case "mm": return value
            case "cm": return value * 10
            default: return nil
            }
        }
    }

    private struct Units: Decodable { let metric: Measurement? }
    private struct Direction: Decodable { let degrees: Double? }
    private struct Wind<Speed: Decodable>: Decodable {
        let speed: Speed?
        let direction: Direction?
    }

    private struct Conditions: Decodable {
        let epochTime: Int
        let temperature, realFeelTemperature, dewPoint, pressure, visibility: Units?
        let relativeHumidity, uvIndex: Double?
        let wind: Wind<Units>?
        let isDayTime: Bool?
        let weatherIcon: Int?
        let weatherText: String?

        var reading: PlacesForecast.Current {
            .init(time: epochTime, temperature: temperature?.metric?.celsius,
                  feelsLike: realFeelTemperature?.metric?.celsius, code: code(weatherIcon), humidity: relativeHumidity,
                  wind: wind?.speed?.metric?.kph, windDirection: wind?.direction?.degrees,
                  dewPoint: dewPoint?.metric?.celsius, pressure: pressure?.metric?.hectopascals,
                  visibility: visibility?.metric?.meters, uvIndex: uvIndex, isDay: isDayTime.map { $0 ? 1 : 0 },
                  providerLabel: label(weatherText, icon: weatherIcon, isDay: isDayTime))
        }
    }

    private struct Hour: Decodable {
        let epochDateTime: Int
        let temperature, visibility, dewPoint, totalLiquid, snow: Measurement?
        let precipitationProbability, cloudCover, relativeHumidity, uvIndex: Double?
        let wind: Wind<Measurement>?
        let isDaylight: Bool?
        let weatherIcon: Int?
        let iconPhrase: String?
    }

    private struct DailyResponse: Decodable { let dailyForecasts: [Day] }

    private struct Day: Decodable {
        struct Extremes: Decodable { let minimum, maximum: Measurement? }
        struct RiseSet: Decodable { let epochRise, epochSet: Int? }
        struct Index: Decodable {
            let name: String
            let value: Double?
        }
        struct Half: Decodable {
            let icon: Int?
            let iconPhrase: String?
            let shortPhrase, longPhrase: String?
            let precipitationProbability: Double?
            let totalLiquid, snow: Measurement?
            let wind: Wind<Measurement>?
        }

        let epochDate: Int
        let temperature: Extremes?
        let sun, moon: RiseSet?
        let day, night: Half?
        let airAndPollen: [Index]?

        var daylight: Double? {
            guard let rise = sun?.epochRise, let set = sun?.epochSet else { return nil }
            let seconds = Double(set) - Double(rise)
            return (0...86_400).contains(seconds) ? seconds : nil
        }

        var probability: Double? { [day?.precipitationProbability, night?.precipitationProbability].compactMap { $0 }.max() }

        var strongerWind: Wind<Measurement>? {
            [day?.wind, night?.wind].compactMap { $0 }.filter { $0.speed?.kph != nil }
                .max { ($0.speed?.kph ?? 0) < ($1.speed?.kph ?? 0) }
        }
    }
}
