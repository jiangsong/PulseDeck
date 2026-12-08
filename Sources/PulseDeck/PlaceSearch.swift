import Foundation

struct PlaceSearchMatch: Decodable, Identifiable, Sendable {
    let id: Int
    let name: String
    let latitude: Double
    let longitude: Double
    let timezone: String?
    let admin1: String?
    let country: String?
    let countryCode: String?
    let featureCode: String?

    enum CodingKeys: String, CodingKey {
        case id, name, latitude, longitude, timezone, admin1, country
        case countryCode = "country_code"
        case featureCode = "feature_code"
    }

    var subtitle: String {
        [featureCode == "AIRP" ? "Airport" : nil, admin1, country]
            .compactMap { $0 }
            .filter { !$0.isEmpty && $0 != name }
            .joined(separator: ", ")
    }
}

enum PlaceSearch {
    static func requestURL(query: String, language: String) -> URL {
        var components = URLComponents()
        components.scheme = "https"
        components.host = "geocoding-api.open-meteo.com"
        components.path = "/v1/search"
        components.queryItems = [
            .init(name: "name", value: query),
            .init(name: "language", value: language),
            .init(name: "count", value: "8")
        ]
        return components.url!
    }

    static func load(
        _ query: String,
        language: String = Locale.current.language.languageCode?.identifier ?? "en"
    ) async throws -> [PlaceSearchMatch] {
        let query = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard query.count >= 2 else { return [] }
        let matches = try decode(await PlacesForecast.fetch(requestURL(query: query, language: language)))
        if matches.isEmpty && language != "zh" && query.range(of: #"\p{Han}"#, options: .regularExpression) != nil {
            try Task.checkCancellation()
            return try decode(await PlacesForecast.fetch(requestURL(query: query, language: "zh")))
        }
        return matches
    }

    static func decode(_ data: Data) throws -> [PlaceSearchMatch] {
        struct Response: Decodable { let results: [PlaceSearchMatch]? }
        let response = try JSONDecoder().decode(Response.self, from: data)
        var seen = Set<Int>()
        return (response.results ?? []).filter { match in
            guard let zone = match.timezone, TimeZone(identifier: zone) != nil else { return false }
            return !match.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                && (-90...90).contains(match.latitude)
                && (-180...180).contains(match.longitude)
                && seen.insert(match.id).inserted
        }
    }
}
