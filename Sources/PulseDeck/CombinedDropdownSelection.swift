import SwiftUI

enum CombinedSection: Hashable, Identifiable, RawRepresentable {
    case metric(MenuMetric)
    case cpuCores

    static let options = MenuMetric.allCases.map(Self.metric) + [.cpuCores]

    init?(rawValue: String) {
        if rawValue == "CPU cores" { self = .cpuCores }
        else if let metric = MenuMetric(rawValue: rawValue) { self = .metric(metric) }
        else { return nil }
    }

    var id: Self { self }

    var rawValue: String {
        switch self {
        case .metric(let metric): metric.rawValue
        case .cpuCores: "CPU cores"
        }
    }

    var title: String {
        switch self {
        case .metric(.temperature): "Sensors"
        case .metric(.clock): "World clocks"
        default: rawValue
        }
    }

    var symbol: String {
        switch self {
        case .metric(let metric): metric.symbol
        case .cpuCores: "cpu"
        }
    }

    static func ordered(_ stored: String) -> [Self] {
        var seen = Set<Self>()
        return stored.split(separator: ",").compactMap { part in
            guard let section = Self(rawValue: String(part)), seen.insert(section).inserted else { return nil }
            return section
        }
    }
}

struct CombinedDropdownSelection: RawRepresentable {
    static let volumesKey = "PulseDeck.Combined.dropdownVolumes"
    static let sensorsKey = "PulseDeck.Combined.dropdownSensors"
    static let fansKey = "PulseDeck.Combined.dropdownFans"
    static let clocksKey = "PulseDeck.Combined.dropdownClocks"
    static let localClockID = "local"

    var chosen: Set<String>?

    init(chosen: Set<String>? = nil) {
        self.chosen = chosen
    }

    init?(rawValue: String) {
        if rawValue == "automatic" {
            chosen = nil
        } else if let ids = try? JSONDecoder().decode([String].self, from: Data(rawValue.utf8)),
                  ids.allSatisfy({ !$0.isEmpty }) {
            chosen = Set(ids)
        } else {
            return nil
        }
    }

    var rawValue: String {
        guard let chosen, let encoded = try? JSONEncoder().encode(chosen.sorted()) else { return "automatic" }
        return String(decoding: encoded, as: UTF8.self)
    }

    func rows<Row>(_ available: [Row], automatic: [Row], id: (Row) -> String) -> [Row] {
        guard let chosen else { return automatic }
        return available.filter { chosen.contains(id($0)) }
    }

    static func sensorID(_ sensor: Sensor) -> String {
        sensor.category.rawValue + ":" + sensor.name
    }
}

struct CombinedWorldClock: Identifiable {
    let id: String
    let name: String
    let zone: TimeZone
    let countryFlag: String?

    static func clocks(for places: [SavedPlace]) -> [Self] {
        [Self(id: CombinedDropdownSelection.localClockID, name: "Here", zone: .autoupdatingCurrent, countryFlag: nil)]
            + places.map { Self(id: $0.id.uuidString, name: $0.name, zone: $0.timeZone, countryFlag: $0.countryFlag) }
    }
}

struct CombinedDropdownOptions: View {
    struct Choice: Identifiable {
        let id: String
        let name: String
        let description: String
    }

    let title: String
    let available: [Choice]
    let automatic: Set<String>
    @Binding var selection: CombinedDropdownSelection

    var body: some View {
        DisclosureGroup(title) {
            VStack(alignment: .leading, spacing: 6) {
                Toggle("Choose items", isOn: Binding(
                    get: { selection.chosen != nil },
                    set: { selection = CombinedDropdownSelection(chosen: $0 ? automatic : nil) }
                ))
                if let chosen = selection.chosen {
                    ForEach(available) { option in
                        Toggle(option.name, isOn: Binding(
                            get: { selection.chosen?.contains(option.id) ?? false },
                            set: { shown in
                                if shown { selection.chosen?.insert(option.id) }
                                else { selection.chosen?.remove(option.id) }
                            }
                        ))
                        .help(option.description)
                    }
                    if available.isEmpty {
                        Text("No items currently available").foregroundStyle(.secondary)
                    }
                    let unavailable = chosen.subtracting(available.map(\.id))
                    if !unavailable.isEmpty {
                        Button("Forget unavailable items (\(unavailable.count))") {
                            selection.chosen?.subtract(unavailable)
                        }
                        .help("Unavailable items stay selected until you remove them.")
                    }
                }
            }
            .padding(.top, 6)
        }
    }
}
