import Foundation
import NotificationDelivery

struct WeatherAdvisory: Decodable, Sendable {
    let id: String
    let event: String
    let headline: String?
    let senderName: String?
    let sent: Date
    let expires: Date
    let ends: Date?
    private let status: String
    private let messageType: String
    private let sourceURL: String

    private enum CodingKeys: String, CodingKey {
        case id, event, headline, senderName, sent, expires, ends, status, messageType
        case sourceURL = "@id"
    }

    var validUntil: Date { min(expires, ends ?? expires) }

    func isActive(at date: Date) -> Bool {
        status == "Actual" && ["Alert", "Update"].contains(messageType)
            && sent <= date && date < validUntil
    }

    var officialURL: URL? { WeatherAlertLink.validated(sourceURL) }
}

enum NWSWeatherAdvisories {
    enum Failure: LocalizedError {
        case invalidCoordinates, outsideCoverage, service(Int)

        var errorDescription: String? {
            switch self {
            case .invalidCoordinates: "The weather alert location has invalid coordinates."
            case .outsideCoverage: "This location is outside the National Weather Service alert coverage area."
            case .service(let status): "The National Weather Service could not return weather alerts (HTTP \(status))."
            }
        }
    }

    private struct Response: Decodable {
        struct Feature: Decodable {
            let properties: WeatherAdvisory
        }

        let features: [Feature]
    }

    private struct Problem: Decodable {
        let detail: String?
    }

    static func request(latitude: Double, longitude: Double) throws -> URLRequest {
        guard (-90...90).contains(latitude), (-180...180).contains(longitude) else {
            throw Failure.invalidCoordinates
        }
        var components = URLComponents()
        components.scheme = "https"
        components.host = "api.weather.gov"
        components.path = "/alerts/active"
        let locale = Locale(identifier: "en_US_POSIX")
        let point = String(format: "%.4f,%.4f", locale: locale, latitude, longitude)
        components.queryItems = [URLQueryItem(name: "point", value: point)]
        guard let url = components.url else { throw Failure.invalidCoordinates }
        var request = URLRequest(url: url, timeoutInterval: 20)
        request.setValue("PulseDeck/0.1 (local.pulsedeck.monitor)", forHTTPHeaderField: "User-Agent")
        request.setValue("application/geo+json", forHTTPHeaderField: "Accept")
        return request
    }

    static func load(latitude: Double, longitude: Double) async throws -> [WeatherAdvisory] {
        let request = try request(latitude: latitude, longitude: longitude)
        let (data, response) = try await URLSession.shared.data(for: request)
        guard let http = response as? HTTPURLResponse else { throw URLError(.badServerResponse) }
        return try decode(data, status: http.statusCode, now: .now)
    }

    static func decode(_ data: Data, status: Int, now: Date) throws -> [WeatherAdvisory] {
        guard status == 200 else {
            if status == 400,
               let detail = (try? JSONDecoder().decode(Problem.self, from: data))?.detail,
               detail.localizedCaseInsensitiveContains("out of bounds") {
                throw Failure.outsideCoverage
            }
            throw Failure.service(status)
        }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let advisories = try decoder.decode(Response.self, from: data).features.map(\.properties)
        var seen: Set<String> = []
        return advisories
            .filter { $0.isActive(at: now) && $0.officialURL != nil && !$0.event.isEmpty }
            .sorted { $0.sent > $1.sent }
            .filter { seen.insert($0.id).inserted }
    }
}
