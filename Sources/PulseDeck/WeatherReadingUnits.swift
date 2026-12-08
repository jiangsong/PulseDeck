import Foundation

enum WeatherWindRange: Equatable, Sendable {
    case below(Double)
    case between(ClosedRange<Double>)
    case above(Double)
}

enum WeatherWindUnit: String, CaseIterable {
    static let defaultsKey = "PulseDeck.Weather.windUnit"

    case kilometersPerHour = "Kilometers per hour"
    case milesPerHour = "Miles per hour"
    case metersPerSecond = "Meters per second"
    case knots = "Knots"

    func text(_ kilometersPerHour: Double?) -> String {
        guard let kilometersPerHour, kilometersPerHour.isFinite, kilometersPerHour >= 0 else { return "—" }
        let value = reading(kilometersPerHour)
        return "\(value.number) \(value.symbol)"
    }

    func text(_ range: WeatherWindRange) -> String {
        switch range {
        case .below(let limit): return "<\(text(limit))"
        case .between(let limits):
            let lower = reading(limits.lowerBound)
            let upper = reading(limits.upperBound)
            return "\(lower.number)–\(upper.number) \(upper.symbol)"
        case .above(let limit): return ">\(text(limit))"
        }
    }

    private func reading(_ kilometersPerHour: Double) -> (number: String, symbol: String) {
        let reading = Measurement(value: kilometersPerHour, unit: UnitSpeed.kilometersPerHour)
        let unit: UnitSpeed
        let digits: Int
        switch self {
        case .kilometersPerHour: (unit, digits) = (.kilometersPerHour, 0)
        case .milesPerHour: (unit, digits) = (.milesPerHour, 0)
        case .metersPerSecond: (unit, digits) = (.metersPerSecond, 1)
        case .knots: (unit, digits) = (.knots, 1)
        }
        return (reading.converted(to: unit).value.formatted(.number.precision(.fractionLength(0...digits))),
                unit.symbol)
    }
}

enum WeatherPressureUnit: String, CaseIterable {
    static let defaultsKey = "PulseDeck.Weather.pressureUnit"

    case hectopascals = "Hectopascals"
    case millibars = "Millibars"
    case inchesOfMercury = "Inches of mercury"

    func text(_ hectopascals: Double?) -> String {
        guard let hectopascals, hectopascals.isFinite, hectopascals > 0 else { return "—" }
        switch self {
        case .hectopascals:
            return weatherReadingText(hectopascals, "hPa")
        case .millibars:
            return weatherReadingText(hectopascals, "mbar")
        case .inchesOfMercury:
            let reading = Measurement(value: hectopascals, unit: UnitPressure.hectopascals)
            return weatherReadingText(reading.converted(to: .inchesOfMercury).value, "inHg", maximumDecimals: 2)
        }
    }
}

enum WeatherVisibilityUnit: String, CaseIterable {
    static let defaultsKey = "PulseDeck.Weather.visibilityUnit"

    case kilometers = "Kilometers"
    case miles = "Miles"

    func text(_ meters: Double?, useMetersForShortDistances: Bool = true) -> String {
        guard let meters, meters.isFinite, meters >= 0 else { return "—" }
        switch self {
        case .kilometers:
            if useMetersForShortDistances && meters < 1_000 { return weatherReadingText(meters, "m") }
            return weatherReadingText(meters / 1_000, "km")
        case .miles:
            let reading = Measurement(value: meters, unit: UnitLength.meters)
            return weatherReadingText(reading.converted(to: .miles).value, "mi", maximumDecimals: 2)
        }
    }
}

enum RainfallAmount: Equatable, Sendable {
    case zero
    case range(ClosedRange<Double>)
    case greaterThan(Double)
}

enum WeatherPrecipitationUnit: String, CaseIterable {
    static let defaultsKey = "PulseDeck.Weather.precipitationUnit"

    case metric = "Millimeters / centimeters"
    case inches = "Inches"

    func precipitation(_ millimeters: Double?) -> String {
        text(millimeters, unit: .millimeters)
    }

    func rainfall(_ amount: RainfallAmount) -> String {
        switch amount {
        case .zero:
            return precipitation(0)
        case .range(let bounds):
            let lower = reading(bounds.lowerBound, unit: .millimeters)
            let upper = reading(bounds.upperBound, unit: .millimeters)
            return "\(lower.value)–\(upper.value) \(upper.unit)"
        case .greaterThan(let lowerBound):
            return ">\(precipitation(lowerBound))"
        }
    }

    func snowfall(_ centimeters: Double?) -> String {
        text(centimeters, unit: .centimeters)
    }

    private func text(_ value: Double?, unit: UnitLength) -> String {
        guard let value, value.isFinite, value >= 0 else { return "—" }
        let reading = reading(value, unit: unit)
        return "\(reading.value) \(reading.unit)"
    }

    private func reading(_ value: Double, unit: UnitLength) -> (value: String, unit: String) {
        switch self {
        case .metric:
            return (value.formatted(.number.precision(.fractionLength(0...1))), unit.symbol)
        case .inches:
            let inches = Measurement(value: value, unit: unit).converted(to: UnitLength.inches)
            return (inches.value.formatted(.number.precision(.fractionLength(0...2))), inches.unit.symbol)
        }
    }
}

private func weatherReadingText(_ value: Double, _ suffix: String, maximumDecimals: Int = 0) -> String {
    value.formatted(.number.precision(.fractionLength(0...maximumDecimals))) + " " + suffix
}
