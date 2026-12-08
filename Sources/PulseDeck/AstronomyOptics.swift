import Foundation

struct AstronomyOptics: Sendable {
    struct Reading: Sendable {
        let date: Date
        let seeing: Int?
        let transparency: Int?
        let cloudBand: Int?

        var cloudDescription: String? {
            guard let cloudBand, (1...9).contains(cloudBand) else { return nil }
            let boundaries = [0, 6, 19, 31, 44, 56, 69, 81, 94, 100].map {
                (Double($0) / 100).formatted(.percent)
            }
            return "\(boundaries[cloudBand - 1])–\(boundaries[cloudBand])"
        }

        var seeingDescription: String? {
            seeing.map(AstronomyOptics.seeingDescription)
        }

        var transparencyDescription: String? {
            transparency.map(AstronomyOptics.transparencyDescription)
        }
    }

    struct NightStatistic {
        let typical: String
        let best: String
        let bestWindow: DateInterval
    }

    private static let sampleRadius: TimeInterval = 90 * 60
    let readings: [Reading]

    static func load(_ location: ForecastLocation) async throws -> Self {
        var endpoint = URLComponents()
        endpoint.scheme = "https"
        endpoint.host = "www.7timer.info"
        endpoint.path = "/bin/api.pl"
        endpoint.queryItems = [
            .init(name: "lon", value: String(location.longitude)),
            .init(name: "lat", value: String(location.latitude)),
            .init(name: "product", value: "astro"),
            .init(name: "output", value: "json")
        ]
        guard let url = endpoint.url else { throw URLError(.badURL) }
        return try decode(await PlacesForecast.fetch(url))
    }

    static func decode(_ data: Data) throws -> Self {
        struct Response: Decodable {
            struct Sample: Decodable {
                let timepoint: Int
                let seeing: Int?
                let transparency: Int?
                let cloudcover: Int?
            }

            let product: String
            let cycle: String
            let dataseries: [Sample]

            enum CodingKeys: String, CodingKey {
                case product, dataseries
                case cycle = "init"
            }
        }

        let response = try JSONDecoder().decode(Response.self, from: data)
        let dateFormat = DateFormatter()
        dateFormat.locale = Locale(identifier: "en_US_POSIX")
        dateFormat.calendar = Calendar(identifier: .gregorian)
        dateFormat.timeZone = .gmt
        dateFormat.dateFormat = "yyyyMMddHH"
        guard response.product == "astro",
              let start = dateFormat.date(from: response.cycle),
              dateFormat.string(from: start) == response.cycle else { throw ForecastError.invalidTimeline }

        let offsets = response.dataseries.map(\.timepoint)
        try ForecastError.check(offsets, counts: [])
        guard offsets.allSatisfy({ (3...72).contains($0) && $0.isMultiple(of: 3) }) else {
            throw ForecastError.invalidTimeline
        }
        return Self(readings: response.dataseries.map { sample in
            Reading(date: start.addingTimeInterval(Double(sample.timepoint) * 3_600),
                    seeing: Self.validBand(sample.seeing), transparency: Self.validBand(sample.transparency),
                    cloudBand: sample.cloudcover)
        })
    }

    func reading(at date: Date) -> Reading? {
        guard let first = readings.first, let last = readings.last,
              (first.date...last.date).contains(date),
              let nearest = readings.min(by: {
                  abs($0.date.timeIntervalSince(date)) < abs($1.date.timeIntervalSince(date))
              }),
              abs(nearest.date.timeIntervalSince(date)) <= Self.sampleRadius else { return nil }
        return nearest
    }

    func nightStatistics(in darkness: AstronomyNight.Darkness, after now: Date)
        -> (seeing: NightStatistic?, transparency: NightStatistic?) {
        guard let first = readings.first, let last = readings.last else { return (nil, nil) }
        let portions = darkness.windows.flatMap { window in
            readings.compactMap { reading -> (Reading, DateInterval)? in
                let start = max(now, window.start, first.date, reading.date.addingTimeInterval(-Self.sampleRadius))
                let end = min(window.end, last.date, reading.date.addingTimeInterval(Self.sampleRadius))
                guard start < end else { return nil }
                return (reading, DateInterval(start: start, end: end))
            }
        }
        func statistic(_ keyPath: KeyPath<Reading, Int?>, describe: (Int) -> String) -> NightStatistic? {
            let rated: [(band: Int, window: DateInterval)] = portions.compactMap { reading, window in
                guard let band = reading[keyPath: keyPath] else { return nil }
                return (band, window)
            }
            let ranked = rated.sorted { lhs, rhs in
                lhs.band == rhs.band ? lhs.window.start < rhs.window.start : lhs.band < rhs.band
            }
            guard let best = ranked.first else { return nil }
            let halfway = ranked.reduce(0) { $0 + $1.window.duration } / 2
            var covered: TimeInterval = 0
            for item in ranked {
                covered += item.window.duration
                if covered > halfway {
                    return NightStatistic(typical: describe(item.band), best: describe(best.band), bestWindow: best.window)
                }
            }
            return nil
        }
        return (statistic(\.seeing, describe: Self.seeingDescription),
                statistic(\.transparency, describe: Self.transparencyDescription))
    }

    private static func seeingDescription(_ band: Int) -> String {
        bandDescription(band, boundaries: [0.5, 0.75, 1, 1.25, 1.5, 2, 2.5]) + "″"
    }

    private static func transparencyDescription(_ band: Int) -> String {
        bandDescription(band, boundaries: [0.3, 0.4, 0.5, 0.6, 0.7, 0.85, 1])
    }

    private static func validBand(_ value: Int?) -> Int? {
        guard let value, (1...8).contains(value) else { return nil }
        return value
    }

    // 7Timer! ASTRO reports ordinal bands, including two open-ended bands.
    private static func bandDescription(_ band: Int, boundaries: [Double]) -> String {
        if band == 1 { return "<\(boundaries[0].formatted())" }
        if band == 8 { return ">\(boundaries[6].formatted())" }
        return "\(boundaries[band - 2].formatted())–\(boundaries[band - 1].formatted())"
    }
}
