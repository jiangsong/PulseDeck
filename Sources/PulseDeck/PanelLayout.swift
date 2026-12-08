import SwiftUI

enum PanelSection: String, Codable, Identifiable {
    case utilization, activityHistory, processes, cpuSystemDetails, gpuProcesses
    case memoryUsage, memoryPressure, memorySwap, memoryPaging
    case cores, graphics, memory, throughput
    case diskActivity, diskProcesses, mountedVolumes, removableVolumes, networkVolumes, driveHealth
    case fanHardware, fanControls, sensorHistory, sensorPins
    case sensorTemperatures, sensorFanSpeeds, sensorVoltages, sensorCurrents, sensorPower, sensorFrequencies, sensorLight
    case sensorFanDuty, sensorMultipliers
    case networkActivity, networkPing, wifi, bandwidth, localAddresses, publicIP, networkLocation
    case powerSources, energyMode, batteryHistory, batteryHealth, bluetooth, sleep, processEnergyImpact, processPower
    case currentWeather, hourlyForecast, dailyForecast

    var id: Self { self }

    var title: String {
        switch self {
        case .utilization: "Utilization summary"
        case .activityHistory: "Activity history"
        case .processes: "Process ranking"
        case .cpuSystemDetails: "CPU frequency and uptime"
        case .gpuProcesses: "GPU processes"
        case .memoryUsage: "Memory usage"
        case .memoryPressure: "Memory pressure"
        case .memorySwap: "Swap"
        case .memoryPaging: "Paging"
        case .cores: "Logical CPU cores"
        case .graphics: "Graphics"
        case .memory: "Memory"
        case .throughput: "Throughput history"
        case .diskActivity: "Physical disk activity"
        case .diskProcesses: "Disk activity by app or process"
        case .mountedVolumes, .removableVolumes, .networkVolumes: volumeCategory?.title ?? "Volumes"
        case .driveHealth: "Drive health"
        case .fanHardware: "Fan hardware"
        case .fanControls: "Fan controls"
        case .sensorHistory: "Sensor history"
        case .sensorPins: "Pinned menu bar sensors"
        case .sensorTemperatures: SensorKind.temperature.title
        case .sensorFanSpeeds: SensorKind.fan.title
        case .sensorVoltages: SensorKind.voltage.title
        case .sensorCurrents: SensorKind.current.title
        case .sensorPower: SensorKind.power.title
        case .sensorFrequencies: SensorKind.frequency.title
        case .sensorMultipliers: SensorKind.multiplier.title
        case .sensorLight: SensorKind.light.title
        case .sensorFanDuty: SensorKind.fanDuty.title
        case .networkActivity: "Network activity"
        case .networkPing: "Ping hosts"
        case .wifi: "Wi-Fi details"
        case .bandwidth: "Bandwidth ranking"
        case .localAddresses: "Local addresses"
        case .publicIP: "Public IP"
        case .networkLocation: "Network location"
        case .powerSources: "Power sources"
        case .energyMode: "Energy mode"
        case .batteryHistory: "Battery history"
        case .batteryHealth: "Battery health"
        case .bluetooth: "Bluetooth batteries"
        case .sleep: "Processes preventing sleep"
        case .processEnergyImpact: "Energy impact by app"
        case .processPower: "CPU power by app"
        case .currentWeather: "Current conditions"
        case .hourlyForecast: "Hourly forecast"
        case .dailyForecast: "Daily forecast"
        }
    }

    var sensorKind: SensorKind? {
        switch self {
        case .sensorTemperatures: .temperature
        case .sensorFanSpeeds: .fan
        case .sensorVoltages: .voltage
        case .sensorCurrents: .current
        case .sensorPower: .power
        case .sensorFrequencies: .frequency
        case .sensorMultipliers: .multiplier
        case .sensorLight: .light
        case .sensorFanDuty: .fanDuty
        default: nil
        }
    }

    var volumeCategory: VolumeCategory? {
        switch self {
        case .mountedVolumes: .local
        case .removableVolumes: .removable
        case .networkVolumes: .network
        default: nil
        }
    }
}

enum ConfigurablePanel: String, CaseIterable, Identifiable {
    case activity = "Activity", memory = "Memory", components = "Hardware components", storage = "Disk activity"
    case sensors = "Sensors", network = "Network", power = "Power", weather = "Weather"

    var id: Self { self }

    var sections: [PanelSection] {
        switch self {
        case .activity: [.utilization, .activityHistory, .processes, .cores, .cpuSystemDetails, .graphics, .gpuProcesses]
        case .memory: [.memoryUsage, .memoryPressure, .memorySwap, .memoryPaging, .processes]
        case .components: [.cores, .graphics, .memory, .throughput]
        case .storage: [.diskActivity, .diskProcesses, .mountedVolumes, .removableVolumes, .networkVolumes, .driveHealth]
        case .sensors: [.fanHardware, .fanControls, .sensorHistory, .sensorPins, .sensorTemperatures,
                        .sensorFanSpeeds, .sensorFanDuty, .sensorVoltages, .sensorCurrents, .sensorPower,
                        .sensorFrequencies, .sensorMultipliers, .sensorLight]
        case .network: [.networkActivity, .networkPing, .networkLocation, .wifi, .bandwidth, .localAddresses, .publicIP]
        case .power: [.powerSources, .energyMode, .batteryHistory, .processEnergyImpact, .processPower,
                      .batteryHealth, .bluetooth, .sleep]
        case .weather: [.currentWeather, .hourlyForecast, .dailyForecast]
        }
    }
}

struct PanelLayout: RawRepresentable {
    static let defaultsKey = "PulseDeck.PanelLayout"

    private struct Preferences: Codable {
        var order: [PanelSection]
        var hidden: Set<PanelSection>
    }

    private var panels: [String: Preferences] = [:]

    init() {}

    init?(rawValue: String) {
        guard let decoded = try? JSONDecoder().decode([String: Preferences].self, from: Data(rawValue.utf8)) else {
            return nil
        }
        panels = decoded
        let activityKey = ConfigurablePanel.activity.rawValue
        if var activity = panels[activityKey], !activity.order.contains(.cpuSystemDetails) {
            activity.order = ordered(.activity)
            if activity.hidden.contains(.utilization) {
                activity.hidden.formUnion([.cores, .cpuSystemDetails, .graphics, .gpuProcesses])
            }
            panels[activityKey] = activity
        }
        let memoryKey = ConfigurablePanel.memory.rawValue
        if panels[memoryKey] == nil, let activity = panels[ConfigurablePanel.activity.rawValue] {
            let replacements: [PanelSection: [PanelSection]] = [
                .utilization: [.memoryUsage], .activityHistory: [.memoryPressure, .memorySwap, .memoryPaging],
                .processes: [.processes]
            ]
            let order = ordered(.activity).flatMap { replacements[$0] ?? [] }
            var hidden = Set(activity.hidden.flatMap { replacements[$0] ?? [] })
            if !activity.hidden.contains(.activityHistory) { hidden.remove(.memoryUsage) }
            panels[memoryKey] = Preferences(order: order, hidden: hidden)
        }
        let key = ConfigurablePanel.storage.rawValue
        if var storage = panels[key],
           let index = storage.order.firstIndex(of: .mountedVolumes),
           !storage.order.contains(.removableVolumes), !storage.order.contains(.networkVolumes) {
            let newSections: [PanelSection] = [.removableVolumes, .networkVolumes]
            storage.order.insert(contentsOf: newSections, at: index + 1)
            if storage.hidden.contains(.mountedVolumes) { storage.hidden.formUnion(newSections) }
            panels[key] = storage
        }

        let networkKey = ConfigurablePanel.network.rawValue
        if var network = panels[networkKey], !network.order.contains(.networkPing),
           let index = network.order.firstIndex(of: .networkActivity) {
            network.order.insert(.networkPing, at: index + 1)
            panels[networkKey] = network
        }

        let powerKey = ConfigurablePanel.power.rawValue
        if var power = panels[powerKey] {
            // Older versions used the parent section's visibility for each nested item.
            let splits: [(section: PanelSection, parent: PanelSection, offset: Int)] = [
                (.processEnergyImpact, .processPower, 0),
                (.energyMode, .powerSources, 1)
            ]
            let missing = splits.filter { !power.order.contains($0.section) }
            if !missing.isEmpty {
                power.order = ordered(.power)
                for (section, parent, offset) in missing {
                    power.order.removeAll { $0 == section }
                    if let index = power.order.firstIndex(of: parent) {
                        power.order.insert(section, at: index + offset)
                    }
                    if power.hidden.contains(parent) { power.hidden.insert(section) }
                }
                panels[powerKey] = power
            }
        }
    }

    var rawValue: String {
        var saved = panels
        let memoryKey = ConfigurablePanel.memory.rawValue
        if saved[memoryKey] == nil, saved[ConfigurablePanel.activity.rawValue] != nil {
            saved[memoryKey] = Preferences(order: ConfigurablePanel.memory.sections, hidden: [])
        }
        guard let data = try? JSONEncoder().encode(saved) else { return "{}" }
        return String(decoding: data, as: UTF8.self)
    }

    func ordered(_ panel: ConfigurablePanel) -> [PanelSection] {
        let defaults = panel.sections
        var seen: Set<PanelSection> = []
        return ((panels[panel.rawValue]?.order ?? []) + defaults).filter {
            defaults.contains($0) && seen.insert($0).inserted
        }
    }

    func isVisible(_ section: PanelSection, in panel: ConfigurablePanel) -> Bool {
        panels[panel.rawValue]?.hidden.contains(section) != true
    }

    func visible(_ panel: ConfigurablePanel) -> [PanelSection] {
        ordered(panel).filter { isVisible($0, in: panel) }
    }

    mutating func setVisible(_ visible: Bool, section: PanelSection, in panel: ConfigurablePanel) {
        guard panel.sections.contains(section) else { return }
        var preferences = panels[panel.rawValue] ?? Preferences(order: panel.sections, hidden: [])
        if visible { preferences.hidden.remove(section) }
        else { preferences.hidden.insert(section) }
        panels[panel.rawValue] = preferences
    }

    mutating func move(_ section: PanelSection, by offset: Int, in panel: ConfigurablePanel) {
        var order = ordered(panel)
        guard let index = order.firstIndex(of: section), order.indices.contains(index + offset) else { return }
        order.swapAt(index, index + offset)
        panels[panel.rawValue] = Preferences(order: order, hidden: panels[panel.rawValue]?.hidden ?? [])
    }

    mutating func reset(_ panel: ConfigurablePanel) {
        panels.removeValue(forKey: panel.rawValue)
    }
}

struct PanelLayoutEditor: View {
    @Binding var layout: PanelLayout
    @Binding var panel: ConfigurablePanel

    var body: some View {
        let order = layout.ordered(panel)
        VStack(alignment: .leading, spacing: 8) {
            Picker("Panel", selection: $panel) {
                ForEach(ConfigurablePanel.allCases) { Text(LocalizedStringKey($0.rawValue)).tag($0) }
            }
            ForEach(Array(order.enumerated()), id: \.element) { index, section in
                HStack {
                    Toggle(LocalizedStringKey(section.title), isOn: Binding(
                        get: { layout.isVisible(section, in: panel) },
                        set: { layout.setVisible($0, section: section, in: panel) }
                    ))
                    Spacer()
                    Button {
                        layout.move(section, by: -1, in: panel)
                    } label: { Image(systemName: "chevron.up") }
                    .disabled(index == 0)
                    .accessibilityLabel("Move \(section.title) up")
                    Button {
                        layout.move(section, by: 1, in: panel)
                    } label: { Image(systemName: "chevron.down") }
                    .disabled(index == order.count - 1)
                    .accessibilityLabel("Move \(section.title) down")
                }
            }
            Button("Restore Panel Defaults") { layout.reset(panel) }
        }
    }
}
