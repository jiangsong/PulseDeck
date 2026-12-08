import Foundation

enum SensorDetailLevel: String, CaseIterable, Identifiable {
    static let defaultsKey = "PulseDeck.Sensors.detailLevel"

    case simple = "Simple"
    case detailed = "Detailed"

    var id: Self { self }

    static func current(in settings: UserDefaults) -> Self {
        settings.string(forKey: defaultsKey).flatMap(Self.init(rawValue:)) ?? .detailed
    }

    private static let overviewNames: Set<String> = Set(ThermalDomain.allCases.map(\.temperatureName)).union([
        "Internal storage temperature", "Battery temperature",
        "System power", "CPU power", "GPU power", "Adapter power", BatteryHealth.powerSensor,
        "Adapter voltage", "Battery voltage", "Adapter current", BatteryHealth.currentSensor,
        Sensor.packageMultiplierName, Sensor.averageMultiplierName
    ])

    func readings(_ visible: [Sensor], including names: Set<String>) -> [Sensor] {
        guard self == .simple else {
            return visible.filter { $0.name != Sensor.averageMultiplierName || names.contains($0.name) }
        }
        var included = Set(visible.indices.filter { index in
            let sensor = visible[index]
            return sensor.category == .fan || sensor.category == .frequency || Self.overviewNames.contains(sensor.name) ||
                DriveStatus.isTemperatureSensor(sensor.name) || GraphicsBoardReadings.sensorKind(named: sensor.name) != nil ||
                names.contains(sensor.name)
        })
        let covered = Set(included.map { visible[$0].category })
        for category in SensorKind.allCases where category != .multiplier && !covered.contains(category) {
            let candidates = visible.indices.filter { visible[$0].category == category }
            let best = candidates.max { abs(visible[$0].value) < abs(visible[$1].value) }
            if let best { included.insert(best) }
        }
        return visible.indices.filter { included.contains($0) }.map { visible[$0] }
    }

    func temperatureReadings(_ sensors: [Sensor]) -> [Sensor] {
        readings(sensors.filter { $0.category == .temperature && $0.value.isFinite }, including: [])
    }

    func historicalTemperatures(_ recorded: Set<String>, visible: [Sensor],
                                including names: Set<String>, hidden: Set<String>) -> Set<String> {
        let current = Set(visible.filter { $0.category == .temperature }.map(\.name))
        let missing = recorded.subtracting(current).subtracting(hidden)
        if self == .simple {
            return missing.filter {
                Self.overviewNames.contains($0) || DriveStatus.isTemperatureSensor($0) ||
                    GraphicsBoardReadings.isTemperatureSensor($0) || names.contains($0)
            }
        }
        return missing
    }
}
