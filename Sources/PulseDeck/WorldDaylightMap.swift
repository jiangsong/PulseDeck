import SwiftUI

struct ISSPosition: Decodable {
    let id: Int
    let latitude: Double
    let longitude: Double
    let timestamp: TimeInterval

    var coordinates: SolarPosition.Coordinates {
        .init(latitude: latitude, longitude: longitude)
    }

    func isCurrent(at date: Date) -> Bool {
        id == 25544 && (-90...90).contains(latitude) && (-180...180).contains(longitude)
            && (-30...90).contains(date.timeIntervalSince1970 - timestamp)
    }

    static func load() async throws -> Self {
        let url = URL(string: "https://api.wheretheiss.at/v1/satellites/25544")!
        let request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 12)
        let (data, response) = try await URLSession.shared.data(for: request)
        guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
            throw URLError(.badServerResponse)
        }
        return try JSONDecoder().decode(Self.self, from: data)
    }
}

struct WorldDaylightMap: View {
    let location: ForecastLocation

    @State private var station: ISSPosition?
    @State private var fetchedStation = false

    var body: some View {
        TimelineView(.periodic(from: .now, by: 15)) { timeline in
            let freshStation = station.flatMap { $0.isCurrent(at: timeline.date) ? $0 : nil }
            SunlightMap(location: location, date: timeline.date, station: freshStation,
                        stationUnavailable: fetchedStation && freshStation == nil)
        }
        .task {
            while !Task.isCancelled {
                let reading = try? await ISSPosition.load()
                guard !Task.isCancelled else { return }
                if let reading, reading.isCurrent(at: .now) { station = reading }
                fetchedStation = true
                do { try await Task.sleep(for: .seconds(30)) } catch { return }
            }
        }
    }
}

struct SunlightMap: View {
    let location: ForecastLocation
    let date: Date
    let station: ISSPosition?
    var stationUnavailable = false

    private let sunColor = Color(red: 1, green: 0.76, blue: 0.30)
    private let placeColor = Color(red: 0.34, green: 0.81, blue: 0.88)
    private let stationColor = Color(red: 0.83, green: 0.71, blue: 0.99)

    var body: some View {
        let sun = SolarPosition.subsolarPoint(at: date)
        let place = SolarPosition.Coordinates(latitude: location.latitude, longitude: location.longitude)
        VStack(alignment: .leading, spacing: 6) {
            Text("Daylight map").font(.callout.weight(.semibold))
            Canvas { context, size in
                context.fill(Path(CGRect(origin: .zero, size: size)), with: .color(Color(red: 0.20, green: 0.38, blue: 0.53)))
                context.fill(Self.land.applying(CGAffineTransform(scaleX: size.width, y: size.height)),
                             with: .color(Color(red: 0.46, green: 0.60, blue: 0.57)), style: FillStyle(eoFill: true))
                for (limit, opacity) in [(-0.833, 0.24), (-6.0, 0.26), (-12.0, 0.25), (-18.0, 0.24)] {
                    let shade = DaylightProjection.shadow(sun: sun, below: limit, size: size)
                    context.fill(shade, with: .color(Color(red: 0.02, green: 0.06, blue: 0.14).opacity(opacity)),
                                 style: FillStyle(antialiased: false))
                }
                marker(context, point: DaylightProjection.point(sun, in: size), color: sunColor)
                marker(context, point: DaylightProjection.point(place, in: size), color: placeColor)
                if let station {
                    marker(context, point: DaylightProjection.point(station.coordinates, in: size),
                           color: stationColor, diamond: true)
                }
            }
            .aspectRatio(2, contentMode: .fit)
            .clipShape(RoundedRectangle(cornerRadius: 6))
            .accessibilityLabel("World map of daylight, twilight and darkness")
            .accessibilityAddTraits(.isImage)
            HStack(spacing: 10) {
                legend("Sun", icon: "circle.fill", color: sunColor)
                legend("Selected location", icon: "circle.fill", color: placeColor)
                if station != nil {
                    Link(destination: URL(string: "https://wheretheiss.at/")!) {
                        legend("ISS", icon: "diamond.fill", color: stationColor)
                    }
                    .accessibilityLabel("International Space Station position by Where the ISS at")
                } else if stationUnavailable {
                    Text("ISS unavailable").foregroundStyle(.secondary)
                }
            }
            .font(.caption2)
        }
    }

    private func legend(_ label: LocalizedStringKey, icon: String, color: Color) -> some View {
        Label {
            Text(label)
        } icon: {
            Image(systemName: icon).foregroundStyle(color)
        }
    }

    private func marker(_ context: GraphicsContext, point: CGPoint, color: Color, diamond: Bool = false) {
        let radius: CGFloat = diamond ? 5 : 4
        let path: Path
        if diamond {
            path = Path { shape in
                shape.move(to: CGPoint(x: point.x, y: point.y - radius))
                shape.addLine(to: CGPoint(x: point.x + radius, y: point.y))
                shape.addLine(to: CGPoint(x: point.x, y: point.y + radius))
                shape.addLine(to: CGPoint(x: point.x - radius, y: point.y))
                shape.closeSubpath()
            }
        } else {
            path = Path(ellipseIn: CGRect(x: point.x - radius, y: point.y - radius, width: 2 * radius, height: 2 * radius))
        }
        context.fill(path, with: .color(color))
        context.stroke(path, with: .color(.black.opacity(0.75)), lineWidth: 1)
    }

    static let land: Path = {
        let resource = Bundle.main.url(forResource: "Land", withExtension: "json", subdirectory: "WorldMap")
        #if SWIFT_PACKAGE
        let url = resource ?? Bundle.module.url(forResource: "Land", withExtension: "json", subdirectory: "WorldMap")
        #else
        let url = resource
        #endif
        guard let url, let data = try? Data(contentsOf: url),
              let polygons = try? JSONDecoder().decode([[[[Double]]]].self, from: data) else { return Path() }
        return Path { path in
            for polygon in polygons {
                for ring in polygon where ring.count >= 4 && ring.allSatisfy({ $0.count == 2 }) {
                    let points = ring.map { DaylightProjection.point(.init(latitude: $0[1], longitude: $0[0]), in: CGSize(width: 1, height: 1)) }
                    path.addLines(points)
                    path.closeSubpath()
                }
            }
        }
    }()
}

enum DaylightProjection {
    static func point(_ coordinate: SolarPosition.Coordinates, in size: CGSize) -> CGPoint {
        CGPoint(x: (coordinate.longitude + 180) / 360 * size.width,
                y: (90 - coordinate.latitude) / 180 * size.height)
    }

    static func shadow(sun: SolarPosition.Coordinates, below altitude: Double, size: CGSize) -> Path {
        let radians = Double.pi / 180
        let limit = sin(altitude * radians)
        let declination = sun.latitude * radians
        let (sinDeclination, cosDeclination) = (sin(declination), cos(declination))
        let height = size.height / 180
        return Path { path in
            for row in 0..<180 {
                let latitude = (89.5 - Double(row)) * radians
                let edge = (limit - sin(latitude) * sinDeclination) / (cos(latitude) * cosDeclination)
                guard edge > -1 else { continue }
                func shade(from west: Double, to east: Double) {
                    guard east > west else { return }
                    path.addRect(CGRect(x: (west + 180) / 360 * size.width, y: Double(row) * height,
                                        width: (east - west) / 360 * size.width, height: height))
                }
                if edge >= 1 {
                    shade(from: -180, to: 180)
                    continue
                }
                let span = acos(edge) / radians
                var last = -180.0
                // The lit interval may wrap across the date line.
                for offset in [-360.0, 0, 360] {
                    let west = max(-180, sun.longitude - span + offset)
                    let east = min(180, sun.longitude + span + offset)
                    guard east > west else { continue }
                    shade(from: last, to: west)
                    last = east
                }
                shade(from: last, to: 180)
            }
        }
    }
}
