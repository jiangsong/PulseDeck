import AppKit
import Foundation
import IOKit.ps
import NotificationDelivery
import SwiftUI

enum AlertMetric: String, CaseIterable, Codable, Identifiable {
    case cpu = "CPU", gpu = "GPU", memory = "Memory", storage = "Free disk space"
    case displayGPUChanged = "Active display GPU changed"
    case loadAverage = "1-minute load average", memoryPressure = "Memory pressure", freeMemory = "Free memory"
    case memoryPressurePercent = "Memory pressure percentage"
    case diskFreeGB = "Free disk space (GB)", diskUsedPercent = "Used disk space"
    case smartChanged = "Disk S.M.A.R.T. status changed"
    case batteryCharged = "Battery charge completed", batteryLow = "Battery is low"
    case batteryLevelReached = "Battery level reached"
    case accessoryBattery = "Bluetooth battery level"
    case batteryRemaining = "Battery time remaining", powerSource = "Power source changed"
    case chargerConnected = "Power adapter connected", chargerDisconnected = "Power adapter disconnected"
    case diskIO = "Disk throughput", network = "Network throughput"
    case processCPU = "Application or process CPU"
    case processRead = "Application or process disk read", processWrite = "Application or process disk write"
    case temperature = "Temperature", fan = "Fan speed", battery = "Battery", systemPower = "System power"
    case offline = "Internet unreachable", publicIP = "Public IP changed"
    case internetChanged = "Internet status changed", wifiChanged = "Wi-Fi network changed"
    case primaryInterfaceChanged = "Primary network interface changed"
    case localIPv4 = "Local IPv4 addresses changed", localIPv6 = "Local IPv6 addresses changed"
    case dailyWeather = "Daily weather forecast", daylightSaving = "Daylight saving change"

    case weatherAdvisory = "National Weather Service alerts"

    var id: Self { self }
    var localizedTitle: String { NSLocalizedString(rawValue, comment: "Notification rule title") }
    var usesWeatherLocation: Bool { self == .dailyWeather || self == .weatherAdvisory }

    var adapterConnectionTarget: Bool? {
        switch self {
        case .chargerConnected: return true
        case .chargerDisconnected: return false
        default: return nil
        }
    }

    var usesThreshold: Bool {
        switch self {
        case .chargerConnected, .chargerDisconnected: return false
        case .offline, .publicIP, .dailyWeather, .weatherAdvisory, .daylightSaving, .powerSource, .internetChanged, .wifiChanged, .primaryInterfaceChanged, .batteryCharged, .batteryLow, .smartChanged, .localIPv4, .localIPv6, .displayGPUChanged: return false
        default: return true
        }
    }
    var hasDuration: Bool { usesThreshold && self != .accessoryBattery && self != .batteryLevelReached }

    static let referenceDurationRange = 10...900
    static let referenceDurationDefault = 30

    var durationRange: ClosedRange<Int>? {
        switch self {
        case .cpu, .loadAverage, .memoryPressurePercent, .temperature: return Self.referenceDurationRange
        default: return nil
        }
    }

    var supportsRearmDelay: Bool {
        switch self {
        case .cpu, .loadAverage, .memoryPressure, .memoryPressurePercent, .freeMemory, .storage, .diskFreeGB, .diskUsedPercent, .temperature:
            return true
        default:
            return false
        }
    }

    var low: Bool {
        switch self {
        case .storage, .diskFreeGB, .freeMemory, .battery, .batteryRemaining, .accessoryBattery: return true
        default: return false
        }
    }

    var referenceComparison: ThresholdComparison? {
        switch self {
        case .cpu, .processCPU, .loadAverage, .memoryPressurePercent, .diskUsedPercent, .temperature: return .above
        case .diskFreeGB, .freeMemory: return .below
        default: return nil
        }
    }

    var thresholdComparisons: [ThresholdComparison] {
        switch referenceComparison {
        case .above: return [.above, .atOrAbove, .atOrBelow]
        case .below where self == .freeMemory: return [.atOrAbove, .below]
        case .below: return [.atOrAbove, .below, .atOrBelow]
        default: return [.atOrAbove, .atOrBelow]
        }
    }

    var hasVolumeTarget: Bool { self == .storage || self == .diskFreeGB || self == .diskUsedPercent }
    var hasDiskCapacityCrossing: Bool { self == .diskFreeGB || self == .diskUsedPercent }
    var hasIndependentTargets: Bool { hasVolumeTarget || self == .temperature || self == .fan }
    var canSelectTarget: Bool { hasIndependentTargets || hasProcessTarget }
    var hasProcessTarget: Bool { self == .processCPU || self == .processRead || self == .processWrite }

    var localAddressFamily: InterfaceAddress.Family? {
        switch self {
        case .localIPv4: return .ipv4
        case .localIPv6: return .ipv6
        default: return nil
        }
    }

    func targets(in snapshot: Snapshot?, recordedTemperatureNames: Set<String> = [],
                 sensorDetail: SensorDetailLevel = .detailed) -> [AlertTarget] {
        if self == .temperature || self == .fan {
            let sensors = snapshot?.sensors ?? []
            let names: Set<String>
            if self == .temperature {
                let current = sensorDetail.temperatureReadings(sensors)
                let historical = sensorDetail.historicalTemperatures(recordedTemperatureNames, visible: current,
                                                                      including: [], hidden: [])
                names = Set(current.map(\.name)).union(historical)
            } else {
                names = Set(sensors.filter { $0.category == .fan }.map(\.name))
            }
            return names.sorted { $0.localizedStandardCompare($1) == .orderedAscending }
                .map { AlertTarget(id: $0, name: $0) }
        }
        guard let snapshot else { return [] }
        switch self {
        case .storage, .diskFreeGB, .diskUsedPercent:
            var seen = Set<String>()
            return capacityRuleVolumes(in: snapshot).compactMap { volume in
                guard seen.insert(volume.visibilityID).inserted else { return nil }
                return AlertTarget(id: volume.visibilityID, name: volume.name)
            }
        case .processCPU, .processRead, .processWrite:
            return ProcessAlertTarget.targets(in: snapshot.processes)
                .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
                .map { AlertTarget(id: $0.id, name: $0.name) }
        default:
            return []
        }
    }
    var unit: String {
        switch self {
        case .cpu, .gpu, .memory, .memoryPressurePercent, .storage, .diskUsedPercent, .battery, .batteryLevelReached, .accessoryBattery, .processCPU: return "%"
        case .diskIO, .network, .processRead, .processWrite: return "MB/s"
        case .diskFreeGB, .freeMemory: return "GB"
        case .batteryRemaining: return "min"
        case .loadAverage, .memoryPressure: return ""
        case .temperature: return "°C"
        case .fan: return "rpm"
        case .systemPower: return "W"
        case .chargerConnected, .chargerDisconnected: return ""
        case .offline, .publicIP, .dailyWeather, .weatherAdvisory, .daylightSaving, .powerSource, .internetChanged, .wifiChanged, .primaryInterfaceChanged, .batteryCharged, .batteryLow, .smartChanged, .localIPv4, .localIPv6, .displayGPUChanged: return ""
        }
    }

    var defaultThreshold: Double {
        switch self {
        case .cpu: return 50
        case .gpu, .processCPU: return 75
        case .memory: return 90
        case .storage: return 10
        case .diskFreeGB: return 20
        case .diskUsedPercent: return 90
        case .loadAverage: return 10
        case .memoryPressure: return Double(MemoryPressure.warning.rawValue)
        case .memoryPressurePercent: return 50
        case .freeMemory: return 1
        case .batteryRemaining: return 10
        case .diskIO, .network: return 50
        case .processRead, .processWrite: return 10
        case .temperature: return 75
        case .fan: return 5000
        case .systemPower: return 30
        case .battery, .batteryLevelReached: return 20
        case .accessoryBattery: return 5
        case .chargerConnected, .chargerDisconnected: return 0
        case .offline, .publicIP, .dailyWeather, .weatherAdvisory, .daylightSaving, .powerSource, .internetChanged, .wifiChanged, .primaryInterfaceChanged, .batteryCharged, .batteryLow, .smartChanged, .localIPv4, .localIPv6, .displayGPUChanged: return 0
        }
    }

    func targetReadings(in snapshot: Snapshot, target: String?,
                        includeReclaimableSpace: Bool = VolumeVisibility.includesReclaimableSpaceByDefault,
                        sensorDetail: SensorDetailLevel = .detailed, includeIndividualHIDTemperatures: Bool = true)
        -> [(target: AlertTarget, value: Double, sourceID: String)] {
        switch self {
        case .storage, .diskFreeGB, .diskUsedPercent:
            return capacityRuleVolumes(in: snapshot).compactMap { volume in
                let id = volume.visibilityID
                guard volume.capacity > 0, target == nil || id == target || volume.id == target else { return nil }
                return (AlertTarget(id: id, name: volume.name),
                        capacityReading(for: volume, includesReclaimableSpace: includeReclaimableSpace), id)
            }
        case .temperature, .fan:
            let sensors = self == .temperature ? sensorDetail.temperatureReadings(snapshot.sensors)
                : snapshot.sensors.filter { $0.category == .fan }
            return sensors.compactMap { sensor in
                guard target == nil || sensor.name == target else { return nil }
                guard includeIndividualHIDTemperatures || sensor.hidLocationID == nil else { return nil }
                return (AlertTarget(id: sensor.name, name: sensor.name), sensor.value, sensor.name)
            }
        default: return []
        }
    }

    private func capacityRuleVolumes(in snapshot: Snapshot) -> [Volume] {
        snapshot.volumes.filter { self == .storage || $0.isVirtualMedia != true }
    }

    func capacityReading(for volume: Volume, includesReclaimableSpace: Bool) -> Double {
        let available = volume.available(includingReclaimable: includesReclaimableSpace)
        switch self {
        case .storage: return 100 * Double(available) / Double(volume.capacity)
        case .diskUsedPercent: return 100 * Double(volume.capacity - available) / Double(volume.capacity)
        default: return Double(available) / 1_000_000_000
        }
    }

    func measurement(_ snapshot: Snapshot, internetAvailable: Bool? = nil, target: String? = nil,
                     belowThreshold: Bool? = nil, batteryMode: BatteryRuleMode? = nil,
                     process: ProcessAlertTarget? = nil) -> Double? {
        switch self {
        case .cpu: return snapshot.cpu.map { $0 * 100 }
        case .gpu: return snapshot.gpu.map { $0 * 100 }
        case .memory:
            guard let used = snapshot.memory, let total = snapshot.totalMemory, total > 0 else { return nil }
            return 100 * Double(used) / Double(total)
        case .freeMemory:
            guard let used = snapshot.memory, let total = snapshot.totalMemory, total > 0 else { return nil }
            return Double(total - min(total, used)) / 1_000_000_000
        case .loadAverage: return snapshot.load.first
        case .memoryPressure: return snapshot.memoryPressure.map { Double($0.rawValue) }
        case .memoryPressurePercent: return snapshot.memoryPressureFraction.map { $0 * 100 }
        case .storage, .diskFreeGB, .diskUsedPercent, .temperature, .fan:
            let readings = targetReadings(in: snapshot, target: target).map { $0.value }
            return (belowThreshold ?? low) ? readings.min() : readings.max()
        case .batteryRemaining:
            guard let battery = snapshot.internalBattery, battery.isDraining else { return nil }
            return battery.minutesRemaining.map(Double.init)
        case .diskIO: return snapshot.read.flatMap { down in snapshot.write.map { (down + $0) / 1_000_000 } }
        case .processCPU:
            return process?.reading(\.cpu, requiresCompleteReading: belowThreshold ?? low).map { $0 * 100 }
        case .processRead:
            return process?.reading(\.read, requiresCompleteReading: belowThreshold ?? low).map { $0 / 1_000_000 }
        case .processWrite:
            return process?.reading(\.write, requiresCompleteReading: belowThreshold ?? low).map { $0 / 1_000_000 }
        case .network: return snapshot.download.flatMap { down in snapshot.upload.map { (down + $0) / 1_000_000 } }
        case .systemPower: return snapshot.sensors.first { $0.category == .power && $0.name == rawValue }?.value
        case .battery:
            switch batteryMode {
            case .charging:
                guard let battery = snapshot.internalBattery, battery.charging else { return nil }
                return battery.percent * 100
            case .discharging:
                guard let battery = snapshot.internalBattery, battery.isDraining else { return nil }
                return battery.percent * 100
            case nil:
                return snapshot.batteries.filter { $0.isOnline && !$0.charging }.map { $0.percent * 100 }.min()
            }
        case .offline: return internetAvailable == false ? 1 : nil
        case .chargerConnected, .chargerDisconnected: return nil
        case .accessoryBattery, .publicIP, .dailyWeather, .weatherAdvisory, .daylightSaving, .powerSource, .internetChanged, .wifiChanged, .primaryInterfaceChanged, .batteryCharged, .batteryLow, .batteryLevelReached, .smartChanged, .localIPv4, .localIPv6, .displayGPUChanged: return nil
        }
    }

    var upperBound: Double {
        switch self {
        case .temperature: return 125
        case .fan: return 30000
        case .systemPower: return 1000
        case .diskIO, .network, .processRead, .processWrite: return 10000
        case .processCPU: return 100 * Double(ProcessInfo.processInfo.processorCount)
        case .diskFreeGB: return 100_000
        case .freeMemory: return 10_000
        case .batteryRemaining: return 1440
        case .loadAverage: return 1000
        default: return 100
        }
    }
}

struct AlertTarget: Identifiable {
    let id: String
    let name: String
}

enum BatteryRuleMode: String, Codable, CaseIterable, Identifiable {
    case charging = "While charging", discharging = "While discharging"

    var id: Self { self }
}

enum WeatherAlertContent: String, Codable, CaseIterable, Identifiable {
    case today = "Today’s forecast"
    case tomorrow = "Tomorrow’s forecast"
    case current = "Current conditions"

    var id: Self { self }
}

enum WeatherAlertLocation: Codable, Hashable {
    case selected, current, saved(UUID)
}

enum WeatherAlertClock: String, Codable {
    case mac, forecastLocation
}

enum DaylightSavingNotice: Int, Codable, CaseIterable, Identifiable {
    case atTransition = 0, oneDay = 1, twoDays = 2, oneWeek = 7

    var id: Self { self }
    var title: String {
        switch self {
        case .atTransition: return "At the change"
        case .oneDay: return "1 day before"
        case .twoDays: return "2 days before"
        case .oneWeek: return "1 week before"
        }
    }
}

enum ThresholdComparison: String, Codable {
    case above = "Above"
    case atOrAbove = "At or above"
    case below = "Below"
    case atOrBelow = "At or below"

    var isLowerLimit: Bool { self == .below || self == .atOrBelow }

    func matches(_ value: Double, limit: Double) -> Bool {
        switch self {
        case .above: return value > limit
        case .atOrAbove: return value >= limit
        case .below: return value < limit
        case .atOrBelow: return value <= limit
        }
    }
}

enum FreeMemoryRuleUnit: String, CaseIterable, Codable {
    case gigabytes = "GB"
    case gibibytes = "GiB"

    private var bytes: Double {
        switch self {
        case .gigabytes: return 1_000_000_000
        case .gibibytes: return 1_073_741_824
        }
    }

    func displayValue(forGigabytes value: Double) -> Double {
        self == .gigabytes ? value : value * Self.gigabytes.bytes / bytes
    }

    func gigabytes(forDisplayValue value: Double) -> Double {
        self == .gigabytes ? value : value * bytes / Self.gigabytes.bytes
    }
}

struct AlertRule: Codable, Identifiable, Equatable {
    var id = UUID()
    var metric: AlertMetric = .cpu
    var enabled = false
    var threshold = 75.0
    var seconds = 15
    var dailyMinute: Int?
    var target: String?
    var volumeName: String?
    var belowThreshold: Bool?
    var batteryMode: BatteryRuleMode?
    var batteryRemainingCrossing: Bool?
    var accessoryBatteryCrossing: Bool?
    var weatherContent: WeatherAlertContent?
    var weatherLocation: WeatherAlertLocation?
    var weatherClock: WeatherAlertClock?
    var daylightSavingNotice: DaylightSavingNotice?
    var daylightSavingTimeZoneID: String?
    var notificationStyle: NotificationStyle?
    var rearmDelaySeconds: Int?
    var thresholdComparison: ThresholdComparison?
    // Stored thresholds stay in decimal GB so existing rules keep their byte limit.
    var freeMemoryRuleUnit: FreeMemoryRuleUnit?

    static func newCPU() -> Self {
        Self(threshold: AlertMetric.cpu.defaultThreshold, seconds: AlertMetric.referenceDurationDefault,
             thresholdComparison: AlertMetric.cpu.referenceComparison)
    }

    var memoryThresholdUnit: FreeMemoryRuleUnit { freeMemoryRuleUnit ?? .gigabytes }

    var comparison: ThresholdComparison {
        if metric == .memoryPressure { return .atOrAbove }
        if let thresholdComparison, metric.thresholdComparisons.contains(thresholdComparison) {
            return thresholdComparison
        }
        if belowThreshold ?? metric.low { return metric == .freeMemory ? .below : .atOrBelow }
        return .atOrAbove
    }
    var matchesLow: Bool { comparison.isLowerLimit }
    var usesBatteryRemainingCrossing: Bool { metric == .batteryRemaining && batteryRemainingCrossing == true }
    var usesAccessoryBatteryCrossing: Bool { metric == .accessoryBattery && accessoryBatteryCrossing == true }
    var usesFallingThreshold: Bool { usesBatteryRemainingCrossing || usesAccessoryBatteryCrossing }
    func batteryTimeThreshold(forEnteredMinutes minutes: Double) -> Double {
        guard minutes.isFinite else { return threshold }
        return min(1000, max(1, minutes.rounded(.towardZero)))
    }
    var usesDiskCapacityCrossing: Bool { metric.hasDiskCapacityCrossing && comparison == metric.referenceComparison }
    var evaluatesThreshold: Bool { metric.hasDuration && !usesBatteryRemainingCrossing }
    var usesThresholdNotification: Bool { evaluatesThreshold || metric == .offline }
    var notificationGroup: String? {
        if usesThresholdNotification { return "threshold-\(id.uuidString)-" }
        switch metric {
        case .powerSource, .chargerConnected, .chargerDisconnected, .displayGPUChanged,
             .batteryCharged, .batteryLevelReached, .batteryRemaining, .smartChanged, .accessoryBattery:
            return "event-\(id.uuidString)-"
        case .dailyWeather, .weatherAdvisory, .daylightSaving:
            return "scheduled-\(id.uuidString)-"
        default:
            return nil
        }
    }

    var showsDuration: Bool { evaluatesThreshold && (metric != .freeMemory || seconds > 0) }
    var rearmDelay: Int {
        guard metric.supportsRearmDelay else { return 0 }
        return min(600, max(0, rearmDelaySeconds ?? 0))
    }

    func matchesThreshold(_ value: Double, limit: Double) -> Bool {
        comparison.matches(value, limit: limit)
    }

    mutating func selectMetric(_ newMetric: AlertMetric) {
        guard newMetric != metric else { return }
        metric = newMetric
        threshold = metric.defaultThreshold
        target = nil
        volumeName = nil
        belowThreshold = nil
        thresholdComparison = metric.referenceComparison
        freeMemoryRuleUnit = metric == .freeMemory ? .gibibytes : nil
        if metric == .freeMemory {
            threshold = memoryThresholdUnit.gigabytes(forDisplayValue: threshold)
        }
        if metric.durationRange != nil {
            seconds = AlertMetric.referenceDurationDefault
        } else if metric.hasVolumeTarget || metric == .freeMemory {
            seconds = 0
        }
        rearmDelaySeconds = nil
        batteryMode = metric == .batteryLevelReached ? .discharging : nil
        batteryRemainingCrossing = metric == .batteryRemaining ? true : nil
        accessoryBatteryCrossing = metric == .accessoryBattery ? true : nil
        weatherContent = nil
        if metric == .dailyWeather, dailyMinute == nil {
            dailyMinute = 7 * 60
        }
        weatherClock = metric == .dailyWeather ? .mac : nil
        daylightSavingNotice = nil
        daylightSavingTimeZoneID = nil
    }

    var pressureLevel: MemoryPressure {
        threshold == Double(MemoryPressure.critical.rawValue) ? .critical : .warning
    }

    var deliveryStyle: NotificationStyle { notificationStyle ?? .temporary }
    var batteryReachMode: BatteryRuleMode { batteryMode ?? .charging }

    func hasSameTrigger(as other: Self) -> Bool {
        var oldRule = self
        var newRule = other
        oldRule.notificationStyle = nil
        newRule.notificationStyle = nil
        oldRule.volumeName = nil
        newRule.volumeName = nil
        oldRule.thresholdComparison = comparison
        newRule.thresholdComparison = other.comparison
        oldRule.belowThreshold = nil
        newRule.belowThreshold = nil
        oldRule.freeMemoryRuleUnit = nil
        newRule.freeMemoryRuleUnit = nil
        return oldRule == newRule
    }

    // Earlier releases omitted the time when using the 08:00 default.
    var weatherMinute: Int { min(1439, max(0, dailyMinute ?? 8 * 60)) }
    var weatherReport: WeatherAlertContent { weatherContent ?? .today }
    var weatherPlace: WeatherAlertLocation { weatherLocation ?? .selected }
    var weatherScheduleClock: WeatherAlertClock { weatherClock ?? .forecastLocation }
    var daylightNotice: DaylightSavingNotice { daylightSavingNotice ?? .oneDay }

    func daylightZone(system: TimeZone) -> TimeZone? {
        guard let daylightSavingTimeZoneID else { return system }
        return TimeZone(identifier: daylightSavingTimeZoneID)
    }
}

@MainActor final class AlertRules: ObservableObject {
    static let defaultsKey = "alertRules"
    static let enabledKey = "alertRulesEnabled"

    private struct ThresholdSource: Hashable {
        let ruleID: UUID
        let targetID: String?
        let includesReclaimableSpace: Bool
        var mountIdentity: Data?
    }

    private struct State {
        let since: TimeInterval
        var notified = false
    }

    private struct HistoricalSource: Hashable {
        let metric: AlertMetric
        var targetID: String?
    }

    private static let historicalMetrics: [AlertMetric] = [.cpu, .loadAverage, .memoryPressure, .memoryPressurePercent, .freeMemory]
    private static let thresholdHistorySeconds = TimeInterval(AlertMetric.referenceDurationRange.upperBound)

    @Published var notificationsEnabled: Bool {
        didSet {
            guard oldValue != notificationsEnabled else { return }
            if !reloading { settings.set(notificationsEnabled, forKey: Self.enabledKey) }
            resetObservation()
        }
    }

    var activeRules: [AlertRule] {
        notificationsEnabled ? rules.filter(\.enabled) : []
    }

    @Published var rules: [AlertRule] {
        didSet {
            let previous = Dictionary(oldValue.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
            let retainedRules = rules.filter { rule in
                rule.enabled && previous[rule.id]?.hasSameTrigger(as: rule) == true
            }
            let retainedIDs = Set(retainedRules.map(\.id))
            states = states.filter { retainedIDs.contains($0.key.ruleID) }
            rearmDeadlines = rearmDeadlines.filter { retainedIDs.contains($0.key.ruleID) }
            publicAddresses = publicAddresses.filter { retainedIDs.contains($0.key) }
            eventValues = eventValues.filter { retainedIDs.contains($0.key) }
            localAddressValues = localAddressValues.filter { retainedIDs.contains($0.key) }
            networkStatuses = networkStatuses.filter { retainedIDs.contains($0.key) }
            displayGraphicsValues = displayGraphicsValues.filter { retainedIDs.contains($0.key) }
            accessoryMatches = accessoryMatches.filter { retainedIDs.contains($0.key) }
            accessoryObservations = accessoryObservations.filter { retainedIDs.contains($0.key) }
            batteryLevelNotified.formIntersection(retainedIDs)
            let enabledLowBatteryIDs = Set(rules.lazy.filter { $0.enabled && $0.metric == .batteryLow }.map(\.id))
            for id in Set(lowBatteryNotifications.keys).subtracting(enabledLowBatteryIDs) {
                withdrawLowBatteryNotification(id)
            }
            let retainedNotificationIDs = Set(retainedRules.filter {
                previous[$0.id]?.deliveryStyle == $0.deliveryStyle
            }.map(\.id))
            for id in Set(networkNotificationStyles.keys).subtracting(retainedNotificationIDs) {
                withdrawNetworkNotification(id)
            }
            for rule in oldValue where rule.enabled && !retainedNotificationIDs.contains(rule.id) {
                if let group = rule.notificationGroup {
                    updateGroupedNotification(group, rule.deliveryStyle, .withdraw)
                }
            }
            if !reloading, let data = try? JSONEncoder().encode(rules) {
                settings.set(data, forKey: Self.defaultsKey)
            }
        }
    }
    private let settings: UserDefaults
    private var reloading = false
    private let updateTrackedNotification: (String, NotificationStyle, LocalNotification.TrackedAction) -> Void
    private let updateGroupedNotification: (String, NotificationStyle, LocalNotification.TrackedAction) -> Void
    private var states: [ThresholdSource: State] = [:]
    private var rearmDeadlines: [ThresholdSource: TimeInterval] = [:]
    private var publicAddresses: [UUID: [PublicIPFamily: String]] = [:]
    private var eventValues: [UUID: [String: String]] = [:]
    private var localAddressValues: [UUID: [String: Set<String>]] = [:]
    private var networkStatuses: [UUID: NetworkIdentity.Status] = [:]
    private var networkNotificationStyles: [UUID: [String: NotificationStyle]] = [:]
    private var displayGraphicsValues: [UUID: DisplayGraphics] = [:]
    private var accessoryMatches: [UUID: Set<String>] = [:]
    private struct AccessoryObservation {
        let aboveThreshold: Bool
        let powerSource: PowerSource?
        let notified: Bool
    }
    private var accessoryObservations: [UUID: [String: AccessoryObservation]] = [:]
    private var previousBatteryLevel: Battery?
    private var batteryLevelNotified: Set<UUID> = []
    private var lowBatteryNotifications: [UUID: NotificationStyle] = [:]
    private var previousBatteryMinutes: Double?
    private var previousChargeCompleteOnAC: Bool?
    private var lastSample: (date: Date, uptime: TimeInterval, maximumGap: TimeInterval)?
    private var samplingInterrupted = false
    private var previousDiskVolumes: (volumes: [String: Volume], includesReclaimableSpace: Bool)?
    private var thresholdSamples: [HistoricalSource: [(uptime: TimeInterval, value: Double)]] = [:]

    convenience init(settings: UserDefaults = .standard, sendNotification: @escaping (String, String) -> Void) {
        self.init(settings: settings, submit: { title, body, _ in sendNotification(title, body) })
    }

    init(settings: UserDefaults = .standard, submit: ((String, String, NotificationStyle) -> Void)? = nil,
         updateTrackedNotification: ((String, NotificationStyle, LocalNotification.TrackedAction) -> Void)? = nil,
         updateGroupedNotification: ((String, NotificationStyle, LocalNotification.TrackedAction) -> Void)? = nil) {
        self.settings = settings
        notificationsEnabled = Self.storedEnabled(in: settings)
        self.updateTrackedNotification = updateTrackedNotification ?? { identifier, style, action in
            LocalNotification.updateTracked(identifier, style: style, action: action)
        }
        self.updateGroupedNotification = updateGroupedNotification ?? { identifier, style, action in
            if let submit {
                if case .deliver(let title, let body) = action { submit(title, body, style) }
            } else {
                LocalNotification.updateTracked(identifier, style: style, action: action, grouped: true)
            }
        }
        rules = Self.storedRules(in: settings)
    }

    func reloadSettings() {
        let restored = Self.storedRules(in: settings)
        reloading = true
        let enabled = Self.storedEnabled(in: settings)
        if notificationsEnabled != enabled { notificationsEnabled = enabled }
        if rules != restored { rules = restored }
        reloading = false
    }

    private static func storedEnabled(in settings: UserDefaults) -> Bool {
        settings.object(forKey: enabledKey) as? Bool ?? true
    }

    private static func storedRules(in settings: UserDefaults) -> [AlertRule] {
        if let data = settings.data(forKey: defaultsKey),
           let saved = try? JSONDecoder().decode([AlertRule].self, from: data) {
            return saved
        }
        if ["cpuAlerts", "cpuAlertPercent", "cpuAlertSeconds"].allSatisfy({ settings.object(forKey: $0) == nil }) {
            return [.newCPU()]
        }
        return [AlertRule(enabled: settings.bool(forKey: "cpuAlerts"),
                          threshold: settings.object(forKey: "cpuAlertPercent") as? Double ?? 75,
                          seconds: settings.object(forKey: "cpuAlertSeconds") as? Int ?? 15)]
    }

    func isEnabled(_ metric: AlertMetric) -> Bool {
        notificationsEnabled && rules.contains { $0.enabled && $0.metric == metric }
    }

    func resetSMARTObservation() {
        for rule in rules where rule.metric == .smartChanged {
            eventValues.removeValue(forKey: rule.id)
        }
        let temperatureRules = Set(rules.lazy.filter { $0.metric == .temperature }.map(\.id))
        let unaffected: (ThresholdSource) -> Bool = { source in
            guard temperatureRules.contains(source.ruleID), let target = source.targetID else { return true }
            return !DriveStatus.isTemperatureSensor(target)
        }
        states = states.filter { unaffected($0.key) }
        rearmDeadlines = rearmDeadlines.filter { unaffected($0.key) }
    }

    func resetInternetObservation() {
        let offlineRules = Set(rules.lazy.filter { $0.metric == .offline }.map(\.id))
        states = states.filter { !offlineRules.contains($0.key.ruleID) }
        for rule in rules where rule.metric == .internetChanged {
            eventValues.removeValue(forKey: rule.id)
            withdrawNetworkNotification(rule.id)
        }
    }

    func resetAccessoryObservation() {
        accessoryMatches.removeAll()
        accessoryObservations.removeAll()
    }

    func resetObservation() {
        states.removeAll()
        rearmDeadlines.removeAll()
        publicAddresses.removeAll()
        eventValues.removeAll()
        localAddressValues.removeAll()
        networkStatuses.removeAll()
        displayGraphicsValues.removeAll()
        resetAccessoryObservation()
        previousBatteryLevel = nil
        batteryLevelNotified.removeAll()
        previousBatteryMinutes = nil
        previousChargeCompleteOnAC = nil
        lastSample = nil
        samplingInterrupted = false
        previousDiskVolumes = nil
        thresholdSamples.removeAll()
    }

    func interruptContinuousSampling() {
        samplingInterrupted = true
    }

    func evaluate(_ snapshot: Snapshot, internetAvailable: Bool? = nil, publicAddress: String? = nil,
                  publicIPReadings: [PublicIPFamily: String] = [:],
                  networkIdentity: NetworkIdentity = .init(),
                  accessories: [AccessoryBattery] = [], drives: [DriveStatus] = [],
                  localAddresses: [InterfaceAddress]? = nil, displayGraphics: DisplayGraphics? = nil,
                  maximumSampleGap: TimeInterval = 10) {
        guard notificationsEnabled else { return }
        let delayedRules = Set(rules.lazy.filter { $0.enabled && $0.rearmDelay > 0 }.map(\.id))
        if let lastSample {
            let allowedGap = max(lastSample.maximumGap, maximumSampleGap)
            let elapsed = snapshot.uptime - lastSample.uptime
            if samplingInterrupted || elapsed < 0 || elapsed > allowedGap
                || abs(snapshot.date.timeIntervalSince(lastSample.date)) > allowedGap {
                states = states.filter { delayedRules.contains($0.key.ruleID) && $0.value.notified }
                previousBatteryLevel = nil
                batteryLevelNotified.removeAll()
                previousBatteryMinutes = nil
                previousChargeCompleteOnAC = nil
                previousDiskVolumes = nil
                accessoryObservations.removeAll()
                thresholdSamples.removeAll()
            }
        }
        samplingInterrupted = false
        lastSample = (snapshot.date, snapshot.uptime, maximumSampleGap)
        let sensorDetail = SensorDetailLevel.current(in: settings)
        recordThresholdSamples(snapshot, sensorDetail: sensorDetail)
        let priorBatteryMinutes = previousBatteryMinutes
        let batteryMinutes = AlertMetric.batteryRemaining.measurement(snapshot).flatMap { $0 >= 0 ? $0 : nil }
        previousBatteryMinutes = batteryMinutes
        let battery = snapshot.internalBattery
        let chargeCompleteOnAC = chargeCompletionState(battery)
        let becameChargedOnAC = previousChargeCompleteOnAC == false && chargeCompleteOnAC == true
        previousChargeCompleteOnAC = chargeCompleteOnAC
        let previousBattery = previousBatteryLevel
        let currentBattery = battery.flatMap { reading -> Battery? in
            guard (0...1).contains(reading.percent),
                  reading.state == kIOPSACPowerValue || reading.state == kIOPSBatteryPowerValue else { return nil }
            return reading
        }
        previousBatteryLevel = currentBattery
        // An unavailable target provides no evidence that a reported condition has recovered.
        var updated = states.filter { delayedRules.contains($0.key.ruleID) && $0.value.notified }
        let publicIPRules = rules.filter { $0.enabled && $0.metric == .publicIP }
        for family in PublicIPFamily.allCases {
            let legacyAddress = publicAddress.flatMap { PublicIPFamily(address: $0) == family ? $0 : nil }
            guard let address = publicIPReadings[family] ?? legacyAddress else { continue }
            for rule in publicIPRules {
                let previous = publicAddresses[rule.id, default: [:]].updateValue(address, forKey: family)
                if let previous, previous != address {
                    let country = IPCountryDirectory.bundled?.country(for: address)
                    let destination = country.map { "\(address) (\($0.name))" } ?? address
                    let title = String(localized: "Public IP changed")
                    sendNetworkTransition(title, "\(previous) → \(destination)", for: rule, source: family.rawValue)
                }
            }
        }
        for rule in rules where rule.enabled {
            let value: String?
            switch rule.metric {
            case .powerSource: value = snapshot.powerSource?.rawValue
            case .chargerConnected, .chargerDisconnected:
                if let connected = snapshot.batteryHealth?.adapterConnected,
                   observeEvent(connected ? "Connected" : "Disconnected", rule: rule) != nil,
                   connected == rule.metric.adapterConnectionTarget {
                    let body = connected ? String(localized: "macOS reports that the power adapter is connected.")
                        : String(localized: "macOS reports that the power adapter is disconnected.")
                    sendNotification(rule.metric.localizedTitle, body, for: rule)
                }
                continue
            case .internetChanged:
                if let internetAvailable,
                   observeEvent(internetAvailable ? "Reachable" : "Unreachable", rule: rule) != nil {
                    let body = internetAvailable ? String(localized: "Internet connection restored.")
                        : String(localized: "No internet connection.")
                    sendNetworkTransition(String(localized: "Internet status changed"), body, for: rule)
                }
                continue
            case .wifiChanged, .primaryInterfaceChanged:
                let status = rule.metric == .wifiChanged ? networkIdentity.wifiStatus : networkIdentity.primaryStatus
                if let status, let previous = networkStatuses.updateValue(status, forKey: rule.id), previous != status {
                    let title = rule.metric.localizedTitle
                    let body: String
                    if status == .disconnected {
                        body = String(localized: "Disconnected from \(previous.label).")
                    } else if rule.metric == .wifiChanged {
                        body = String(localized: "Connected to Wi-Fi network \(status.label).")
                    } else {
                        body = "\(previous.label) → \(status.label)"
                    }
                    sendNetworkTransition(title, body, for: rule)
                }
                continue
            case .displayGPUChanged:
                if let displayGraphics { evaluateDisplayGraphics(displayGraphics, for: rule) }
                continue
            case .batteryCharged:
                if becameChargedOnAC {
                    sendNotification(rule.metric.localizedTitle,
                                     String(localized: "macOS reports that the internal battery is charged."), for: rule)
                }
                continue
            case .batteryLevelReached:
                evaluateBatteryLevel(currentBattery, previous: previousBattery, for: rule)
                continue
            case .batteryRemaining where rule.usesBatteryRemainingCrossing:
                if let priorBatteryMinutes, let batteryMinutes,
                   priorBatteryMinutes > rule.threshold, batteryMinutes <= rule.threshold {
                    let remaining = batteryMinutes.formatted(.number.precision(.fractionLength(0)))
                    let limit = rule.threshold.formatted(.number)
                    sendNotification(rule.metric.localizedTitle,
                        String(localized: "Estimated battery time is \(remaining) min, at or below \(limit) min."), for: rule)
                }
                continue
            case .batteryLow:
                evaluateLowBattery(currentBattery, for: rule)
                continue
            case .smartChanged:
                for drive in drives where rule.target == nil || rule.target == drive.id {
                    if let health = drive.observedHealth {
                        let source = drive.attachment.map { "\(drive.id):\($0)" } ?? drive.id
                        if let previous = observeEvent(health, rule: rule, source: source) {
                            let oldStatus = NSLocalizedString(previous, comment: "Previous S.M.A.R.T. status")
                            let newStatus = NSLocalizedString(health, comment: "Current S.M.A.R.T. status")
                            sendNotification("\(rule.metric.localizedTitle) · \(drive.name)", "\(oldStatus) → \(newStatus)", for: rule)
                        }
                    }
                }
                continue
            case .localIPv4, .localIPv6:
                if let localAddresses { evaluateLocalAddresses(localAddresses, for: rule) }
                continue
            case .accessoryBattery:
                evaluateAccessories(accessories, for: rule)
                continue
            default: continue
            }
            guard let value, let previous = observeEvent(value, rule: rule) else { continue }
            let oldSource = NSLocalizedString(previous, comment: "Previous power source")
            let newSource = NSLocalizedString(value, comment: "Current power source")
            sendNotification(rule.metric.localizedTitle, "\(oldSource) → \(newSource)", for: rule)
        }
        let processTargets: [String: ProcessAlertTarget]
        if rules.contains(where: { $0.enabled && $0.metric.hasProcessTarget && $0.target != nil }) {
            processTargets = Dictionary(uniqueKeysWithValues:
                ProcessAlertTarget.targets(in: snapshot.processes).map { ($0.id, $0) })
        } else {
            processTargets = [:]
        }
        let includeReclaimableSpace = VolumeVisibility.includesReclaimableSpace(in: settings)
        let diskVolumes = Dictionary(snapshot.volumes.lazy.filter { $0.capacity > 0 && $0.isVirtualMedia != true }
            .map { ($0.visibilityID, $0) }, uniquingKeysWith: { first, _ in first })
        let priorDisks = previousDiskVolumes?.includesReclaimableSpace == includeReclaimableSpace
            ? previousDiskVolumes?.volumes : nil
        previousDiskVolumes = (diskVolumes, includeReclaimableSpace)
        rearmDeadlines = rearmDeadlines.filter { $0.value >= snapshot.uptime }
        for rule in rules where rule.enabled && rule.usesThresholdNotification {
            if rule.metric.hasIndependentTargets {
                let includeForRule = rule.metric.hasVolumeTarget && includeReclaimableSpace
                for reading in rule.metric.targetReadings(in: snapshot, target: rule.target,
                                                          includeReclaimableSpace: includeForRule,
                                                          sensorDetail: sensorDetail,
                                                          includeIndividualHIDTemperatures: rule.target != nil) {
                    let disk = rule.usesDiskCapacityCrossing ? diskVolumes[reading.sourceID] : nil
                    let priorValue = priorDisks?[reading.sourceID].flatMap { previous -> Double? in
                        guard let disk, previous.mountIdentity == disk.mountIdentity else { return nil }
                        return rule.metric.capacityReading(for: previous, includesReclaimableSpace: includeForRule)
                    }
                    evaluateThreshold(reading.value, for: rule, target: reading.target, sourceID: reading.sourceID,
                                      includesReclaimableSpace: includeForRule, mountIdentity: disk?.mountIdentity,
                                      previousDiskValue: priorValue, snapshot: snapshot, updated: &updated)
                }
                continue
            }
            let process = rule.metric.hasProcessTarget ? rule.target.flatMap { processTargets[$0] } : nil
            if let value = rule.metric.measurement(snapshot, internetAvailable: internetAvailable,
                                                   belowThreshold: rule.matchesLow, batteryMode: rule.batteryMode,
                                                   process: process) {
                let target = process.map { AlertTarget(id: $0.id, name: $0.name) }
                evaluateThreshold(value, for: rule, target: target, snapshot: snapshot, updated: &updated)
            }
        }
        states = updated
    }

    private func evaluateThreshold(_ value: Double, for rule: AlertRule, target: AlertTarget?, sourceID: String? = nil,
                                   includesReclaimableSpace: Bool = false, mountIdentity: Data? = nil,
                                   previousDiskValue: Double? = nil, snapshot: Snapshot,
                                   updated: inout [ThresholdSource: State]) {
        guard value.isFinite else { return }
        let source = ThresholdSource(ruleID: rule.id, targetID: sourceID ?? target?.id,
                                     includesReclaimableSpace: includesReclaimableSpace, mountIdentity: mountIdentity)
        let threshold = rule.metric == .memoryPressure ? Double(rule.pressureLevel.rawValue) : rule.threshold
        if rule.metric.usesThreshold {
            guard rule.matchesThreshold(value, limit: threshold) else {
                if rule.rearmDelay > 0, states[source]?.notified == true {
                    updated.removeValue(forKey: source)
                    rearmDeadlines[source] = snapshot.uptime + Double(rule.rearmDelay)
                }
                return
            }
        }
        guard updated[source] == nil else { return }
        if rule.usesDiskCapacityCrossing && states[source] == nil {
            guard rearmDeadlines[source] == nil, let previousDiskValue,
                  !rule.matchesThreshold(previousDiskValue, limit: threshold) else { return }
        }
        var state = states[source] ?? State(since: snapshot.uptime)
        if !state.notified && rearmDeadlines[source] == nil
            && thresholdDurationMet(for: rule, limit: threshold, targetID: source.targetID,
                                    since: state.since, at: snapshot.uptime) {
            state.notified = true
            if rule.metric == .offline {
                let seconds = rule.seconds.formatted(.number.grouping(.never))
                sendNotification(rule.metric.localizedTitle,
                                 String(localized: "Internet access has been unavailable for \(seconds) s."), for: rule)
            } else if rule.metric == .memoryPressure, let pressure = snapshot.memoryPressure {
                let pressureLabel = NSLocalizedString(pressure.label, comment: "Observed memory pressure level")
                let thresholdLabel = NSLocalizedString(rule.pressureLevel.label, comment: "Memory pressure threshold level")
                let seconds = rule.seconds.formatted(.number.grouping(.never))
                let body = String(localized: "\(pressureLabel) · At or above \(thresholdLabel) for \(seconds) s")
                sendNotification(rule.metric.localizedTitle, body, for: rule)
            } else {
                let comparator = NSLocalizedString(rule.comparison.rawValue, comment: "Threshold comparison").localizedLowercase
                let readingText: String
                let thresholdText: String
                if rule.metric == .temperature {
                    let unit = settings.string(forKey: SensorPreferences.temperatureUnitKey)
                        .flatMap(TemperatureUnit.init(rawValue:)) ?? .celsius
                    readingText = unit.text(value, decimals: 1)
                    thresholdText = unit.value(rule.threshold).map { "\($0.formatted()) \(unit.symbol)" } ?? "—"
                } else if rule.metric == .freeMemory {
                    let unit = rule.memoryThresholdUnit
                    readingText = "\(unit.displayValue(forGigabytes: value).formatted(.number.precision(.fractionLength(1)))) \(unit.rawValue)"
                    thresholdText = "\(unit.displayValue(forGigabytes: rule.threshold).formatted()) \(unit.rawValue)"
                } else {
                    let suffix = rule.metric.unit.isEmpty ? "" : " " + rule.metric.unit
                    readingText = value.formatted(.number.precision(.fractionLength(1))) + suffix
                    thresholdText = rule.threshold.formatted() + suffix
                }
                let seconds = rule.seconds.formatted(.number.grouping(.never))
                let body = rule.seconds > 0
                    ? String(localized: "\(readingText) · \(comparator) \(thresholdText) for \(seconds) s")
                    : String(localized: "\(readingText) · \(comparator) \(thresholdText)")
                let metric = rule.metric.localizedTitle
                let title = target.map { "\(metric) · \($0.name)" } ?? String(localized: "\(metric) threshold")
                sendNotification(title, body, for: rule)
            }
        }
        updated[source] = state
    }

    private func recordThresholdSamples(_ snapshot: Snapshot, sensorDetail: SensorDetailLevel) {
        var readings: [HistoricalSource: Double] = [:]
        for metric in Self.historicalMetrics {
            if let value = metric.measurement(snapshot), value.isFinite {
                readings[HistoricalSource(metric: metric)] = value
            }
        }
        for reading in AlertMetric.temperature.targetReadings(in: snapshot, target: nil, sensorDetail: sensorDetail) {
            readings[HistoricalSource(metric: .temperature, targetID: reading.sourceID)] = reading.value
        }
        for source in thresholdSamples.keys.filter({ readings[$0] == nil }) {
            thresholdSamples.removeValue(forKey: source)
        }
        let cutoff = snapshot.uptime - Self.thresholdHistorySeconds
        for (source, value) in readings {
            thresholdSamples[source, default: []].append((snapshot.uptime, value))
            if let samples = thresholdSamples[source], samples.count > 250, samples[250].uptime < cutoff,
               let firstRecent = samples.firstIndex(where: { $0.uptime >= cutoff }) {
                // Keep the preceding sample to establish that the full window is covered.
                thresholdSamples[source]?.removeFirst(firstRecent - 1)
            }
        }
    }

    private func thresholdDurationMet(for rule: AlertRule, limit: Double, targetID: String?,
                                      since: TimeInterval, at uptime: TimeInterval) -> Bool {
        let samples = thresholdSamples[HistoricalSource(metric: rule.metric, targetID: targetID)]
        let requiresSampleWindow = rule.seconds > 0 && (rule.metric == .freeMemory && rule.matchesLow
            || rule.comparison == .above && !rule.metric.hasVolumeTarget && !rule.metric.hasProcessTarget)
        if !requiresSampleWindow, uptime - since >= Double(rule.seconds) { return true }
        guard requiresSampleWindow || (rule.metric != .freeMemory && !rule.matchesLow),
              let samples else { return false }
        let cutoff = uptime - Double(rule.seconds)
        for sample in samples.reversed() {
            if sample.uptime < cutoff { return true }
            if !rule.matchesThreshold(sample.value, limit: limit) { return false }
        }
        return false
    }

    private func sendNotification(_ title: String, _ body: String, for rule: AlertRule) {
        guard let group = rule.notificationGroup else { return }
        updateGroupedNotification(group, rule.deliveryStyle, .deliver(title: title, body: body))
    }

    private func sendNetworkTransition(_ title: String, _ body: String, for rule: AlertRule, source: String? = nil) {
        let prefix = "network-transition-\(rule.id.uuidString)"
        let identifier = source.map { "\(prefix)-\($0)" } ?? prefix
        networkNotificationStyles[rule.id, default: [:]][identifier] = rule.deliveryStyle
        updateTrackedNotification(identifier, rule.deliveryStyle, .deliver(title: title, body: body))
    }

    private func withdrawNetworkNotification(_ ruleID: UUID) {
        guard let tracked = networkNotificationStyles.removeValue(forKey: ruleID) else { return }
        for (identifier, style) in tracked.sorted(by: { $0.key < $1.key }) {
            updateTrackedNotification(identifier, style, .withdraw)
        }
    }

    private func chargeCompletionState(_ battery: Battery?) -> Bool? {
        guard let battery, !battery.isChargingOnHold else { return nil }
        switch battery.state {
        case kIOPSACPowerValue: return battery.isCharged
        case kIOPSBatteryPowerValue: return false
        default: return nil
        }
    }

    private func evaluateBatteryLevel(_ battery: Battery?, previous: Battery?, for rule: AlertRule) {
        guard let battery, (0...100).contains(rule.threshold) else { return }
        let limit = rule.threshold / 100
        let mode = rule.batteryReachMode
        let source = mode == .charging ? kIOPSACPowerValue : kIOPSBatteryPowerValue
        let reachedLimit = mode == .charging ? battery.percent >= limit : battery.percent <= limit
        if battery.state != source || !reachedLimit {
            batteryLevelNotified.remove(rule.id)
            return
        }
        guard let previous, !batteryLevelNotified.contains(rule.id) else { return }
        let crossedLimit = mode == .charging ? previous.percent < limit : previous.percent > limit
        guard crossedLimit || previous.state != source else { return }

        batteryLevelNotified.insert(rule.id)
        let current = battery.percent.formatted(.percent.precision(.fractionLength(0...1)))
        let threshold = limit.formatted(.percent.precision(.fractionLength(0...1)))
        let body = mode == .charging
            ? String(localized: "\(current) battery · Reached \(threshold) on AC power")
            : String(localized: "\(current) battery · Reached \(threshold) on battery power")
        sendNotification(rule.metric.localizedTitle, body, for: rule)
    }

    private func evaluateLowBattery(_ battery: Battery?, for rule: AlertRule) {
        guard let battery else { return }
        let threshold = 0.10
        if battery.state != kIOPSBatteryPowerValue || battery.percent > threshold {
            withdrawLowBatteryNotification(rule.id)
            return
        }
        guard battery.percent < threshold, lowBatteryNotifications[rule.id] == nil else { return }

        lowBatteryNotifications[rule.id] = rule.deliveryStyle
        let level = battery.percent.formatted(.percent.precision(.fractionLength(0...1)))
        updateTrackedNotification("battery-low-\(rule.id.uuidString)", rule.deliveryStyle,
                                  .deliver(title: rule.metric.localizedTitle,
                                           body: String(localized: "\(level) battery remaining on battery power.")))
    }

    private func withdrawLowBatteryNotification(_ ruleID: UUID) {
        guard let style = lowBatteryNotifications.removeValue(forKey: ruleID) else { return }
        updateTrackedNotification("battery-low-\(ruleID.uuidString)", style, .withdraw)
    }

    private func observeEvent(_ value: String, rule: AlertRule, source: String = "") -> String? {
        let previous = eventValues[rule.id, default: [:]].updateValue(value, forKey: source)
        return previous == value ? nil : previous
    }

    private func evaluateDisplayGraphics(_ graphics: DisplayGraphics, for rule: AlertRule) {
        guard let previous = displayGraphicsValues.updateValue(graphics, forKey: rule.id),
              previous.displayID == graphics.displayID, previous.registryID != graphics.registryID else { return }
        let registryID = String(graphics.registryID)
        let body = previous.name == graphics.name
            ? String(localized: "Now using \(graphics.name) (Metal device \(registryID)).")
            : "\(previous.name) → \(graphics.name)"
        sendNotification(rule.metric.localizedTitle, body, for: rule)
    }

    private func evaluateLocalAddresses(_ addresses: [InterfaceAddress], for rule: AlertRule) {
        guard let family = rule.metric.localAddressFamily else { return }
        let matching = addresses.filter {
            $0.family == family && $0.canObserveChanges && (rule.target == nil || $0.interface == rule.target)
        }
        let current = Dictionary(grouping: matching, by: \.interface).mapValues { Set($0.map(\.host)) }
        guard let previous = localAddressValues.updateValue(current, forKey: rule.id) else { return }
        let interfaces = Set(current.keys).union(previous.keys).sorted()
        for interface in interfaces where current[interface] != previous[interface] {
            let noAddress = String(localized: "No address")
            let before = previous[interface]?.sorted().joined(separator: ", ") ?? noAddress
            let after = current[interface]?.sorted().joined(separator: ", ") ?? noAddress
            let title = rule.metric.localizedTitle
            sendNetworkTransition("\(title) · \(interface)", "\(before) → \(after)", for: rule, source: interface)
        }
    }

    private func evaluateAccessories(_ accessories: [AccessoryBattery], for rule: AlertRule) {
        let limit = rule.threshold / 100
        guard limit.isFinite else { return }
        let crossing = rule.usesAccessoryBatteryCrossing
        let previous = accessoryObservations[rule.id, default: [:]]
        var observations: [String: AccessoryObservation] = [:]
        var matching = accessoryMatches[rule.id, default: []]
        var seen: Set<String> = []
        for accessory in accessories where accessory.matches(target: rule.target) {
            guard (0...1).contains(accessory.percent), seen.insert(accessory.id).inserted else { continue }
            var switchedToBattery = false
            if crossing {
                let prior = previous[accessory.id]
                let above = accessory.percent > limit
                switchedToBattery = accessory.component == "Main" && accessory.percent > 0
                    && prior?.powerSource == .adapter && accessory.powerSource == .battery
                let crossedThreshold = prior?.aboveThreshold == true
                let notify = !above && prior?.notified != true && (crossedThreshold || switchedToBattery)
                observations[accessory.id] = AccessoryObservation(aboveThreshold: above,
                    powerSource: accessory.powerSource, notified: !above && (notify || prior?.notified == true))
                guard notify else { continue }
            } else if rule.matchesThreshold(accessory.percent, limit: limit) {
                guard matching.insert(accessory.id).inserted else { continue }
            } else {
                matching.remove(accessory.id)
                continue
            }
            let level = accessory.percent.formatted(.percent.precision(.fractionLength(0)))
            let threshold = limit.formatted(.percent.precision(.fractionLength(0...1)))
            let body: String
            if switchedToBattery {
                body = String(localized: "\(level) battery · at or below \(threshold) · switched to battery power")
            } else if crossing || rule.matchesLow {
                body = String(localized: "\(level) battery · at or below \(threshold)")
            } else {
                body = String(localized: "\(level) battery · at or above \(threshold)")
            }
            sendNotification(accessory.displayName, body, for: rule)
        }
        if crossing { accessoryObservations[rule.id] = observations }
        else { accessoryMatches[rule.id] = matching }
    }
}

struct AlertEditor: View {
    private static let daylightZoneIDs = Set(TimeZone.knownTimeZoneIdentifiers + ["GMT"]).sorted()

    @ObservedObject var model: AlertRules
    let snapshot: Snapshot?
    let accessories: [AccessoryBattery]
    let drives: [DriveStatus]
    let localAddresses: [InterfaceAddress]
    var smartMonitoringEnabled = true
    var recordedTemperatureNames: Set<String> = []
    var weatherLocation: WeatherLocationProvider? = nil
    var shortcuts: GlobalShortcuts? = nil
    @State private var newShortcutAction: ShortcutRuleAction?
    @AppStorage(PlacesPreferences.placesKey) private var storedPlaces = Data()
    @AppStorage(VolumeVisibility.capacityKey)
    private var includeReclaimableSpace = VolumeVisibility.includesReclaimableSpaceByDefault
    @AppStorage(SensorPreferences.temperatureUnitKey) private var temperatureUnit = TemperatureUnit.celsius
    @AppStorage(SensorDetailLevel.defaultsKey) private var sensorDetail = SensorDetailLevel.detailed
    @State private var notificationPermissions: [NotificationStyle: NotificationPermission] = [:]
    @State private var pendingPermission: NotificationStyle?
    @State private var permissionRefresh = UUID()
    @StateObject private var wifiAuthorization = WiFiLocationPermission()

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("Notification rules").font(.headline)
                Spacer()
                if let shortcuts {
                    AddRuleMenu(shortcuts: shortcuts, newAction: $newShortcutAction,
                                addNotification: addNotificationRule)
                } else {
                    Button("Add rule", systemImage: "plus", action: addNotificationRule)
                }
            }
            Toggle("Enable notification rules", isOn: $model.notificationsEnabled)
            notificationSetup
            if let shortcuts {
                ShortcutRules(shortcuts: shortcuts, newAction: $newShortcutAction)
            }
            ForEach($model.rules) { $rule in
                VStack(alignment: .leading, spacing: 6) {
                    HStack {
                        Toggle("Enabled", isOn: $rule.enabled)
                            .onChange(of: rule.enabled) { enabled in
                                if enabled && model.notificationsEnabled { requestNotifications(rule.deliveryStyle) }
                            }
                        Spacer()
                        Button {
                            model.rules.removeAll { $0.id == rule.id }
                        } label: {
                            Image(systemName: "trash")
                        }
                        .help("Remove rule")
                    }
                    Picker("Delivery", selection: Binding(
                        get: { rule.deliveryStyle },
                        set: { style in
                            rule.notificationStyle = style
                            if rule.enabled && model.notificationsEnabled { requestNotifications(style) }
                        }
                    )) {
                        ForEach(NotificationStyle.allCases) { Text(LocalizedStringKey($0.rawValue)).tag($0) }
                    }
                    Picker("Metric", selection: Binding(
                        get: { rule.metric },
                        set: { metric in rule.selectMetric(metric) }
                    )) {
                        ForEach(AlertMetric.allCases) { Text(LocalizedStringKey($0.rawValue)).tag($0) }
                    }
                    if rule.metric.usesThreshold {
                        thresholdFields(for: $rule)
                    } else if rule.metric == .offline {
                        Stepper("Unreachable for \(rule.seconds) s", value: $rule.seconds, in: 0...600, step: 3)
                        Text("Uses the Internet connectivity check address in Settings.")
                            .font(.caption).foregroundStyle(.secondary)
                    } else if rule.metric == .internetChanged {
                        Text("Reports loss and recovery using the Internet connectivity check address in Settings.")
                            .font(.caption).foregroundStyle(.secondary)
                    } else if rule.metric == .wifiChanged {
                        Text("Reports Wi-Fi network changes, disconnections, and reconnections. Location Services access is required to read the network name.")
                            .font(.caption).foregroundStyle(.secondary)
                        WiFiIdentityPermission(permission: wifiAuthorization)
                    } else if rule.metric == .primaryInterfaceChanged {
                        Text("Reports when the primary interface changes, disappears, or becomes available again.")
                            .font(.caption).foregroundStyle(.secondary)
                    } else if rule.metric == .displayGPUChanged {
                        Text("Watches the GPU driving the built-in display, or the main display when there is no active built-in display.")
                            .font(.caption).foregroundStyle(.secondary)
                    } else if rule.metric.adapterConnectionTarget != nil {
                        Text("Requires a Mac that reports its power adapter connection state.")
                            .font(.caption).foregroundStyle(.secondary)
                    } else if rule.metric == .smartChanged {
                        let targets = drives.map { AlertTarget(id: $0.id, name: $0.name) }
                        targetPicker("Any physical disk", targets: targets, selection: $rule.target)
                            .disabled(!smartMonitoringEnabled)
                        Text((smartMonitoringEnabled ? "Requires a disk that exposes S.M.A.R.T. status to macOS."
                              : "Enable S.M.A.R.T. monitoring in Settings to use this rule.") as LocalizedStringKey)
                            .font(.caption).foregroundStyle(.secondary)
                    } else if let family = rule.metric.localAddressFamily {
                        let names = Set(localAddresses.filter { $0.family == family && $0.canObserveChanges }.map(\.interface))
                        let targets = names.sorted().map { AlertTarget(id: $0, name: $0) }
                        targetPicker("Any interface", targets: targets, selection: $rule.target)
                        Text("Reports addresses added, removed, or replaced on the selected interface.")
                            .font(.caption).foregroundStyle(.secondary)
                    } else if rule.metric == .publicIP {
                        Text("Checks public IPv4 and IPv6 with ipify about every 5 minutes.")
                            .font(.caption).foregroundStyle(.secondary)
                    } else if rule.metric.usesWeatherLocation {
                        let places = PlacesPreferences.places(from: storedPlaces).filter { $0.forecastLocation != nil }
                        Picker("Location", selection: Binding(
                            get: { rule.weatherPlace },
                            set: { rule.weatherLocation = $0 == .selected ? nil : $0 }
                        )) {
                            Text("Selected in Places").tag(WeatherAlertLocation.selected)
                            Text("Current Location").tag(WeatherAlertLocation.current)
                            if case .saved(let id) = rule.weatherPlace, !places.contains(where: { $0.id == id }) {
                                Text("Saved place unavailable").tag(WeatherAlertLocation.saved(id))
                            }
                            ForEach(places) { place in
                                Text(place.name).tag(WeatherAlertLocation.saved(place.id))
                            }
                        }
                        if model.notificationsEnabled, rule.enabled, rule.weatherPlace == .current, let weatherLocation {
                            WeatherRuleLocationAccess(provider: weatherLocation)
                        }
                        if rule.metric == .weatherAdvisory {
                            Text("Sends location coordinates to the U.S. National Weather Service. Coverage follows the NWS service area.")
                                .font(.caption).foregroundStyle(.secondary)
                        } else {
                            Picker("Report", selection: Binding(
                                get: { rule.weatherReport },
                                set: { rule.weatherContent = $0 }
                            )) {
                                ForEach(WeatherAlertContent.allCases) { Text(LocalizedStringKey($0.rawValue)).tag($0) }
                            }
                            Picker("Time zone", selection: Binding(
                                get: { rule.weatherScheduleClock },
                                set: { rule.weatherClock = $0 == .forecastLocation ? nil : $0 }
                            )) {
                                Text("Mac time zone").tag(WeatherAlertClock.mac)
                                Text("Forecast location").tag(WeatherAlertClock.forecastLocation)
                            }
                            DatePicker("Time", selection: Binding(
                                get: { Date(timeIntervalSince1970: Double(rule.weatherMinute * 60)) },
                                set: { date in
                                    var clock = Calendar(identifier: .gregorian)
                                    clock.timeZone = .gmt
                                    rule.dailyMinute = clock.component(.hour, from: date) * 60 + clock.component(.minute, from: date)
                                }
                            ), displayedComponents: .hourAndMinute)
                            .environment(\.timeZone, .gmt)
                        }
                    } else if rule.metric == .batteryCharged {
                        Text("Notifies when the internal battery finishes charging or when you reconnect power with the battery already charged.")
                            .font(.caption).foregroundStyle(.secondary)
                    } else if rule.metric == .batteryLow {
                        Text("Notifies below 10% on battery power. Clears the notification above 10% or when you reconnect power.")
                            .font(.caption).foregroundStyle(.secondary)
                    } else if rule.metric == .powerSource {
                        Text("Notifies when the Mac switches power sources.")
                            .font(.caption).foregroundStyle(.secondary)
                    } else if rule.metric == .daylightSaving {
                        Picker("Remind me", selection: Binding(
                            get: { rule.daylightNotice },
                            set: { rule.daylightSavingNotice = $0 }
                        )) {
                            ForEach(DaylightSavingNotice.allCases) { Text(LocalizedStringKey($0.title)).tag($0) }
                        }
                        Picker("Time zone", selection: $rule.daylightSavingTimeZoneID) {
                            Text("Mac time zone").tag(String?.none)
                            if let zone = rule.daylightSavingTimeZoneID, !Self.daylightZoneIDs.contains(zone) {
                                Text(zone).tag(Optional(zone))
                            }
                            ForEach(Self.daylightZoneIDs, id: \.self) { zone in
                                Text(zone.replacingOccurrences(of: "_", with: " ")).tag(Optional(zone))
                            }
                        }
                    }
                }
                .padding(9)
                .background(.quaternary.opacity(0.35), in: RoundedRectangle(cornerRadius: 8))
            }
        }
    }

    private func addNotificationRule() {
        model.rules.append(.newCPU())
    }

    private func thresholdFields(for rule: Binding<AlertRule>) -> some View {
        let metric = rule.wrappedValue.metric
        return VStack(alignment: .leading, spacing: 6) {
            if metric == .accessoryBattery {
                targetPicker("Any accessory", targets: accessoryTargets(selected: rule.wrappedValue.target),
                             selection: rule.target)
            } else if metric.hasProcessTarget {
                targetPicker("Choose an application or process",
                             targets: metric.targets(in: snapshot), selection: rule.target)
                if metric == .processCPU {
                    Text("100% equals one logical core.")
                        .font(.caption).foregroundStyle(.secondary)
                }
            } else if metric.canSelectTarget {
                if metric.hasVolumeTarget {
                    volumeTargetPicker(for: rule)
                } else {
                    targetPicker("Any sensor",
                                 targets: metric.targets(in: snapshot, recordedTemperatureNames: recordedTemperatureNames,
                                                         sensorDetail: sensorDetail),
                                 selection: rule.target)
                }
                if rule.wrappedValue.target == nil {
                    Text("Each target is timed separately.")
                        .font(.caption).foregroundStyle(.secondary)
                }
                if metric.hasVolumeTarget {
                    Text((includeReclaimableSpace ? "Includes reclaimable space (Storage setting)."
                                                 : "Excludes reclaimable space (Storage setting).") as LocalizedStringKey)
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
            if metric == .battery {
                Picker("Battery state", selection: rule.batteryMode) {
                    Text("Not charging").tag(BatteryRuleMode?.none)
                    ForEach(BatteryRuleMode.allCases) { Text(LocalizedStringKey($0.rawValue)).tag(Optional($0)) }
                }
            } else if metric == .batteryLevelReached {
                Picker("Battery state", selection: Binding(
                    get: { rule.wrappedValue.batteryReachMode },
                    set: { rule.batteryMode.wrappedValue = $0 }
                )) {
                    ForEach(BatteryRuleMode.allCases) { Text(LocalizedStringKey($0.rawValue)).tag($0) }
                }
                Text("Follows the internal battery’s power source. Connecting or disconnecting power can trigger a reminder if the level already meets the threshold.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            HStack {
                if metric == .memoryPressure {
                    Picker("At or above", selection: Binding(
                        get: { rule.wrappedValue.pressureLevel },
                        set: { rule.threshold.wrappedValue = Double($0.rawValue) }
                    )) {
                        ForEach(MemoryPressure.allCases.filter { $0 != .normal }) {
                            Text(LocalizedStringKey($0.label)).tag($0)
                        }
                    }
                } else {
                    if metric == .batteryLevelReached {
                        Text("Reaches")
                    } else if rule.wrappedValue.usesFallingThreshold {
                        Text("Falls to or below")
                    } else {
                        Picker("Condition", selection: Binding(
                            get: { rule.wrappedValue.comparison },
                            set: { rule.thresholdComparison.wrappedValue = $0 }
                        )) {
                            ForEach(metric.thresholdComparisons, id: \.self) { comparison in
                                Text(LocalizedStringKey(comparison.rawValue)).tag(comparison)
                            }
                        }
                        .labelsHidden()
                    }
                    if metric == .temperature {
                        let threshold = Binding(
                            get: { temperatureUnit.value(rule.threshold.wrappedValue) ?? 0 },
                            set: { displayed in
                                guard let celsius = temperatureUnit.celsiusValue(displayed) else { return }
                                rule.threshold.wrappedValue = min(metric.upperBound, max(0, celsius))
                            }
                        )
                        TextField("Threshold", value: threshold, format: .number)
                            .frame(width: 72)
                            .id(temperatureUnit)
                        Text(temperatureUnit.symbol)
                    } else if metric == .freeMemory {
                        let unit = rule.wrappedValue.memoryThresholdUnit
                        let threshold = Binding(
                            get: { unit.displayValue(forGigabytes: rule.threshold.wrappedValue) },
                            set: { displayed in
                                guard displayed.isFinite else { return }
                                rule.threshold.wrappedValue = unit.gigabytes(forDisplayValue:
                                    min(metric.upperBound, max(0, displayed)))
                            }
                        )
                        TextField("Threshold", value: threshold, format: .number)
                            .frame(width: 72)
                            .id(unit)
                        Picker("Unit", selection: Binding(
                            get: { rule.wrappedValue.memoryThresholdUnit },
                            set: { rule.freeMemoryRuleUnit.wrappedValue = $0 }
                        )) {
                            ForEach(FreeMemoryRuleUnit.allCases, id: \.self) { unit in
                                Text(unit.rawValue).tag(unit)
                            }
                        }
                        .labelsHidden()
                        .frame(width: 66)
                    } else if rule.wrappedValue.usesBatteryRemainingCrossing {
                        let threshold = Binding(
                            get: { rule.threshold.wrappedValue },
                            set: { minutes in
                                rule.threshold.wrappedValue = rule.wrappedValue.batteryTimeThreshold(forEnteredMinutes: minutes)
                            }
                        )
                        TextField("Threshold", value: threshold, format: .number)
                            .frame(width: 72)
                        Text(metric.unit)
                    } else {
                        TextField("Threshold", value: rule.threshold, format: .number)
                            .frame(width: 72)
                            .onSubmit {
                                rule.threshold.wrappedValue = min(metric.upperBound, max(0, rule.threshold.wrappedValue))
                            }
                        if !metric.unit.isEmpty { Text(metric.unit) }
                    }
                }
                Spacer(minLength: 4)
                if rule.wrappedValue.showsDuration {
                    if let range = metric.durationRange {
                        TextField("Duration in seconds", value: rule.seconds, format: .number.grouping(.never))
                            .frame(width: 50)
                            .accessibilityLabel("Duration in seconds")
                            .onSubmit {
                                rule.seconds.wrappedValue = min(range.upperBound, max(range.lowerBound, rule.seconds.wrappedValue))
                            }
                        Text("s")
                    } else {
                        Stepper("\(rule.wrappedValue.seconds) s", value: rule.seconds, in: 0...600, step: 3)
                            .fixedSize()
                    }
                }
            }
            if metric.supportsRearmDelay {
                Stepper(value: Binding(
                    get: { rule.wrappedValue.rearmDelay },
                    set: { rule.rearmDelaySeconds.wrappedValue = $0 == 0 ? nil : $0 }
                ), in: 0...600, step: 15) {
                    if rule.wrappedValue.rearmDelay == 0 {
                        Text("Rearm immediately after recovery")
                    } else {
                        Text("Rearm \(rule.wrappedValue.rearmDelay) s after recovery")
                    }
                }
            }
            if metric == .batteryRemaining {
                Text("Uses macOS’s estimate while the internal battery is discharging.")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
    }

    private func volumeTargetPicker(for rule: Binding<AlertRule>) -> some View {
        let targets = rule.wrappedValue.metric.targets(in: snapshot)
        let selected = rule.wrappedValue.target
        let legacyPath = selected.flatMap { $0.hasPrefix("/") ? $0 : nil }
        let mountedAtLegacyPath = snapshot?.volumes.first { $0.id == legacyPath }
        let selection = Binding<String?>(
            get: { rule.wrappedValue.target },
            set: { id in
                var updated = rule.wrappedValue
                updated.target = id
                updated.volumeName = targets.first { $0.id == id }?.name
                rule.wrappedValue = updated
            }
        )

        return VStack(alignment: .leading, spacing: 4) {
            targetPicker("Any disk", targets: targets, selection: selection,
                         missingName: rule.wrappedValue.volumeName, legacyVolume: mountedAtLegacyPath)
            if let legacyPath {
                Text("Monitoring \(legacyPath). Reselect the volume to use its UUID when available.")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
    }

    private func accessoryTargets(selected: String?) -> [AlertTarget] {
        let targets = accessories.map { AlertTarget(id: $0.id, name: $0.displayName) }
        guard let selected, !targets.contains(where: { $0.id == selected }),
              var legacy = accessories.first(where: { $0.legacyID == selected }) else { return targets }
        legacy.addressSuffix = nil
        return targets + [AlertTarget(id: selected, name: String(localized: "\(legacy.displayName) (saved name)"))]
    }

    private func targetPicker(_ any: String, targets: [AlertTarget], selection: Binding<String?>,
                              missingName: String? = nil, legacyVolume: Volume? = nil) -> some View {
        Picker("Monitor", selection: selection) {
            Text(any).tag(String?.none)
            ForEach(targets) { Text($0.name).tag(Optional($0.id)) }
            if let selected = selection.wrappedValue, !targets.contains(where: { $0.id == selected }) {
                if let legacyVolume {
                    Text("\(legacyVolume.name) (mount path)").tag(Optional(selected))
                } else {
                    Text("\(missingName ?? unavailableTargetName(selected)) (unavailable)").tag(Optional(selected))
                }
            }
        }
    }

    private func unavailableTargetName(_ id: String) -> String {
        if id.hasPrefix("name:") { return String(id.dropFirst("name:".count)) }
        if id.hasPrefix("app:") {
            return URL(fileURLWithPath: String(id.dropFirst("app:".count))).deletingPathExtension().lastPathComponent
        }
        return id
    }

    private var notificationSetup: some View {
        GroupBox("Notification setup") {
            VStack(alignment: .leading, spacing: 6) {
                ForEach(NotificationStyle.allCases) { style in
                    HStack {
                        Text(LocalizedStringKey(style.rawValue))
                        Text(style.sender).foregroundStyle(.secondary)
                        Spacer()
                        if pendingPermission != style, notificationPermissions[style] == .requestable {
                            Button("Allow notifications") { requestNotifications(style) }
                                .disabled(pendingPermission != nil)
                        } else {
                            Text(permissionLabel(for: style)).foregroundStyle(.secondary)
                        }
                    }
                }
                HStack {
                    Spacer()
                    Button("Check again") { Task { await refreshNotificationPermissions() } }
                        .disabled(pendingPermission != nil)
                    Button("Open Notification Settings") {
                        if let url = URL(string: "x-apple.systempreferences:com.apple.Notifications-Settings.extension") {
                            NSWorkspace.shared.open(url)
                        }
                    }
                }
            }
        }
        .task { await refreshNotificationPermissions() }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            Task { await refreshNotificationPermissions() }
        }
    }

    private func permissionLabel(for style: NotificationStyle) -> LocalizedStringKey {
        if pendingPermission == style { return "Checking…" }
        switch notificationPermissions[style] {
        case .ready: return "Ready"
        case .denied: return "Notifications off"
        case .styleMismatch: return style == .temporary ? "Set style to Temporary" : "Set style to Persistent"
        case .unavailable: return "Status unavailable"
        case .requestable, nil: return "Checking…"
        }
    }

    @MainActor
    private func refreshNotificationPermissions() async {
        guard pendingPermission == nil else { return }
        let refresh = UUID()
        permissionRefresh = refresh
        async let temporary = LocalNotification.permission(.temporary)
        async let persistent = LocalNotification.permission(.persistent)
        let results = await (temporary, persistent)
        guard permissionRefresh == refresh, !Task.isCancelled else { return }
        notificationPermissions = [.temporary: results.0, .persistent: results.1]
    }

    private func requestNotifications(_ style: NotificationStyle) {
        guard pendingPermission == nil else { return }
        pendingPermission = style
        permissionRefresh = UUID()
        Task {
            let otherStyle: NotificationStyle = style == .temporary ? .persistent : .temporary
            async let otherPermission = LocalNotification.permission(otherStyle)
            notificationPermissions[style] = await LocalNotification.permission(style, requesting: true)
            notificationPermissions[otherStyle] = await otherPermission
            pendingPermission = nil
        }
    }
}

private struct WeatherRuleLocationAccess: View {
    @ObservedObject var provider: WeatherLocationProvider

    var body: some View {
        switch provider.status {
        case .needsPermission:
            Button("Allow Location Access") { provider.requestExplicitly() }
        case .locating:
            ProgressView().controlSize(.small).accessibilityLabel("Finding current location")
        case .available:
            EmptyView()
        case .denied:
            Text("Enable PulseDeck under System Settings → Privacy & Security → Location Services.")
                .font(.caption).foregroundStyle(.secondary)
        case .unavailable:
            Button("Retry Location") { provider.requestExplicitly() }
        }
    }
}
