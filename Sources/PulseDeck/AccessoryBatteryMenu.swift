import SwiftUI

enum AccessoryBatteryDisplay: String, Codable, CaseIterable {
    case percentage = "Percentage"
    case labeled = "Name and percentage"
    case gauge = "Gauge and percentage"
    case verticalGraph = "Vertical charge bar"
}

struct AccessoryBatteryMenuSelection: RawRepresentable {
    static let defaultsKey = "menuAccessoryBatteries"
    static let macBatteryKey = "menuShowMacBattery"

    struct Source: Codable, Identifiable {
        let id: String
        let name: String
        var display: AccessoryBatteryDisplay = .percentage

        init(_ accessory: AccessoryBattery) {
            id = accessory.id
            name = accessory.displayName
        }
    }

    var sources: [Source] = []
    var pairs: [AccessoryBatteryPair] = []
    var hasMenuItems: Bool { !sources.isEmpty || !pairs.isEmpty }

    private struct Contents: Codable {
        let sources: [Source]
        let pairs: [AccessoryBatteryPair]
    }

    init() {}

    init?(rawValue: String) {
        let decoder = JSONDecoder()
        let data = Data(rawValue.utf8)
        let saved: Contents
        if let legacy = try? decoder.decode([Source].self, from: data) {
            saved = Contents(sources: legacy, pairs: [])
        } else if let contents = try? decoder.decode(Contents.self, from: data) {
            saved = contents
        } else {
            return nil
        }
        let sources = saved.sources
        guard Set(saved.pairs.map(\.id)).count == saved.pairs.count, saved.pairs.allSatisfy(\.isValid),
              Set(sources.map(\.id)).count == sources.count,
              sources.allSatisfy({ !$0.id.isEmpty && !$0.name.isEmpty }) else { return nil }
        self.sources = sources
        pairs = saved.pairs
    }

    var rawValue: String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        let data: Data?
        if pairs.isEmpty {
            data = try? encoder.encode(sources)
        } else {
            data = try? encoder.encode(Contents(sources: sources, pairs: pairs))
        }
        guard let data else { return "[]" }
        return String(decoding: data, as: UTF8.self)
    }

    func entries(readings: [AccessoryBattery]) -> [AccessoryBatteryMenuEntry] {
        sources.map { source in
            let reading = readings.first { $0.id == source.id }
            return AccessoryBatteryMenuEntry(source: source, reading: reading)
        }
    }

    var pairedSourceIDs: Set<String> {
        Set(pairs.flatMap { pair in pair.components.map { pair.sourceID($0) } })
    }

    func standaloneEntries(readings: [AccessoryBattery]) -> [AccessoryBatteryMenuEntry] {
        let pairedIDs = pairedSourceIDs
        return entries(readings: readings).filter { !pairedIDs.contains($0.id) }
    }
}

struct AccessoryBatteryMenuEntry: Identifiable {
    let source: AccessoryBatteryMenuSelection.Source
    let reading: AccessoryBattery?

    var id: String { source.id }
    var name: String { reading?.displayName ?? source.name }
    var level: Double? { reading?.percent }
    var title: String { percent(level) }
}

struct AccessoryBatteryStatus: View {
    let entry: AccessoryBatteryMenuEntry
    let color: Color
    var showsGraphBackground = true

    var body: some View {
        Group {
            switch entry.source.display {
            case .percentage:
                Text(entry.title).menuBarText().monospacedDigit()
            case .labeled:
                VStack(spacing: 0) {
                    Text(entry.name).lineLimit(1).truncationMode(.middle)
                    Text(entry.title).monospacedDigit()
                }
                .menuBarText(size: 9)
                .frame(maxWidth: 90)
            case .gauge:
                BatteryChargeGauge(title: entry.title, level: entry.level, color: color)
            case .verticalGraph:
                BatteryChargeGraph(style: .vertical, level: entry.level, color: color,
                                   showsBackground: showsGraphBackground)
            }
        }
        .fixedSize()
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(entry.name)
        .accessibilityValue(entry.level == nil ? "Unavailable" : entry.title)
    }
}

struct AccessoryBatteriesStatus: View {
    let readings: [AccessoryBattery]
    let selection: AccessoryBatteryMenuSelection
    let color: Color
    var backgrounds = MenuGraphBackgrounds()

    var body: some View {
        ForEach(selection.standaloneEntries(readings: readings)) { entry in
            AccessoryBatteryStatus(entry: entry, color: color, showsGraphBackground: backgrounds[.bluetoothBatteryVertical])
        }
        ForEach(selection.pairs) { pair in
            AccessoryBatteryPairStatus(pair: pair, readings: readings, color: color,
                                       showsGraphBackground: backgrounds[.pairedBatteryVertical])
        }
    }
}

struct AccessoryBatteryMenuControls: View {
    let readings: [AccessoryBattery]
    @Binding var selection: AccessoryBatteryMenuSelection

    var body: some View {
        let pairedIDs = selection.pairedSourceIDs
        VStack(alignment: .leading, spacing: 6) {
            Text("Bluetooth batteries in menu bar").font(.subheadline.weight(.semibold))
            if !selection.hasMenuItems && readings.isEmpty {
                Text("Connect an accessory that reports battery level to add it.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            AccessoryBatteryPairControls(readings: readings, pairs: $selection.pairs)
            ForEach(selection.standaloneEntries(readings: readings)) { entry in
                Toggle(entry.reading == nil ? entry.name + " (unavailable)" : entry.name,
                       isOn: enabled(entry.source))
                Picker(entry.name + " display", selection: display(entry.source)) {
                    ForEach(AccessoryBatteryDisplay.allCases, id: \.self) { Text(LocalizedStringKey($0.rawValue)).tag($0) }
                }
            }
            ForEach(readings.filter { reading in
                !pairedIDs.contains(reading.id) && !selection.sources.contains { $0.id == reading.id }
            }) { reading in
                Toggle(reading.displayName, isOn: enabled(.init(reading)))
            }
        }
    }

    private func enabled(_ source: AccessoryBatteryMenuSelection.Source) -> Binding<Bool> {
        Binding {
            selection.sources.contains { $0.id == source.id }
        } set: { enabled in
            if enabled {
                guard !selection.sources.contains(where: { $0.id == source.id }) else { return }
                selection.sources.append(source)
            } else {
                selection.sources.removeAll { $0.id == source.id }
            }
        }
    }

    private func display(_ source: AccessoryBatteryMenuSelection.Source) -> Binding<AccessoryBatteryDisplay> {
        Binding {
            selection.sources.first { $0.id == source.id }?.display ?? source.display
        } set: { display in
            guard let index = selection.sources.firstIndex(where: { $0.id == source.id }) else { return }
            selection.sources[index].display = display
        }
    }
}
