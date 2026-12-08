import CoreLocation
import Foundation
import Security
import WeatherKit

enum AppleWeather {
    enum Failure: LocalizedError {
        case signingRequired

        var errorDescription: String? {
            String(localized: "Apple Weather requires a WeatherKit-enabled build of PulseDeck.")
        }
    }

    static var isEntitled: Bool {
        guard let task = SecTaskCreateFromSelf(nil) else { return false }
        return SecTaskCopyValueForEntitlement(task, "com.apple.developer.weatherkit" as CFString, nil) as? Bool == true
    }

    static func load(_ location: ForecastLocation) async throws -> PlacesForecast {
        let coordinate = try coordinate(for: location)
        let service = WeatherService.shared
        let (current, hourly, daily) = try await service.weather(for: coordinate, including: .current, .hourly, .daily)
        let source = try await service.attribution
        return try forecast(current: current, hours: hourly.forecast, days: daily.forecast, at: location,
                            attribution: .init(legalURL: source.legalPageURL, lightMarkURL: source.combinedMarkLightURL,
                                               darkMarkURL: source.combinedMarkDarkURL))
    }

    static func menuWeather(_ location: ForecastLocation, now: Date) async throws -> WeatherMenuReading {
        let coordinate = try coordinate(for: location)
        let (current, daily) = try await WeatherService.shared.weather(for: coordinate, including: .current, .daily)
        let bounds = WeatherMenuReading.DailyTemperatures(time: daily.forecast.map { epoch($0.date) },
                                                         high: daily.forecast.map { celsius($0.highTemperature) },
                                                         low: daily.forecast.map { celsius($0.lowTemperature) })
        return .init(current: conditions(current), today: bounds.bounds(at: now, in: location.timeZone))
    }

    private static func coordinate(for location: ForecastLocation) throws -> CLLocation {
        guard isEntitled else { throw Failure.signingRequired }
        let coordinate = CLLocationCoordinate2D(latitude: location.latitude, longitude: location.longitude)
        guard CLLocationCoordinate2DIsValid(coordinate) else { throw URLError(.badURL) }
        return CLLocation(latitude: location.latitude, longitude: location.longitude)
    }

    static func forecast(current: CurrentWeather, hours: [HourWeather], days: [DayWeather],
                         at location: ForecastLocation, attribution: PlacesForecast.SourceAttribution) throws -> PlacesForecast {
        let hourly = PlacesForecast.Hourly(
            time: hours.map { epoch($0.date) },
            temperature: hours.map { celsius($0.temperature) },
            code: Array(repeating: nil, count: hours.count),
            precipitation: hours.map { percent($0.precipitationChance) },
            cloudCover: hours.map { percent($0.cloudCover) },
            visibility: hours.map { $0.visibility.converted(to: .meters).value },
            isDay: hours.map { $0.isDaylight ? 1 : 0 },
            wind: hours.map { $0.wind.speed.converted(to: .kilometersPerHour).value },
            windDirection: hours.map { $0.wind.direction.converted(to: .degrees).value },
            humidity: hours.map { percent($0.humidity) },
            dewPoint: hours.map { celsius($0.dewPoint) },
            pressure: hours.map { $0.pressure.converted(to: .hectopascals).value },
            uvIndex: hours.map { Double($0.uvIndex.value) },
            precipitationMillimeters: hours.map { $0.precipitationAmount.converted(to: .millimeters).value },
            snowfallCentimeters: hours.map { hour in
                if #available(macOS 15.0, *) {
                    return hour.snowfallAmount.converted(to: .centimeters).value
                }
                return nil
            },
            providerLabels: hours.map { .init(name: $0.condition.description, symbol: $0.symbolName) })
        let daily = PlacesForecast.Daily(
            time: days.map { epoch($0.date) },
            high: days.map { celsius($0.highTemperature) },
            low: days.map { celsius($0.lowTemperature) },
            code: Array(repeating: nil, count: days.count),
            precipitation: days.map { percent($0.precipitationChance) },
            sunrise: days.map { $0.sun.sunrise.map(epoch) },
            sunset: days.map { $0.sun.sunset.map(epoch) },
            daylight: days.map { day in
                guard let sunrise = day.sun.sunrise, let sunset = day.sun.sunset, sunset > sunrise else { return nil }
                return sunset.timeIntervalSince(sunrise)
            },
            moonrise: days.map { $0.moon.moonrise.map(epoch) },
            moonset: days.map { $0.moon.moonset.map(epoch) },
            moonPhase: days.map { phase($0.moon.phase) },
            windMax: days.map { day in
                if #available(macOS 15.0, *) {
                    return day.highWindSpeed?.converted(to: .kilometersPerHour).value
                }
                return nil
            },
            windDirection: days.map { $0.wind.direction.converted(to: .degrees).value },
            uvMax: days.map { Double($0.uvIndex.value) },
            precipitationMillimeters: days.map { day in
                if #available(macOS 15.0, *) {
                    return day.precipitationAmountByType.precipitation.converted(to: .millimeters).value
                }
                return day.precipitationAmount.converted(to: .millimeters).value
            },
            snowfallCentimeters: days.map { day in
                if #available(macOS 15.0, *) {
                    return day.precipitationAmountByType.snowfallAmount.amount.converted(to: .centimeters).value
                }
                return day.snowfallAmount.converted(to: .centimeters).value
            },
            providerLabels: days.map { .init(name: $0.condition.description, symbol: $0.symbolName) })
        try hourly.validate()
        try daily.validate()
        return .init(current: conditions(current), hourly: hourly, daily: daily,
                     utcOffsetSeconds: location.timeZone.secondsFromGMT(for: current.date),
                     sourceAttribution: attribution, dailyTimeZone: location.timeZone)
    }

    private static func conditions(_ reading: CurrentWeather) -> PlacesForecast.Current {
        .init(time: epoch(reading.date), temperature: celsius(reading.temperature),
              feelsLike: celsius(reading.apparentTemperature), code: nil,
              humidity: percent(reading.humidity), wind: reading.wind.speed.converted(to: .kilometersPerHour).value,
              windDirection: reading.wind.direction.converted(to: .degrees).value, dewPoint: celsius(reading.dewPoint),
              pressure: reading.pressure.converted(to: .hectopascals).value,
              visibility: reading.visibility.converted(to: .meters).value, uvIndex: Double(reading.uvIndex.value),
              isDay: reading.isDaylight ? 1 : 0,
              providerLabel: .init(name: reading.condition.description, symbol: reading.symbolName))
    }

    private static func epoch(_ date: Date) -> Int { Int(date.timeIntervalSince1970) }

    private static func celsius(_ value: Measurement<UnitTemperature>) -> Double {
        value.converted(to: .celsius).value
    }

    private static func percent(_ value: Double) -> Double? {
        (0...1).contains(value) ? 100 * value : nil
    }

    private static func phase(_ phase: WeatherKit.MoonPhase) -> Double? {
        switch phase {
        case .new: return 0
        case .waxingCrescent: return 0.125
        case .firstQuarter: return 0.25
        case .waxingGibbous: return 0.375
        case .full: return 0.5
        case .waningGibbous: return 0.625
        case .lastQuarter: return 0.75
        case .waningCrescent: return 0.875
        @unknown default: return nil
        }
    }
}
