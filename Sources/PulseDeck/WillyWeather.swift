import Foundation
import ImageIO
import LocalAuthentication
import NotificationDelivery
import Security

enum WillyWeather {
    static let bureauURL = WeatherAlertLink.willyWeatherBureau

    static let hasAttribution = ["WillyWeather", "BureauOfMeteorology"].allSatisfy { name in
        guard let url = attributionAsset(name),
              let source = CGImageSourceCreateWithURL(url as CFURL, nil) else { return false }
        return CGImageSourceCreateImageAtIndex(source, 0, nil) != nil
    }

    static func attributionAsset(_ name: String) -> URL? {
        Bundle.main.url(forResource: name, withExtension: "png", subdirectory: "WillyWeather")
    }

    enum Failure: LocalizedError {
        case keyRequired, invalidKey, keychain, missingAttribution, unsupportedLocation, accessDenied, quota, unavailable

        var errorDescription: String? {
            switch self {
            case .keyRequired: String(localized: "Enter your WillyWeather API key in PulseDeck Settings.")
            case .keychain: String(localized: "PulseDeck could not access the WillyWeather API key in your Keychain.")
            case .missingAttribution: String(localized: "This installation needs the WillyWeather and Bureau of Meteorology attribution images.")
            case .invalidKey: String(localized: "Enter a valid WillyWeather API key.")
            case .unsupportedLocation: String(localized: "WillyWeather could not find a nearby Australian forecast location.")
            case .accessDenied: String(localized: "WillyWeather rejected the request. Check your API key and enabled data types.")
            case .quota: String(localized: "WillyWeather's request limit was reached. Try again later.")
            case .unavailable: String(localized: "WillyWeather data is currently unavailable.")
            }
        }
    }

    private static let keychainItem: [String: String] = [
        kSecClass as String: kSecClassGenericPassword as String,
        kSecAttrService as String: "local.pulsedeck.monitor.willyweather",
        kSecAttrAccount as String: "Weather API"
    ]

    private static func checkedKey(_ key: String) throws -> String {
        let key = key.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !key.isEmpty, key.utf8.allSatisfy({
            (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0) || $0 == 45 || $0 == 95
        }) else { throw Failure.invalidKey }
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

    private static func loadKey(allowInteraction: Bool) throws -> String {
        var query: [String: Any] = keychainItem
        query[kSecReturnData as String] = true
        if !allowInteraction {
            let context = LAContext()
            context.interactionNotAllowed = true
            query[kSecUseAuthenticationContext as String] = context
        }
        var result: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        if status == errSecItemNotFound { throw Failure.keyRequired }
        guard status == errSecSuccess, let data = result as? Data,
              let key = String(data: data, encoding: .utf8) else { throw Failure.keychain }
        return key
    }

    private static let session = URLSession(configuration: .ephemeral, delegate: NoRedirects(), delegateQueue: nil)

    static func load(_ location: ForecastLocation, allowKeychainInteraction: Bool = true) async throws -> PlacesForecast {
        try await load(location, key: loadKey(allowInteraction: allowKeychainInteraction), session: session)
    }

    static func load(_ location: ForecastLocation, key: String, session: URLSession) async throws -> PlacesForecast {
        let key = try checkedKey(key)
        guard location.latitude.isFinite, location.longitude.isFinite,
              (-90...90).contains(location.latitude), (-180...180).contains(location.longitude) else {
            throw Failure.unsupportedLocation
        }

        let match: Search = try await request("search.json", key: key, payload: [
            "lat": location.latitude, "lng": location.longitude, "range": 50,
            "units": ["distance": "km"]
        ], session: session)
        guard let nearest = match.location, nearest.id > 0 else { throw Failure.unsupportedLocation }
        let result: Report = try await request("locations/\(nearest.id)/weather.json", key: key, payload: [
            "forecasts": ["weather", "temperature", "precis", "wind", "rainfall", "rainfallprobability",
                          "sunrisesunset", "moonphases", "uv"],
            "observational": true, "days": 7,
            "units": ["temperature": "c", "speed": "km/h", "amount": "mm", "pressure": "hpa"]
        ], session: session)
        guard result.location.id == nearest.id,
              let zone = TimeZone(identifier: result.location.timeZone) else { throw Failure.unavailable }
        return try result.forecast(in: zone)
    }

    private static func request<Response: Decodable>(_ path: String, key: String, payload: [String: Any],
                                                     session: URLSession) async throws -> Response {
        let url = URL(string: "https://api.willyweather.com.au/v2/\(key)/\(path)")!
        let parameters = try JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys])
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 18)
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue(String(decoding: parameters, as: UTF8.self), forHTTPHeaderField: "x-payload")

        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await session.data(for: request)
        } catch {
            try Task.checkCancellation()
            // Transport errors can contain the URL, which includes the API key.
            throw Failure.unavailable
        }
        guard response.url == url else { throw Failure.unavailable }
        switch (response as? HTTPURLResponse)?.statusCode {
        case 200:
            guard let decoded = try? JSONDecoder().decode(Response.self, from: data) else {
                throw Failure.unavailable
            }
            return decoded
        case 401, 403: throw Failure.accessDenied
        case 404 where path == "search.json": throw Failure.unsupportedLocation
        case 429: throw Failure.quota
        default: throw Failure.unavailable
        }
    }

    private final class NoRedirects: NSObject, URLSessionTaskDelegate {
        func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                        newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
            completionHandler(nil)
        }
    }

    private struct Search: Decodable {
        let location: Station?
    }

    private struct Station: Decodable {
        let id: Int
        let timeZone: String
    }

    private struct Series: Decodable {
        struct Day: Decodable {
            let dateTime: String
            let entries: [Entry]
        }

        let days: [Day]

        func hourly(in clock: StationClock) -> [Int: Entry] {
            var readings: [Int: Entry] = [:]
            for entry in days.flatMap(\.entries) {
                guard let local = entry.dateTime else { continue }
                if let stamp = clock.stamps(local).first(where: { readings[$0] == nil }) {
                    readings[stamp] = entry
                }
            }
            return readings
        }

        func daily(in clock: StationClock) -> [Int: [Entry]] {
            var readings: [Int: [Entry]] = [:]
            for day in days {
                if let stamp = clock.stamps(day.dateTime).first {
                    readings[stamp, default: []].append(contentsOf: day.entries)
                }
            }
            return readings
        }
    }

    private struct Entry: Decodable {
        var dateTime: String?
        var temperature: Double?
        var min: Double?
        var max: Double?
        var precis: String?
        var precisCode: String?
        var night: Bool?
        var probability: Double?
        var startRange: Double?
        var endRange: Double?
        var rangeDivide: String?
        var rangeCode: String?
        var speed: Double?
        var direction: Double?
        var index: Double?
        var riseDateTime: String?
        var setDateTime: String?

        var isDay: Int? { night.map { $0 ? 0 : 1 } }

        var rainfallAmount: RainfallAmount? {
            if rangeCode == "0" { return .zero }
            switch rangeDivide {
            case "-":
                guard let startRange, let endRange, startRange.isFinite, endRange.isFinite,
                      startRange >= 0, endRange > startRange else { return nil }
                return .range(startRange...endRange)
            case ">":
                guard let limit = startRange ?? endRange, startRange == nil || endRange == nil,
                      limit.isFinite, limit >= 0 else { return nil }
                return .greaterThan(limit)
            default:
                return nil
            }
        }

        var label: WeatherLabel {
            let code: Int? = switch precisCode {
            case "clear", "sunny": 0
            case "mostly-sunny", "mostly-clear": 1
            case "partly-cloudy": 2
            case "cloudy", "overcast": 3
            case "fog": 45
            case "drizzle": 51
            case "rain", "showers-rain": 61
            case "showers", "chance-showers": 80
            case "snow", "showers-snow": 71
            case "thunderstorms", "showers-storm": 95
            default: nil
            }
            let defaultLabel = WeatherLabel(code: code, isDay: isDay)
            guard let precis, !precis.isEmpty else { return defaultLabel }
            return .init(name: precis, symbol: defaultLabel.symbol)
        }
    }

    private struct Conditions: Decodable {
        struct Measurement: Decodable {
            var temperature: Double?
            var apparentTemperature: Double?
            var percentage: Double?
            var pressure: Double?
            var speed: Double?
            var direction: Double?
        }

        let issueDateTime: String
        let observations: [String: Measurement]

        func reading(at stamp: Int) -> PlacesForecast.Current {
            .init(time: stamp, temperature: observations["temperature"]?.temperature,
                  feelsLike: observations["temperature"]?.apparentTemperature, code: nil,
                  humidity: observations["humidity"]?.percentage, wind: observations["wind"]?.speed,
                  windDirection: observations["wind"]?.direction, dewPoint: observations["dewPoint"]?.temperature,
                  pressure: observations["pressure"]?.pressure, visibility: nil, uvIndex: nil, isDay: nil)
        }
    }

    private struct Report: Decodable {
        let location: Station
        let forecasts: [String: Series]
        let observational: Conditions

        func forecast(in zone: TimeZone) throws -> PlacesForecast {
            let clock = StationClock(zone)
            guard let issue = clock.stamps(observational.issueDateTime).first else { throw Failure.unavailable }
            let current = observational.reading(at: issue)
            let hourForecast = hourly(in: clock)
            let dayForecast = daily(in: clock)
            try hourForecast.validate()
            try dayForecast.validate()
            return .init(current: current, hourly: hourForecast, daily: dayForecast,
                         utcOffsetSeconds: zone.secondsFromGMT(for: Date(timeIntervalSince1970: Double(issue))),
                         dailyTimeZone: zone)
        }

        private func hourly(in clock: StationClock) -> PlacesForecast.Hourly {
            let temperatures = forecasts["temperature"]?.hourly(in: clock) ?? [:]
            let wind = forecasts["wind"]?.hourly(in: clock) ?? [:]
            let precis = forecasts["precis"]?.hourly(in: clock) ?? [:]
            let rain = forecasts["rainfallprobability"]?.hourly(in: clock) ?? [:]
            let uv = forecasts["uv"]?.hourly(in: clock) ?? [:]
            let times = temperatures.keys.sorted()
            return .init(time: times, temperature: times.map { temperatures[$0]?.temperature },
                         code: times.map { _ in nil }, precipitation: times.map { rain[$0]?.probability },
                         cloudCover: times.map { _ in nil }, visibility: times.map { _ in nil },
                         isDay: times.map { precis[$0]?.isDay }, wind: times.map { wind[$0]?.speed },
                         windDirection: times.map { wind[$0]?.direction }, humidity: nil, dewPoint: nil,
                         pressure: nil, uvIndex: times.map { uv[$0]?.index },
                         providerLabels: times.map { precis[$0]?.label ?? WeatherLabel(code: nil) })
        }

        private func daily(in clock: StationClock) -> PlacesForecast.Daily {
            let weather = forecasts["weather"]?.daily(in: clock) ?? [:]
            let rain = forecasts["rainfall"]?.daily(in: clock) ?? [:]
            let sun = forecasts["sunrisesunset"]?.daily(in: clock) ?? [:]
            let moon = forecasts["moonphases"]?.daily(in: clock) ?? [:]
            let wind = forecasts["wind"]?.daily(in: clock) ?? [:]
            let uv = forecasts["uv"]?.daily(in: clock) ?? [:]
            let times = weather.keys.sorted()
            let sunrise = times.map { sun[$0]?.first?.riseDateTime.flatMap { clock.stamps($0).first } }
            let sunset = times.map { sun[$0]?.first?.setDateTime.flatMap { clock.stamps($0).first } }
            let dayLengths = zip(sunrise, sunset).map { rise, set -> Double? in
                guard let rise, let set, set >= rise else { return nil }
                return Double(set - rise)
            }
            let strongestWind = times.map {
                wind[$0]?.filter { $0.speed != nil }.max { ($0.speed ?? 0) < ($1.speed ?? 0) }
            }
            return .init(time: times, high: times.map { weather[$0]?.first?.max },
                         low: times.map { weather[$0]?.first?.min }, code: times.map { _ in nil },
                         precipitation: times.map { rain[$0]?.first?.probability }, sunrise: sunrise, sunset: sunset,
                         daylight: dayLengths,
                         moonrise: times.map { moon[$0]?.first?.riseDateTime.flatMap { clock.stamps($0).first } },
                         moonset: times.map { moon[$0]?.first?.setDateTime.flatMap { clock.stamps($0).first } },
                         moonPhase: times.map { _ in nil }, windMax: strongestWind.map { $0?.speed },
                         windDirection: strongestWind.map { $0?.direction },
                         uvMax: times.map { uv[$0]?.compactMap(\.index).max() },
                         providerLabels: times.map { weather[$0]?.first?.label ?? WeatherLabel(code: nil) },
                         rainfallAmounts: times.map { rain[$0]?.first?.rainfallAmount })
        }
    }

    private struct StationClock {
        private let zone: TimeZone
        private let formatter: DateFormatter

        init(_ zone: TimeZone) {
            self.zone = zone
            formatter = DateFormatter()
            formatter.locale = Locale(identifier: "en_US_POSIX")
            formatter.calendar = Calendar(identifier: .gregorian)
            formatter.dateFormat = "yyyy-MM-dd HH:mm:ss"
            formatter.timeZone = .gmt
            formatter.isLenient = false
        }

        func stamps(_ local: String) -> [Int] {
            guard let wall = formatter.date(from: local), formatter.string(from: wall) == local else { return [] }
            // Check both offsets around a change. Gaps have no matching instant; overlaps have two.
            let offsets = Set([-86_400.0, 86_400.0].map { zone.secondsFromGMT(for: wall.addingTimeInterval($0)) })
            return offsets.compactMap { offset in
                let instant = wall.addingTimeInterval(-Double(offset))
                guard zone.secondsFromGMT(for: instant) == offset else { return nil }
                return Int(instant.timeIntervalSince1970)
            }.sorted()
        }
    }
}
