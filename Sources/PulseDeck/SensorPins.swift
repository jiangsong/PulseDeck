import SwiftUI

struct SensorPin: Identifiable, Codable {
    struct ID: Codable, Hashable {
        let name: String
        let kind: SensorKind

        init(_ sensor: Sensor) {
            self.init(name: sensor.name, kind: sensor.category)
        }

        init(name: String, kind: SensorKind) {
            self.name = name
            self.kind = kind
        }

        func matches(_ sensor: Sensor) -> Bool {
            sensor.name == name && sensor.category == kind
        }
    }

    enum Unit: String, CaseIterable, Codable {
        case native = "Show unit"
        case fahrenheit = "Fahrenheit (°F)"
        case kelvin = "Kelvin (K)"
        case hidden = "Hide unit"

        var temperatureUnit: TemperatureUnit? {
            switch self {
            case .native, .hidden: nil
            case .fahrenheit: .fahrenheit
            case .kelvin: .kelvin
            }
        }
    }

    let id: ID
    var label = ""
    var decimals: Int
    var unit = Unit.native
    var shortLabel: String { label.trimmingCharacters(in: .whitespacesAndNewlines) }
    var displayLabel: String { shortLabel.isEmpty ? id.name : shortLabel }

    init(_ sensor: Sensor) {
        self.init(id: ID(sensor))
    }

    init(id: ID) {
        self.id = id
        decimals = id.kind.decimals
    }

    func value(in readings: [Sensor], locale: Locale = .current) -> String {
        guard let reading = readings.first(where: id.matches), reading.value.isFinite else { return "—" }
        let temperatureUnit = id.kind == .temperature ? unit.temperatureUnit : nil
        guard let value = (temperatureUnit ?? .celsius).value(reading.value) else { return "—" }
        let precision = min(3, max(0, decimals))
        let text = value.formatted(.number.precision(.fractionLength(precision)).locale(locale))
        if unit == .hidden { return text }
        return text + " " + (temperatureUnit?.symbol ?? id.kind.unit)
    }

    func title(in readings: [Sensor]) -> String {
        let value = value(in: readings)
        return shortLabel.isEmpty ? value : shortLabel + " " + value
    }
}

struct SensorPins: RawRepresentable {
    var items: [SensorPin] = []

    init() {}

    init?(rawValue: String) {
        guard let pins = try? JSONDecoder().decode([SensorPin].self, from: Data(rawValue.utf8)) else { return nil }
        var seen: Set<SensorPin.ID> = []
        items = pins.filter { seen.insert($0.id).inserted }
    }

    var rawValue: String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        guard let data = try? encoder.encode(items) else { return "[]" }
        return String(decoding: data, as: UTF8.self)
    }
}

enum SensorPinLayout: String, CaseIterable {
    static let defaultsKey = "PulseDeck.Sensors.pinLayout"

    case standard = "Follow menu bar style"
    case labelAndValue = "Label above value"
    case stackedValues = "Two values per column"
}

struct SensorPinsStatus: View {
    let pins: [SensorPin]
    let readings: [Sensor]
    let style: StatusStyle
    var layout = SensorPinLayout.standard

    var body: some View {
        HStack(spacing: 5) {
            switch layout {
            case .standard:
                if style != .value { Image(systemName: "speedometer") }
                if style != .icon {
                    Text(pins.map { $0.title(in: readings) }.joined(separator: " · ")).menuBarText().monospacedDigit()
                }
            case .labelAndValue:
                ForEach(pins) { pin in
                    VStack(spacing: 0) {
                        Text(pin.displayLabel).menuBarText(size: 8, weight: .medium).lineLimit(1)
                        compactValue(pin)
                    }
                }
            case .stackedValues:
                ForEach(Array(stride(from: 0, to: pins.count, by: 2)), id: \.self) { index in
                    VStack(spacing: 0) {
                        compactValue(pins[index])
                        if pins.indices.contains(index + 1) { compactValue(pins[index + 1]) }
                    }
                }
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(pins.map { $0.id.name + " " + $0.value(in: readings) }.joined(separator: " · "))
    }

    private func compactValue(_ pin: SensorPin) -> some View {
        Text(pin.value(in: readings)).menuBarText(size: 9, weight: .medium).monospacedDigit()
    }
}
