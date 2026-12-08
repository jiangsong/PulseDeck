import Foundation

enum WeatherProvider: String, CaseIterable, Identifiable, Sendable {
    case automatic, openMeteo, environmentCanada, appleWeather, chinaWeather, xweather, accuWeather, willyWeather

    static let defaultsKey = "PulseDeck.Weather.provider"

    var id: Self { self }

    var label: String {
        switch self {
        case .automatic: return "Automatic (by location)"
        case .openMeteo: return "Open-Meteo"
        case .environmentCanada: return "Environment Canada"
        case .appleWeather: return "Apple Weather"
        case .chinaWeather: return "China Meteorological Administration"
        case .xweather: return "Xweather"
        case .accuWeather: return "AccuWeather"
        case .willyWeather: return "WillyWeather"
        }
    }

    var attribution: String {
        switch self {
        case .automatic: return "Automatic (by location)"
        case .openMeteo: return "Forecast by Open-Meteo"
        case .environmentCanada: return "Data Source: Environment and Climate Change Canada"
        case .appleWeather: return "Apple Weather"
        case .chinaWeather: return "Weather data by China Meteorological Administration"
        case .xweather: return "Powered by Vaisala Xweather"
        case .accuWeather: return "AccuWeather"
        case .willyWeather: return "WillyWeather · Bureau of Meteorology"
        }
    }

    var attributionURL: URL? {
        switch self {
        case .automatic: return nil
        case .openMeteo: return URL(string: "https://open-meteo.com/")!
        case .environmentCanada: return URL(string: "https://eccc-msc.github.io/open-data/licence/readme_en/")!
        case .appleWeather: return URL(string: "https://developer.apple.com/weatherkit/")!
        case .chinaWeather: return URL(string: "https://weather.cma.cn/")!
        case .xweather: return URL(string: "https://www.xweather.com/")!
        case .accuWeather: return AccuWeather.attributionURL
        case .willyWeather: return WillyWeather.bureauURL
        }
    }

    static func selection(in defaults: UserDefaults) -> Self {
        defaults.string(forKey: defaultsKey).flatMap(Self.init(rawValue:)) ?? .automatic
    }

    static func automaticForecast<Value>(
        at location: ForecastLocation,
        load: (Self) async throws -> Value
    ) async throws -> (provider: Self, value: Value) {
        let regional: [Self]
        switch location.countryCode {
        case "CA": regional = [.environmentCanada]
        case "CN": regional = [.chinaWeather]
        default: regional = []
        }
        for provider in regional {
            do {
                return try await (provider, load(provider))
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                try Task.checkCancellation()
            }
        }
        return try await (.openMeteo, load(.openMeteo))
    }

    func forecast(at location: ForecastLocation, allowKeychainInteraction: Bool = true) async throws -> PlacesForecast {
        switch self {
        case .automatic:
            let resolved = try await Self.automaticForecast(at: location) { provider in
                try await provider.forecast(at: location, allowKeychainInteraction: false)
            }
            var forecast = resolved.value
            forecast.resolvedProvider = resolved.provider
            return forecast
        case .openMeteo: return try await PlacesForecast.load(location)
        case .environmentCanada: return try await EnvironmentCanadaWeather.load(location)
        case .appleWeather: return try await AppleWeather.load(location)
        case .chinaWeather: return try await ChinaWeather.forecast(at: location)
        case .xweather: return try await Xweather.load(location)
        case .accuWeather:
            guard AccuWeather.logoURL != nil else { throw AccuWeather.Failure.missingLogo }
            return try await AccuWeather.load(location)
        case .willyWeather:
            guard WillyWeather.hasAttribution else { throw WillyWeather.Failure.missingAttribution }
            return try await WillyWeather.load(location, allowKeychainInteraction: allowKeychainInteraction)
        }
    }

    func menuWeather(at location: ForecastLocation, now: Date,
                     allowKeychainInteraction: Bool = true) async throws -> WeatherMenuReading {
        switch self {
        case .automatic:
            let resolved = try await Self.automaticForecast(at: location) { provider in
                try await provider.menuWeather(at: location, now: now, allowKeychainInteraction: false)
            }
            var reading = resolved.value
            reading.resolvedProvider = resolved.provider
            return reading
        case .openMeteo: return try await PlacesForecast.loadMenuWeather(location, now: now)
        case .appleWeather: return try await AppleWeather.menuWeather(location, now: now)
        case .xweather: return try await Xweather.menuWeather(location, now: now)
        case .accuWeather:
            guard AccuWeather.logoURL != nil else { throw AccuWeather.Failure.missingLogo }
            return try await AccuWeather.menuWeather(location, now: now)
        case .chinaWeather:
            let forecast = try await ChinaWeather.forecast(at: location, includeShortRange: false)
            return WeatherMenuReading(forecast: forecast, now: now, timeZone: forecast.dailyTimeZone ?? location.timeZone)
        case .environmentCanada, .willyWeather:
            let forecast = try await forecast(at: location, allowKeychainInteraction: allowKeychainInteraction)
            return WeatherMenuReading(forecast: forecast, now: now, timeZone: location.timeZone)
        }
    }

    func alertForecast(at location: ForecastLocation) async throws -> WeatherAlertForecast {
        if self == .automatic {
            let resolved = try await Self.automaticForecast(at: location) { try await $0.alertForecast(at: location) }
            return .init(current: resolved.value.current, daily: resolved.value.daily,
                         timeZone: resolved.value.timeZone, resolvedProvider: resolved.provider)
        }
        if self == .chinaWeather {
            return try await WeatherAlertForecast(ChinaWeather.forecast(at: location, includeShortRange: false))
        }
        if self == .accuWeather {
            guard AccuWeather.logoURL != nil else { throw AccuWeather.Failure.missingLogo }
            return try await AccuWeather.alertForecast(location)
        }
        return try await WeatherAlertForecast(forecast(at: location))
    }
}
