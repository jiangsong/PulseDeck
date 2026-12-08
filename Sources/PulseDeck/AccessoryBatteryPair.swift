import SwiftUI

struct AccessoryBatteryPair: Codable, Identifiable {
    enum Component: String, Codable, CaseIterable {
        case left = "Left"
        case right = "Right"
        case chargingCase = "Case"
        case main = "Main"

        var menuLabel: String {
            switch self {
            case .left: "L"
            case .right: "R"
            case .chargingCase: "Case"
            case .main: "Main"
            }
        }
    }

    let id: String
    let name: String
    var top: Component
    var bottom: Component
    var showsVerticalBars: Bool? = nil

    var components: [Component] { [top, bottom] }

    var isValid: Bool {
        !name.isEmpty && top != bottom && id.utf8.count == 12 &&
            id.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
    }

    func sourceID(_ component: Component) -> String {
        "bluetooth:\(id)|\(component.rawValue)"
    }

    func displayName(readings: [AccessoryBattery]) -> String {
        readings.first { $0.address == id }?.deviceDisplayName ?? name
    }

    func level(_ component: Component, readings: [AccessoryBattery]) -> Double? {
        readings.first { $0.id == sourceID(component) }?.percent
    }

    mutating func set(_ component: Component, onTop: Bool) {
        if onTop {
            if component == bottom { bottom = top }
            top = component
        } else {
            if component == top { top = bottom }
            bottom = component
        }
    }

    static func available(readings: [AccessoryBattery]) -> [Self] {
        let devices = Dictionary(grouping: readings.filter { $0.address != nil }, by: \.address)
        return devices.compactMap { address, values in
            let components = Self.components(for: values)
            guard let address, let first = values.first, components.count >= 2 else { return nil }
            let pair = Self(id: address, name: first.deviceDisplayName, top: components[0], bottom: components[1])
            return pair.isValid ? pair : nil
        }.sorted {
            let order = $0.name.localizedStandardCompare($1.name)
            return order == .orderedSame ? $0.id < $1.id : order == .orderedAscending
        }
    }

    func availableComponents(readings: [AccessoryBattery]) -> [Component] {
        let available = Self.components(for: readings.filter { $0.address == id })
        return Component.allCases.filter { available.contains($0) || components.contains($0) }
    }

    private static func components(for readings: [AccessoryBattery]) -> [Component] {
        let reported = Set(readings.map(\.component))
        return Component.allCases.filter { reported.contains($0.rawValue) }
    }
}

struct AccessoryBatteryPairStatus: View {
    let pair: AccessoryBatteryPair
    let readings: [AccessoryBattery]
    var color: Color = .accentColor
    var showsGraphBackground = true

    var body: some View {
        Group {
            if pair.showsVerticalBars == true {
                HStack(spacing: 2) {
                    ForEach(pair.components, id: \.self) { component in
                        let level = pair.level(component, readings: readings)
                        BatteryChargeGraph(style: .vertical, level: level, color: color,
                                           showsBackground: showsGraphBackground)
                            .accessibilityRepresentation {
                                Text(component.rawValue).accessibilityValue(level.map { percent($0) } ?? "Unavailable")
                            }
                    }
                }
            } else {
                Grid(alignment: .trailing, horizontalSpacing: 3, verticalSpacing: 0) {
                    line(pair.top)
                    line(pair.bottom)
                }
                .menuBarText(size: 9)
            }
        }
        .fixedSize()
        .accessibilityElement(children: .contain)
        .accessibilityLabel(pair.displayName(readings: readings))
    }

    private func line(_ component: AccessoryBatteryPair.Component) -> some View {
        let level = pair.level(component, readings: readings)
        let title = percent(level)
        return GridRow {
            Text(component.menuLabel)
                .foregroundStyle(.secondary)
                .accessibilityHidden(true)
            Text(title)
                .monospacedDigit()
                .accessibilityLabel(component.rawValue)
                .accessibilityValue(level == nil ? "Unavailable" : title)
        }
    }
}

struct AccessoryBatteryPairControls: View {
    let readings: [AccessoryBattery]
    @Binding var pairs: [AccessoryBatteryPair]

    var body: some View {
        let available = AccessoryBatteryPair.available(readings: readings)
        let activeIDs = Set(pairs.map(\.id))
        ForEach(pairs + available.filter { !activeIDs.contains($0.id) }) { device in
            Toggle("Two-line battery · " + device.displayName(readings: readings), isOn: enabled(device))
            if activeIDs.contains(device.id) {
                let bars = verticalBars(device)
                Toggle("Show two vertical charge bars", isOn: bars)
                componentPicker(bars.wrappedValue ? "Left bar reading" : "Top reading", for: device, onTop: true)
                componentPicker(bars.wrappedValue ? "Right bar reading" : "Bottom reading", for: device, onTop: false)
            }
        }
    }

    private func verticalBars(_ device: AccessoryBatteryPair) -> Binding<Bool> {
        Binding {
            pairs.first { $0.id == device.id }?.showsVerticalBars == true
        } set: { enabled in
            guard let index = pairs.firstIndex(where: { $0.id == device.id }) else { return }
            pairs[index].showsVerticalBars = enabled ? true : nil
        }
    }

    private func enabled(_ device: AccessoryBatteryPair) -> Binding<Bool> {
        Binding {
            pairs.contains { $0.id == device.id }
        } set: { enabled in
            if enabled {
                guard !pairs.contains(where: { $0.id == device.id }) else { return }
                pairs.append(device)
            } else {
                pairs.removeAll { $0.id == device.id }
            }
        }
    }

    private func componentPicker(_ title: String, for device: AccessoryBatteryPair, onTop: Bool) -> some View {
        let components = device.availableComponents(readings: readings)
        let selection = Binding {
            let pair = pairs.first { $0.id == device.id } ?? device
            return onTop ? pair.top : pair.bottom
        } set: { component in
            guard let index = pairs.firstIndex(where: { $0.id == device.id }) else { return }
            pairs[index].set(component, onTop: onTop)
        }
        return Picker(LocalizedStringKey(title), selection: selection) {
            ForEach(components, id: \.self) { Text($0.rawValue).tag($0) }
        }
    }
}
