import SwiftUI

enum MoonMenuPreference {
    static let clockKey = "menuClockMoonPhase"
    static let astronomyKey = "menuAstronomyMoonPhase"
}

struct MoonMenuStatus: View {
    @ObservedObject var locationProvider: WeatherLocationProvider
    @AppStorage(PlacesPreferences.placesKey) private var places = Data()
    @AppStorage(PlacesPreferences.selectionKey) private var selection = ""
    var style: StatusStyle = .icon

    var body: some View {
        let place = selection == PlacesPreferences.currentLocationID
            ? locationProvider.place
            : PlacesPreferences.selectedPlace(in: PlacesPreferences.places(from: places), id: selection)
        TimelineView(.everyMinute) { context in
            MoonMenuReading(position: place?.forecastLocation.map { LunarPosition.at(context.date, location: $0) },
                            style: style)
        }
    }
}

struct MoonMenuReading: View {
    let position: LunarPosition?
    let style: StatusStyle

    var body: some View {
        let percent = position?.illuminatedFraction.formatted(.percent.precision(.fractionLength(0)))
        HStack(spacing: 4) {
            if style != .value {
                if let position {
                    MoonPhaseGlyph(fraction: position.illuminatedFraction,
                                   limbAngle: position.limbAngle ?? (position.phase < 0.5 ? .pi / 2 : -.pi / 2))
                } else {
                    Image(systemName: "moon")
                }
            }
            if style != .icon { Text(percent ?? "—").menuBarText().monospacedDigit() }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Moon phase")
        .accessibilityValue(percent.map { $0 + " illuminated" } ?? "Location unavailable")
    }
}

struct MoonPhaseGlyph: View {
    let fraction: Double
    let limbAngle: Double

    var body: some View {
        Canvas { context, size in
            let bounds = CGRect(origin: .zero, size: size).insetBy(dx: 0.5, dy: 0.5)
            context.fill(Self.illuminatedPath(in: bounds, fraction: fraction, limbAngle: limbAngle), with: .foreground)
            context.stroke(Path(ellipseIn: bounds), with: .foreground, lineWidth: 1)
        }
        .frame(width: 15, height: 15)
    }

    static func illuminatedPath(in bounds: CGRect, fraction: Double, limbAngle: Double) -> Path {
        if fraction <= 0 { return Path() }
        if fraction >= 1 { return Path(ellipseIn: bounds) }

        // The terminator is an ellipse with the same poles as the outer limb.
        let rotation = limbAngle - .pi / 2
        let terminatorScale = 1 - 2 * fraction
        let cosRotation = cos(rotation)
        let sinRotation = sin(rotation)
        func point(_ angle: Double, scale: Double) -> CGPoint {
            let x = cos(angle) * scale * bounds.width / 2
            let y = sin(angle) * bounds.height / 2
            return CGPoint(x: bounds.midX + x * cosRotation - y * sinRotation,
                           y: bounds.midY + x * sinRotation + y * cosRotation)
        }
        let segments = 24
        func angle(_ step: Int) -> Double { .pi * (Double(step) / Double(segments) - 0.5) }
        return Path { path in
            path.move(to: point(angle(0), scale: 1))
            for step in 1...segments { path.addLine(to: point(angle(step), scale: 1)) }
            for step in (0..<segments).reversed() {
                path.addLine(to: point(angle(step), scale: terminatorScale))
            }
            path.closeSubpath()
        }
    }
}
