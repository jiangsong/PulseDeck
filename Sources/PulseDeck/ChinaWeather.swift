import CoreLocation
import Foundation

/// Public station observations and daily forecasts from the CMA weather portal.
enum ChinaWeather {
    private static let site = URL(string: "https://weather.cma.cn/")!
    private static let stationTimeZone = TimeZone(identifier: "Asia/Shanghai")!
    private static let directory = StationDirectory()

    enum Failure: LocalizedError {
        case outsideCoverage
        var errorDescription: String? {
            String(localized: "No public weather station was found near this location.")
        }
    }

    static func forecast(at location: ForecastLocation, includeShortRange: Bool = true) async throws -> PlacesForecast {
        let point = CLLocationCoordinate2D(latitude: location.latitude, longitude: location.longitude)
        guard CLLocationCoordinate2DIsValid(point) else { throw URLError(.badURL) }
        let sites = try await directory.stations()
        let station = try nearest(to: location, among: sites)
        var url = URLComponents(url: site.appendingPathComponent("api/weather/view"), resolvingAgainstBaseURL: false)!
        url.queryItems = [URLQueryItem(name: "stationid", value: station.id)]
        let stationForecast = try await decode(fetch(url.url!), now: .now)
        guard includeShortRange else { return stationForecast }
        do {
            let shortRange = try await SevenTimerWeather.load(location)
            return .init(current: stationForecast.current, hourly: shortRange, daily: stationForecast.daily,
                         utcOffsetSeconds: stationForecast.utcOffsetSeconds, dailyTimeZone: stationForecast.dailyTimeZone)
        } catch {
            try Task.checkCancellation()
            return stationForecast
        }
    }

    static func decode(_ data: Data, now: Date) throws -> PlacesForecast {
        let forecast = try payload(Forecast.self, from: data)
        let observationTime = try date(forecast.lastUpdate, pattern: "yyyy/MM/dd HH:mm")
        let observation = abs(now.timeIntervalSince(observationTime)) <= 3 * 3600 ? forecast.now : nil
        let current = PlacesForecast.Current(
            time: epoch(observationTime), temperature: observation?.temperature, feelsLike: observation?.feelst,
            code: nil, humidity: observation?.humidity, wind: observation?.windSpeed.map { $0 * 3.6 },
            windDirection: observation?.windDirectionDegree, dewPoint: nil, pressure: observation?.pressure,
            visibility: nil, uvIndex: nil, isDay: nil)
        let days = forecast.daily
        let time = try days.map { epoch(try date($0.date, pattern: "yyyy/MM/dd")) }
        let daily = PlacesForecast.Daily(
            time: time, high: days.map { number($0.high, in: -90...70) },
            low: days.map { number($0.low, in: -90...70) },
            code: days.map { weatherCode($0.dayCode) }, precipitation: Array(repeating: nil, count: days.count),
            sunrise: Array(repeating: nil, count: days.count), sunset: Array(repeating: nil, count: days.count),
            daylight: Array(repeating: nil, count: days.count), moonrise: Array(repeating: nil, count: days.count),
            moonset: Array(repeating: nil, count: days.count), moonPhase: Array(repeating: nil, count: days.count),
            windMax: nil, windDirection: nil, uvMax: nil,
            forecastConditions: days.map { $0.dayText?.isEmpty == false ? $0.dayText : nil })
        try daily.validate()
        let hourly = PlacesForecast.Hourly(time: [], temperature: [], code: [], precipitation: [], cloudCover: [],
                                          visibility: [], isDay: [], wind: nil, windDirection: nil,
                                          humidity: nil, dewPoint: nil, pressure: nil, uvIndex: nil)
        return .init(current: current, hourly: hourly, daily: daily,
                     utcOffsetSeconds: stationTimeZone.secondsFromGMT(for: observationTime),
                     dailyTimeZone: stationTimeZone)
    }

    private static func date(_ text: String, pattern: String) throws -> Date {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.timeZone = stationTimeZone
        formatter.dateFormat = pattern
        guard let date = formatter.date(from: text), formatter.string(from: date) == text
        else { throw ForecastError.invalidTimeline }
        return date
    }

    private static func epoch(_ date: Date) -> Int { Int(date.timeIntervalSince1970) }

    private static func number(_ value: Double?, in range: ClosedRange<Double>) -> Double? {
        value.flatMap { range.contains($0) ? $0 : nil }
    }

    private static func weatherCode(_ code: Int?) -> Int? {
        guard let code else { return nil }
        return switch code {
        case 0: 0
        case 1: 2
        case 2: 3
        case 3: 80
        case 4, 5: 95
        case 6: 85
        case 7...12: 63
        case 13...17: 73
        case 18, 53: 45
        case 19: 66
        default: nil
        }
    }

    private struct Forecast: Decodable {
        struct Day: Decodable {
            let date: String
            let high, low: Double?
            let dayCode: Int?
            let dayText: String?
        }

        struct Observation: Decodable {
            private let rawTemperature, rawFeelst, rawHumidity, rawWindSpeed, rawWindDirection, rawPressure: Double?

            enum CodingKeys: String, CodingKey {
                case rawTemperature = "temperature", rawFeelst = "feelst", rawHumidity = "humidity"
                case rawWindSpeed = "windSpeed", rawWindDirection = "windDirectionDegree", rawPressure = "pressure"
            }

            var temperature: Double? { number(rawTemperature, in: -90...70) }
            var feelst: Double? { number(rawFeelst, in: -120...90) }
            var humidity: Double? { number(rawHumidity, in: 0...100) }
            var windSpeed: Double? { number(rawWindSpeed, in: 0...150) }
            var windDirectionDegree: Double? { number(rawWindDirection, in: 0...360) }
            var pressure: Double? { number(rawPressure, in: 400...1100) }
        }

        let daily: [Day]
        let now: Observation?
        let lastUpdate: String
    }

    private struct Station: Decodable {
        let id: String
        let latitude, longitude: Double

        init(from decoder: Decoder) throws {
            var row = try decoder.unkeyedContainer()
            id = try row.decode(String.self)
            _ = try row.decode(String.self) // Station name
            _ = try row.decode(String.self) // Country
            _ = try row.decode(Int.self) // Station group
            latitude = try row.decode(Double.self)
            longitude = try row.decode(Double.self)
        }
    }

    private struct StationMap: Decodable { let city: [Station] }
    private struct Envelope<Body: Decodable>: Decodable { let code: Int; let data: Body? }

    private static func payload<Body: Decodable>(_ type: Body.Type, from data: Data) throws -> Body {
        let response = try JSONDecoder().decode(Envelope<Body>.self, from: data)
        guard response.code == 0, let result = response.data else { throw URLError(.badServerResponse) }
        return result
    }

    private static func nearest(to location: ForecastLocation, among sites: [Station]) throws -> Station {
        let origin = CLLocation(latitude: location.latitude, longitude: location.longitude)
        var closest: Station?
        var distance = 120_000.0
        for site in sites where site.id.utf8.count == 5
            && site.id.utf8.allSatisfy({ (48...57).contains($0) })
            && CLLocationCoordinate2DIsValid(.init(latitude: site.latitude, longitude: site.longitude)) {
            let meters = origin.distance(from: CLLocation(latitude: site.latitude, longitude: site.longitude))
            if meters < distance {
                distance = meters
                closest = site
            }
        }
        guard let closest else { throw Failure.outsideCoverage }
        return closest
    }

    private actor StationDirectory {
        private var saved: (stations: [Station], until: Date)?
        private var loading: Task<[Station], Error>?

        func stations() async throws -> [Station] {
            if let saved, saved.until > .now { return saved.stations }
            if let loading { return try await loading.value }
            let request = Task {
                try await payload(StationMap.self, from: fetch(site.appendingPathComponent("api/map/weather/1"))).city
            }
            loading = request
            defer { loading = nil }
            let stations = try await request.value
            guard !stations.isEmpty else { throw URLError(.badServerResponse) }
            saved = (stations, .now.addingTimeInterval(12 * 3600))
            return stations
        }
    }

    private static func fetch(_ url: URL) async throws -> Data {
        var request = URLRequest(url: url, timeoutInterval: 10)
        let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "development"
        request.setValue("PulseDeck/\(version) (macOS weather client)", forHTTPHeaderField: "User-Agent")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        let (data, response) = try await URLSession.shared.data(for: request)
        guard let http = response as? HTTPURLResponse else { throw URLError(.badServerResponse) }
        guard (200..<300).contains(http.statusCode) else { throw ForecastError.httpStatus(.chinaWeather, http.statusCode) }
        return data
    }
}
