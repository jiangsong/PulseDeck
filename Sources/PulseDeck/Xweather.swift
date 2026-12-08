import Foundation
import Security

enum Xweather {
    enum Failure: LocalizedError {
        case credentialsRequired, keychain, accessDenied, unavailable

        var errorDescription: String? {
            switch self {
            case .credentialsRequired: String(localized: "Enter your Xweather credentials in PulseDeck Settings.")
            case .keychain: String(localized: "PulseDeck could not access Xweather credentials in your Keychain.")
            case .accessDenied: String(localized: "Xweather rejected this request. Check your credentials and API access.")
            case .unavailable: String(localized: "Xweather data is currently unavailable.")
            }
        }
    }

    struct Credentials: Codable, Sendable {
        let clientID: String
        let secret: String

        private static var item: [String: Any] {
            [kSecClass as String: kSecClassGenericPassword,
             kSecAttrService as String: "local.pulsedeck.monitor.xweather",
             kSecAttrAccount as String: "Weather API"]
        }

        static func load() throws -> Self {
            var query = item
            query[kSecReturnData as String] = true
            var result: CFTypeRef?
            let status = SecItemCopyMatching(query as CFDictionary, &result)
            if status == errSecItemNotFound { throw Failure.credentialsRequired }
            guard status == errSecSuccess, let data = result as? Data,
                  let credentials = try? JSONDecoder().decode(Self.self, from: data) else { throw Failure.keychain }
            return credentials
        }

        func save() throws {
            let data = try JSONEncoder().encode(self)
            var attributes = Self.item
            attributes[kSecValueData as String] = data
            let status = SecItemAdd(attributes as CFDictionary, nil)
            if status == errSecDuplicateItem {
                let update = [kSecValueData as String: data]
                guard SecItemUpdate(Self.item as CFDictionary, update as CFDictionary) == errSecSuccess else {
                    throw Failure.keychain
                }
            } else if status != errSecSuccess {
                throw Failure.keychain
            }
        }

        static func remove() throws {
            let status = SecItemDelete(item as CFDictionary)
            guard status == errSecSuccess || status == errSecItemNotFound else { throw Failure.keychain }
        }
    }

    private enum Dataset: Sendable {
        case current, hourly, daily

        var path: String { self == .current ? "conditions" : "forecasts" }

        var forecastQuery: [URLQueryItem] {
            switch self {
            case .current: return []
            case .hourly: return [.init(name: "filter", value: "1hr"), .init(name: "limit", value: "168")]
            case .daily: return [.init(name: "filter", value: "day"), .init(name: "limit", value: "7")]
            }
        }
    }

    private final class NoRedirects: NSObject, URLSessionTaskDelegate {
        func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                        newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
            completionHandler(nil)
        }
    }

    private static let session = URLSession(configuration: .ephemeral, delegate: NoRedirects(), delegateQueue: nil)

    static func load(_ location: ForecastLocation, credentials: Credentials? = nil,
                     session: URLSession? = nil) async throws -> PlacesForecast {
        let credentials = try credentials ?? Credentials.load()
        let session = session ?? Self.session
        async let currentRequest = periods(.current, at: location, credentials: credentials, session: session)
        async let hourRequest = periods(.hourly, at: location, credentials: credentials, session: session)
        async let dayRequest = periods(.daily, at: location, credentials: credentials, session: session)
        let (currentPeriods, hours, days) = try await (currentRequest, hourRequest, dayRequest)
        let current = currentPeriods[0].current
        let hourly = PlacesForecast.Hourly(
            time: hours.map(\.timestamp), temperature: hours.map { $0.tempC ?? $0.avgTempC },
            code: hours.map(\.code), precipitation: hours.map(\.pop), cloudCover: hours.map(\.sky),
            visibility: hours.map(\.visibility), isDay: hours.map(\.dayFlag), wind: hours.map(\.windSpeedKPH),
            windDirection: hours.map(\.windDirDEG), humidity: hours.map(\.humidity), dewPoint: hours.map(\.dewpointC),
            pressure: hours.map(\.pressureMB), uvIndex: hours.map(\.uvi),
            precipitationMillimeters: hours.map(\.precipMM), snowfallCentimeters: hours.map(\.snowCM))
        let noMoonTime: [Int?] = Array(repeating: nil, count: days.count)
        let daily = PlacesForecast.Daily(
            time: days.map(\.timestamp), high: days.map(\.maxTempC), low: days.map(\.minTempC), code: days.map(\.code),
            precipitation: days.map(\.pop), sunrise: days.map { $0.sunrise?.seconds }, sunset: days.map { $0.sunset?.seconds },
            daylight: days.map(\.daylight), moonrise: noMoonTime, moonset: noMoonTime,
            moonPhase: Array(repeating: nil, count: days.count), windMax: days.map(\.windSpeedMaxKPH),
            windDirection: days.map(\.windDirDEG), uvMax: days.map(\.uvi),
            precipitationMillimeters: days.map(\.precipMM), snowfallCentimeters: days.map(\.snowCM),
            forecastConditions: days.map { DailyForecastText.cleaned($0.weather) })
        try hourly.validate()
        try daily.validate()
        return .init(current: current, hourly: hourly, daily: daily,
                     utcOffsetSeconds: location.timeZone.secondsFromGMT(for: Date(timeIntervalSince1970: Double(current.time))),
                     dailyTimeZone: location.timeZone)
    }

    static func menuWeather(_ location: ForecastLocation, now: Date, credentials: Credentials? = nil,
                            session: URLSession? = nil) async throws -> WeatherMenuReading {
        let credentials = try credentials ?? Credentials.load()
        let session = session ?? Self.session
        async let currentRequest = periods(.current, at: location, credentials: credentials, session: session)
        async let dayRequest = periods(.daily, at: location, credentials: credentials, session: session)
        let (current, days) = try await (currentRequest, dayRequest)
        let daily = WeatherMenuReading.DailyTemperatures(time: days.map(\.timestamp),
                                                         high: days.map(\.maxTempC), low: days.map(\.minTempC))
        return .init(current: current[0].current, today: daily.bounds(at: now, in: location.timeZone))
    }

    private static func periods(_ dataset: Dataset, at location: ForecastLocation,
                                credentials: Credentials, session: URLSession) async throws -> [Period] {
        var components = URLComponents()
        components.scheme = "https"
        components.host = "data.api.xweather.com"
        components.path = "/\(dataset.path)/\(location.latitude),\(location.longitude)"
        components.queryItems = [
            .init(name: "client_id", value: credentials.clientID), .init(name: "client_secret", value: credentials.secret)
        ] + dataset.forecastQuery
        components.percentEncodedQuery = components.percentEncodedQuery?.replacingOccurrences(of: "+", with: "%2B")
        guard let url = components.url else { throw Failure.unavailable }
        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await session.data(from: url)
        } catch {
            try Task.checkCancellation()
            // URLSession errors can include URLs containing the credentials.
            throw Failure.unavailable
        }
        guard let http = response as? HTTPURLResponse else { throw Failure.unavailable }
        if http.statusCode == 401 || http.statusCode == 403 { throw Failure.accessDenied }
        guard http.statusCode == 200, let envelope = try? JSONDecoder().decode(Response.self, from: data) else {
            throw Failure.unavailable
        }
        if ["invalid_client", "invalid_client_id", "invalid_client_secret", "unauthorized"].contains(envelope.error?.code ?? "") {
            throw Failure.accessDenied
        }
        guard envelope.success, let periods = envelope.response?.first?.periods, !periods.isEmpty else {
            throw Failure.unavailable
        }
        return periods
    }

    private struct Response: Decodable {
        struct Series: Decodable { let periods: [Period] }
        struct APIError: Decodable { let code: String? }
        let success: Bool
        let response: [Series]?
        let error: APIError?
    }

    private struct SunEvent: Decodable {
        let seconds: Int?

        init(from decoder: Decoder) throws {
            let value = try decoder.singleValueContainer()
            seconds = try? value.decode(Int.self)
        }
    }

    private struct Period: Decodable {
        let timestamp: Int
        let tempC, avgTempC, maxTempC, minTempC, feelslikeC, dewpointC: Double?
        let humidity, pressureMB, windSpeedKPH, windSpeedMaxKPH, windDirDEG: Double?
        let pop, sky, visibilityKM, uvi: Double?
        let precipMM, snowCM: Double?
        let isDay: Bool?
        let weather, weatherPrimaryCoded, cloudsCoded: String?
        let sunrise, sunset: SunEvent?

        var dayFlag: Int? { isDay.map { $0 ? 1 : 0 } }
        var visibility: Double? { visibilityKM.map { $0 * 1_000 } }
        var daylight: Double? {
            guard let sunrise = sunrise?.seconds, let sunset = sunset?.seconds, sunset > sunrise else { return nil }
            return Double(sunset) - Double(sunrise)
        }

        var code: Int? {
            let primary = weatherPrimaryCoded?.split(separator: ":").last.map(String.init)
            switch primary ?? cloudsCoded {
            case "CL": return 0
            case "FW": return 1
            case "SC": return 2
            case "BK", "OV": return 3
            case "BR", "F", "IF", "ZF": return 45
            case "L": return 51
            case "A", "IC", "IP", "RS", "SI", "WM", "ZL", "ZR": return 66
            case "R": return 61
            case "RW": return 80
            case "BS", "S", "SW": return 71
            case "T": return 95
            default: return nil
            }
        }

        var current: PlacesForecast.Current {
            let symbol = WeatherLabel(code: code, isDay: dayFlag).symbol
            let label = weather.flatMap { $0.isEmpty ? nil : WeatherLabel(name: $0, symbol: symbol) }
            return .init(time: timestamp, temperature: tempC, feelsLike: feelslikeC, code: code, humidity: humidity,
                         wind: windSpeedKPH, windDirection: windDirDEG, dewPoint: dewpointC, pressure: pressureMB,
                         visibility: visibility, uvIndex: uvi, isDay: dayFlag, providerLabel: label)
        }
    }
}
