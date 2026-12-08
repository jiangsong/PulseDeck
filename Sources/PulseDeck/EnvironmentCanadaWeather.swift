import CoreLocation
import Foundation

enum EnvironmentCanadaWeather {
    private static let coverageRadius = 50_000.0
    private static let compass = ["N", "NNE", "NE", "ENE", "E", "ESE", "SE", "SSE",
                                  "S", "SSW", "SW", "WSW", "W", "WNW", "NW", "NNW"]

    enum Failure: LocalizedError {
        case outsideCoverage

        var errorDescription: String? {
            NSLocalizedString("Environment Canada has no forecast within 50 km of this location.",
                              comment: "Environment Canada forecast coverage")
        }
    }

    static func requestURL(for location: ForecastLocation) throws -> URL {
        let coordinate = CLLocationCoordinate2D(latitude: location.latitude, longitude: location.longitude)
        guard CLLocationCoordinate2DIsValid(coordinate) else { throw URLError(.badURL) }
        let latitudeDelta = 0.46
        let farLatitude = min(90, abs(location.latitude) + latitudeDelta)
        let longitudeDelta = latitudeDelta / cos(farLatitude * .pi / 180)
        let west = max(-180, location.longitude - longitudeDelta)
        let east = min(180, location.longitude + longitudeDelta)
        let south = max(-90, location.latitude - latitudeDelta)
        let north = min(90, location.latitude + latitudeDelta)
        var endpoint = URLComponents()
        endpoint.scheme = "https"
        endpoint.host = "api.weather.gc.ca"
        endpoint.path = "/collections/citypageweather-realtime/items"
        endpoint.queryItems = [
            .init(name: "f", value: "json"), .init(name: "lang", value: "en"),
            .init(name: "limit", value: "100"),
            .init(name: "bbox", value: "\(west),\(south),\(east),\(north)")
        ]
        guard let url = endpoint.url else { throw URLError(.badURL) }
        return url
    }

    static func load(_ location: ForecastLocation) async throws -> PlacesForecast {
        let data = try await PlacesForecast.fetch(requestURL(for: location), provider: .environmentCanada)
        return try decode(data, at: location)
    }

    static func decode(_ data: Data, at location: ForecastLocation) throws -> PlacesForecast {
        let collection = try JSONDecoder().decode(Collection.self, from: data)
        let origin = CLLocation(latitude: location.latitude, longitude: location.longitude)
        let candidates: [(feature: Feature, distance: Double)] = collection.features.compactMap { feature in
            guard let coordinates = feature.geometry?.coordinates, coordinates.count >= 2 else { return nil }
            let coordinate = CLLocationCoordinate2D(latitude: coordinates[1], longitude: coordinates[0])
            guard CLLocationCoordinate2DIsValid(coordinate) else { return nil }
            let site = CLLocation(latitude: coordinates[1], longitude: coordinates[0])
            let distance = origin.distance(from: site)
            return distance <= coverageRadius ? (feature, distance) : nil
        }
        guard !candidates.isEmpty else { throw Failure.outsideCoverage }
        let formatter = ISO8601DateFormatter()
        for candidate in candidates.sorted(by: { $0.distance < $1.distance }) {
            if let forecast = candidate.feature.properties.forecast(at: location, formatter: formatter) {
                return forecast
            }
        }
        throw ForecastError.invalidTimeline
    }

    private struct Collection: Decodable { let features: [Feature] }

    private struct Feature: Decodable {
        struct Point: Decodable { let coordinates: [Double] }
        let geometry: Point?
        let properties: Site
    }

    private struct Localized<Value: Decodable>: Decodable { let en: Value? }

    private struct Measurement: Decodable {
        let value: Localized<Double>?
        let units: Localized<String>?
        var number: Double? { value?.en }
    }

    private struct Wind: Decodable {
        struct Direction: Decodable { let value: Localized<String>? }
        let speed: Measurement?
        let bearing: Measurement?
        let direction: Direction?

        var degrees: Double? {
            guard let degrees = compassDegrees(direction?.value?.en) else { return nil }
            return bearing?.number ?? degrees
        }
    }

    private struct Observation: Decodable {
        let timestamp: Localized<String>?
        let condition: Localized<String>?
        let temperature: Measurement?
        let humidex: Measurement?
        let windChill: Measurement?
        let relativeHumidity: Measurement?
        let wind: Wind?
        let dewpoint: Measurement?
        let pressure: Measurement?
        let visibility: Measurement?

        func current(at time: Date, location: ForecastLocation) -> PlacesForecast.Current {
            let pressureInHPa = pressure?.units?.en == "kPa" ? pressure?.number.map { $0 * 10 } : nil
            let visibilityInMeters = visibility?.units?.en == "km" ? visibility?.number.map { $0 * 1_000 } : nil
            return PlacesForecast.Current(time: epoch(time), temperature: temperature?.number,
                                   feelsLike: humidex?.number ?? windChill?.number,
                                   code: conditionCode(condition?.en), humidity: relativeHumidity?.number,
                                   wind: wind?.speed?.number, windDirection: wind?.degrees,
                                   dewPoint: dewpoint?.number, pressure: pressureInHPa,
                                   visibility: visibilityInMeters,
                                   uvIndex: nil, isDay: dayFlag(at: time, location: location))
        }
    }

    private struct Hour: Decodable {
        struct UV: Decodable { let index: Measurement? }
        let timestamp: String?
        let condition: Localized<String>?
        let temperature: Measurement?
        let lop: Measurement?
        let wind: Wind?
        let uv: UV?
    }

    private struct Period: Decodable {
        struct Name: Decodable { let value: Localized<String>? }
        struct Abbreviated: Decodable { let textSummary: Localized<String>? }
        struct Temperatures: Decodable {
            struct Temperature: Decodable {
                let `class`: Localized<String>?
                let value: Localized<Double>?
            }
            let temperature: [Temperature]?
        }
        struct Winds: Decodable {
            struct Segment: Decodable {
                let speed: Measurement?
                let direction: Localized<String>?
            }
            let periods: [Segment]?
        }
        struct UV: Decodable {
            // The provider supplies a numeric string for daily UV, and a number for hourly UV.
            let index: Localized<String>?
        }
        let period: Name?
        let abbreviatedForecast: Abbreviated?
        let textSummary: Localized<String>?
        let temperatures: Temperatures?
        let winds: Winds?
        let uv: UV?
        let cloudPrecip: Localized<String>?

        var high: Double? { temperature(kind: "high") }
        var low: Double? { temperature(kind: "low") }
        var isNight: Bool { period?.value?.en?.lowercased().contains("night") == true }

        var precipitationChance: Double? {
            guard let text = cloudPrecip?.en else { return nil }
            return text.matches(of: #/\b([0-9]{1,3}) percent chance\b/#).compactMap { match in
                Double(match.1).flatMap { (0...100).contains($0) ? $0 : nil }
            }.max()
        }

        var strongestWind: Winds.Segment? {
            winds?.periods?.filter { $0.speed?.number != nil }
                .max { ($0.speed?.number ?? 0) < ($1.speed?.number ?? 0) }
        }

        private func temperature(kind: String) -> Double? {
            temperatures?.temperature?.first { $0.class?.en == kind }?.value?.en
        }
    }

    private struct Site: Decodable {
        struct Hours: Decodable { let hourlyForecasts: [Hour]? }
        struct Days: Decodable {
            let timestamp: Localized<String>?
            let forecasts: [Period]?
        }
        let currentConditions: Observation?
        let hourlyForecastGroup: Hours?
        let forecastGroup: Days?

        func forecast(at location: ForecastLocation, formatter: ISO8601DateFormatter) -> PlacesForecast? {
            guard let observation = currentConditions,
                  let observationTime = observation.timestamp?.en.flatMap(formatter.date(from:)),
                  let issued = forecastGroup?.timestamp?.en.flatMap(formatter.date(from:)),
                  let periods = forecastGroup?.forecasts, let hours = hourlyForecastGroup?.hourlyForecasts else { return nil }
            let offset = location.timeZone.secondsFromGMT(for: issued)
            var calendar = Calendar(identifier: .gregorian)
            calendar.timeZone = location.timeZone
            let daily = makeDays(periods, issued: issued, calendar: calendar)
            let hourly = makeHours(hours, at: location, formatter: formatter)
            guard (try? daily.validate()) != nil, (try? hourly.validate()) != nil else { return nil }
            return PlacesForecast(current: observation.current(at: observationTime, location: location),
                                  hourly: hourly, daily: daily, utcOffsetSeconds: offset)
        }
    }

    private struct Day {
        let date: Date
        var daylight: Period?
        var night: Period?
    }

    private static func makeDays(_ periods: [Period], issued: Date, calendar: Calendar) -> PlacesForecast.Daily {
        let weekdays = ["sunday", "monday", "tuesday", "wednesday", "thursday", "friday", "saturday"]
        var date = calendar.startOfDay(for: issued)
        var days: [Day] = []
        for period in periods {
            guard let name = period.period?.value?.en?.lowercased(),
                  let weekday = weekdays.firstIndex(where: { name.hasPrefix($0) }) else { continue }
            let distance = (weekday + 1 - calendar.component(.weekday, from: date) + 7) % 7
            guard let periodDate = calendar.date(byAdding: .day, value: distance, to: date) else { continue }
            date = periodDate
            if days.last?.date != date { days.append(Day(date: date)) }
            let index = days.count - 1
            if period.isNight { days[index].night = period } else { days[index].daylight = period }
        }
        let missing = [Double?](repeating: nil, count: days.count)
        let missingTimes = [Int?](repeating: nil, count: days.count)
        return PlacesForecast.Daily(
            time: days.map { epoch($0.date) }, high: days.map { $0.daylight?.high ?? $0.night?.high },
            low: days.map { $0.night?.low ?? $0.daylight?.low },
            code: days.map { conditionCode(($0.daylight ?? $0.night)?.abbreviatedForecast?.textSummary?.en) },
            precipitation: days.map { [$0.daylight?.precipitationChance, $0.night?.precipitationChance].compactMap { $0 }.max() },
            sunrise: missingTimes, sunset: missingTimes, daylight: missing,
            moonrise: missingTimes, moonset: missingTimes, moonPhase: missing,
            windMax: days.map { dayWind($0)?.speed?.number }, windDirection: days.map { compassDegrees(dayWind($0)?.direction?.en) },
            uvMax: days.map { $0.daylight?.uv?.index?.en.flatMap(Double.init) },
            forecastSummaries: days.map {
                DailyForecastText.cleaned(($0.daylight ?? $0.night)?.textSummary?.en)
            },
            forecastConditions: days.map {
                DailyForecastText.cleaned(($0.daylight ?? $0.night)?.abbreviatedForecast?.textSummary?.en)
            })
    }

    private static func dayWind(_ day: Day) -> Period.Winds.Segment? {
        [day.daylight?.strongestWind, day.night?.strongestWind].compactMap { $0 }
            .max { ($0.speed?.number ?? 0) < ($1.speed?.number ?? 0) }
    }

    private static func makeHours(_ hours: [Hour], at location: ForecastLocation,
                                  formatter: ISO8601DateFormatter) -> PlacesForecast.Hourly {
        let dated: [(time: Int, hour: Hour)] = hours.compactMap { hour in
            hour.timestamp.flatMap(formatter.date(from:)).map { (epoch($0), hour) }
        }.sorted { $0.time < $1.time }
        let missing = [Double?](repeating: nil, count: dated.count)
        return PlacesForecast.Hourly(
            time: dated.map(\.time), temperature: dated.map { $0.hour.temperature?.number },
            code: dated.map { conditionCode($0.hour.condition?.en) },
            precipitation: dated.map { $0.hour.lop?.number }, cloudCover: missing,
            visibility: missing, isDay: dated.map { dayFlag(at: Date(timeIntervalSince1970: Double($0.time)), location: location) },
            wind: dated.map { $0.hour.wind?.speed?.number }, windDirection: dated.map { $0.hour.wind?.degrees },
            humidity: nil, dewPoint: nil, pressure: nil, uvIndex: dated.map { $0.hour.uv?.index?.number })
    }

    private static func epoch(_ date: Date) -> Int { Int(date.timeIntervalSince1970) }

    private static func compassDegrees(_ direction: String?) -> Double? {
        guard let direction, let index = compass.firstIndex(of: direction) else { return nil }
        return Double(index) * 22.5
    }

    private static func dayFlag(at time: Date, location: ForecastLocation) -> Int {
        SolarPosition.altitude(at: time, latitude: location.latitude, longitude: location.longitude) >= -0.833 ? 1 : 0
    }

    private static func conditionCode(_ condition: String?) -> Int? {
        guard let text = condition?.lowercased() else { return nil }
        if text.contains("thunder") { return 95 }
        if text.contains("freezing") || text.contains("ice pellets") || text.contains("sleet") { return 66 }
        if text.contains("snow") || text.contains("flurr") || text.contains("blizzard") { return 71 }
        if text.contains("showers") { return 80 }
        if text.contains("drizzle") { return 51 }
        if text.contains("rain") { return 61 }
        if text.contains("fog") || text.contains("mist") { return 45 }
        if text == "cloudy" || text.contains("overcast") || text.contains("mostly cloudy") { return 3 }
        if text.contains("cloud") || text.contains("sun and") || text.contains("clearing") { return 2 }
        if ["mainly sunny", "mainly clear", "mostly sunny", "mostly clear"].contains(text) { return 1 }
        if ["sunny", "clear"].contains(text) { return 0 }
        return nil
    }
}
