import Foundation

enum SevenTimerWeather {
    static func load(_ location: ForecastLocation) async throws -> PlacesForecast.Hourly {
        var url = URLComponents()
        url.scheme = "https"
        url.host = "www.7timer.info"
        url.path = "/bin/api.pl"
        url.queryItems = [
            .init(name: "lat", value: String(location.latitude)),
            .init(name: "lon", value: String(location.longitude)),
            .init(name: "product", value: "civil"), .init(name: "output", value: "json")
        ]
        guard let address = url.url else { throw URLError(.badURL) }
        let request = URLRequest(url: address, timeoutInterval: 10)
        let (data, response) = try await URLSession.shared.data(for: request)
        guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode)
        else { throw URLError(.badServerResponse) }
        return try decode(data)
    }

    static func decode(_ data: Data) throws -> PlacesForecast.Hourly {
        let response = try JSONDecoder().decode(Response.self, from: data)
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.timeZone = .gmt
        formatter.dateFormat = "yyyyMMddHH"
        guard response.product == "civil", let run = formatter.date(from: response.cycle),
              formatter.string(from: run) == response.cycle,
              response.dataseries.allSatisfy({ (3...192).contains($0.timepoint) && $0.timepoint.isMultiple(of: 3) })
        else { throw ForecastError.invalidTimeline }

        let samples = response.dataseries
        let unavailable = Array<Double?>(repeating: nil, count: samples.count)
        let hours = PlacesForecast.Hourly(
            time: samples.map { Int(run.timeIntervalSince1970) + $0.timepoint * 3600 },
            temperature: samples.map { $0.temp2m.flatMap { (-90...70).contains($0) ? $0 : nil } },
            code: samples.map(\.weatherCode), precipitation: unavailable, cloudCover: samples.map(\.cloudEstimate),
            visibility: unavailable, isDay: samples.map(\.isDay), wind: nil,
            windDirection: samples.map { $0.wind10m?.degrees },
            humidity: samples.map(\.humidity), dewPoint: nil, pressure: nil, uvIndex: nil,
            windSpeedRanges: samples.map { $0.wind10m?.range })
        try hours.validate()
        return hours
    }

    private struct Response: Decodable {
        let product, cycle: String
        let dataseries: [Reading]
        enum CodingKeys: String, CodingKey {
            case product, dataseries
            case cycle = "init"
        }
    }

    private struct Reading: Decodable {
        struct Wind: Decodable {
            let direction: String?
            let speed: Int?

            var degrees: Double? {
                let directions = ["N", "NE", "E", "SE", "S", "SW", "W", "NW"]
                return directions.firstIndex { $0 == direction }.map { Double($0 * 45) }
            }

            var range: WeatherWindRange? {
                // CIVIL reports a bin in m/s. The forecast model stores wind in km/h.
                let limits = [0.3, 3.4, 8.0, 10.8, 17.2, 24.5, 32.6]
                guard let speed, (1...8).contains(speed) else { return nil }
                if speed == 1 { return .below(limits[0] * 3.6) }
                if speed == 8 { return .above(limits[6] * 3.6) }
                return .between((limits[speed - 2] * 3.6)...(limits[speed - 1] * 3.6))
            }
        }

        let timepoint: Int
        let cloudcover: Int?
        let temp2m: Double?
        let rh2m, weather: String?
        let wind10m: Wind?

        var cloudEstimate: Double? {
            let bounds: [Double] = [0, 6, 19, 31, 44, 56, 69, 81, 94, 100]
            guard let cloudcover, (1...9).contains(cloudcover) else { return nil }
            return (bounds[cloudcover - 1] + bounds[cloudcover]) / 2
        }

        var humidity: Double? {
            guard let rh2m, rh2m.hasSuffix("%"), let value = Double(rh2m.dropLast()), (0...100).contains(value)
            else { return nil }
            return value
        }

        var isDay: Int? {
            if weather?.hasSuffix("day") == true { return 1 }
            if weather?.hasSuffix("night") == true { return 0 }
            return nil
        }

        var weatherCode: Int? {
            guard let weather else { return nil }
            let name = switch isDay {
            case 1: String(weather.dropLast(3))
            case 0: String(weather.dropLast(5))
            default: weather
            }
            return switch name {
            case "clear": 0
            case "pcloudy": 2
            case "mcloudy", "cloudy": 3
            case "humid", "fog": 45
            case "lightrain", "oshower", "ishower": 61
            case "rain": 63
            case "lightsnow": 71
            case "snow": 75
            case "rainsnow": 66
            case "ts", "tsrain": 95
            default: nil
            }
        }
    }
}
