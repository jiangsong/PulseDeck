import Darwin
import Foundation
import IOKit
import IOKit.ps
import Metal
import Telemetry

struct Volume: Identifiable, Codable, Sendable {
    let id: String
    let name: String
    let capacity: Int64
    let free: Int64
    var importantFree: Int64? = nil
    var uuid: String? = nil
    var networkID: String? = nil
    var isRemovable: Bool? = nil
    var mountIdentity: Data? = nil
    var isVirtualMedia: Bool? = nil

    var visibilityID: String { networkID.map { "network:" + $0 } ?? uuid.map { "uuid:" + $0 } ?? "path:" + id }

    func available(includingReclaimable: Bool) -> Int64 {
        let available = includingReclaimable ? max(free, importantFree ?? free) : free
        return max(0, min(capacity, available))
    }

    var reclaimableEstimate: Int64? {
        guard capacity > 0, let importantFree, importantFree >= 0 else { return nil }
        return available(includingReclaimable: true) - available(includingReclaimable: false)
    }
}

enum BatteryWarning: String, Codable {
    case normal, low, critical

    init?(systemLevel: IOPSLowBatteryWarningLevel) {
        switch systemLevel {
        case kIOPSLowBatteryWarningNone: self = .normal
        case kIOPSLowBatteryWarningEarly: self = .low
        case kIOPSLowBatteryWarningFinal: self = .critical
        default: return nil
        }
    }
}

struct Battery: Codable {
    private static let optimizedChargingKey = "Optimized Battery Charging Engaged"

    let name: String
    let percent: Double
    let charging: Bool
    let state: String
    let minutesRemaining: Int?
    var isInternal: Bool? = nil
    var isCharged: Bool? = nil
    var isUPS: Bool? = nil
    var sourceID: Int? = nil
    var optimizedChargingEngaged: Bool? = nil

    var isDraining: Bool { !charging && state == kIOPSBatteryPowerValue }
    var isOnline: Bool { state != kIOPSOffLineValue }
    var isOnACPower: Bool { state == kIOPSACPowerValue }
    var isChargingOnHold: Bool {
        isInternal == true && isOnACPower && !charging && optimizedChargingEngaged == true
    }

    var historyID: String? {
        if isInternal == true { return "internal" }
        guard isUPS == true, let sourceID else { return nil }
        return "ups:\(sourceID):\(name)"
    }

    var displayName: String { isUPS == true && name != "UPS" ? name + " · UPS" : name }

    var status: String {
        if state == kIOPSOffLineValue { return "Offline" }
        if charging { return "Charging" }
        if isDraining { return isUPS == true ? "On UPS battery" : "Discharging" }
        if isChargingOnHold { return "Charging on hold" }
        if isCharged == true { return "Charged" }
        return isOnACPower ? "On AC power" : "Unavailable"
    }

    static func decodePowerSource(_ info: [String: Any]) -> Battery? {
        guard info[kIOPSIsPresentKey] as? Bool != false,
              let current = info[kIOPSCurrentCapacityKey] as? Double,
              let maximum = info[kIOPSMaxCapacityKey] as? Double,
              current.isFinite, maximum.isFinite, current >= 0, maximum > 0 else { return nil }
        let type = info[kIOPSTypeKey] as? String
        let state = info[kIOPSPowerSourceStateKey] as? String ?? ""
        let charging = info[kIOPSIsChargingKey] as? Bool ?? false
        let ups = type == kIOPSUPSType
        let minutes: Int?
        if state == kIOPSOffLineValue {
            minutes = nil
        } else if charging {
            minutes = info[kIOPSTimeToFullChargeKey] as? Int
        } else if state == kIOPSBatteryPowerValue {
            minutes = info[kIOPSTimeToEmptyKey] as? Int
        } else {
            minutes = nil
        }
        return Battery(name: info[kIOPSNameKey] as? String ?? (ups ? "UPS" : "Battery"),
                       percent: min(1, current / maximum), charging: charging, state: state,
                       minutesRemaining: minutes.flatMap { $0 >= 0 ? $0 : nil },
                       isInternal: type == kIOPSInternalBatteryType,
                       isCharged: info[kIOPSIsChargedKey] as? Bool,
                       isUPS: ups, sourceID: info[kIOPSPowerSourceIDKey] as? Int,
                       optimizedChargingEngaged: (info[optimizedChargingKey] as? NSNumber).flatMap {
                           switch $0.doubleValue {
                           case 0: return false
                           case 1: return true
                           default: return nil
                           }
                       })
    }
}

struct AccessoryBattery: Identifiable {
    static let monitoringKey = "PulseDeck.Power.monitorBluetooth"

    static func monitoringEnabled(in defaults: UserDefaults) -> Bool {
        defaults.object(forKey: monitoringKey) as? Bool ?? true
    }

    var id: String { address.map { "bluetooth:\($0)|\(component)" } ?? legacyID }
    static let historyPrefix = "accessory:"
    var historyID: String { Self.historyPrefix + id }
    var legacyID: String { name + "|" + component }
    var deviceDisplayName: String { addressSuffix.map { "\(name) · \($0)" } ?? name }
    var displayName: String {
        component == "Main" ? deviceDisplayName : "\(deviceDisplayName) · \(component)"
    }

    let name: String
    let component: String
    let percent: Double
    var address: String? = nil
    var addressSuffix: String? = nil
    var powerSource: PowerSource? = nil

    func matches(target: String?) -> Bool {
        target == nil || target == id || target == legacyID
    }
}

enum PowerSource: String, Codable {
    case adapter = "Power adapter", battery = "Battery", ups = "UPS"

    init?(iopsValue: String) {
        switch iopsValue {
        case kIOPMACPowerKey: self = .adapter
        case kIOPMBatteryPowerKey: self = .battery
        case kIOPMUPSPowerKey: self = .ups
        default: return nil
        }
    }
}

enum MemoryPressure: Int32, CaseIterable, Identifiable {
    case normal = 1, warning = 2, critical = 4

    static func fraction(wired: UInt64, compressed: UInt64, total: UInt64) -> Double? {
        guard total > 0 else { return nil }
        return min(1, (Double(wired) + Double(compressed)) / Double(total))
    }

    var id: Self { self }
    var label: String {
        switch self {
        case .normal: return "Normal"
        case .warning: return "Warning"
        case .critical: return "Critical"
        }
    }
}

struct Graphics: Codable {
    let name: String
    let utilization: Double?
    let renderer: Double?
    let tiler: Double?
    let memoryAllocated: UInt64?
    let memoryInUse: UInt64?
    var registryPath: String? = nil
    var dedicatedMemory: DedicatedGraphicsMemory? = nil
    var processActivity: [GraphicsProcessActivity]? = nil
    var clocks: GraphicsClocks? = nil
    var board: GraphicsBoardReadings? = nil
    var registryID: UInt64? = nil
    var isPowered: Bool? = nil

    static func powerState(_ properties: [String: Any]) -> Bool? {
        guard let highest = (properties["MaxPowerState"] as? NSNumber)?.intValue, highest > 0,
              let current = (properties["CurrentPowerState"] as? NSNumber)?.intValue,
              (0...highest).contains(current) else { return nil }
        return current > 0
    }

    static func combinedReadings(_ graphics: [Self], displayDevices: Set<UInt64>?) -> [Self] {
        guard graphics.count > 1, let displayDevices, !displayDevices.isEmpty else { return graphics }
        return graphics.filter { gpu in
            guard gpu.isPowered == false, let registryID = gpu.registryID else { return true }
            return displayDevices.contains(registryID)
        }
    }

    static func isCompatibilityAccelerator(_ registryPath: String) -> Bool {
        registryPath.hasPrefix("IOService:/IOResources/IOKitRegistryCompatibility/")
    }

    var sensorDeviceName: String {
        // Use the PCI route when reported so identical cards in different slots keep separate histories.
        let addresses = registryPath?.split(separator: "/").compactMap {
            $0.split(separator: "@", maxSplits: 1).dropFirst().first.map(String.init)
        } ?? []
        return addresses.isEmpty ? name : "\(name) [\(addresses.joined(separator: "/"))]"
    }

    var clockSensorReadings: [Sensor] {
        guard let clocks else { return [] }
        let device = sensorDeviceName
        return [(clocks.coreMHz, GraphicsClocks.coreLabel),
                (clocks.memoryMHz, GraphicsClocks.memoryLabel)].compactMap { value, label in
            value.map { Sensor(name: "\(device) · \(label)", value: $0, kind: .frequency) }
        }
    }

    var boardSensorReadings: [Sensor] {
        board?.sensorReadings(device: sensorDeviceName) ?? []
    }
}

struct GraphicsBoardReadings: Codable {
    let temperature: Double?
    let power: Double?
    let fanRPM: Double?
    let fanPercent: Double?

    private static let metrics: [(label: String, kind: SensorKind, value: KeyPath<Self, Double?>)] = [
        ("GPU board temperature", .temperature, \.temperature),
        ("GPU board power", .power, \.power),
        ("GPU fan speed", .fan, \.fanRPM),
        ("GPU fan duty", .fanDuty, \.fanPercent)
    ]

    static func sensorKind(named name: String) -> SensorKind? {
        metrics.first { name.hasSuffix(" · " + $0.label) }?.kind
    }

    static func isTemperatureSensor(_ name: String) -> Bool {
        sensorKind(named: name) == .temperature
    }

    func sensorReadings(device: String) -> [Sensor] {
        Self.metrics.compactMap { metric in
            self[keyPath: metric.value].map {
                Sensor(name: "\(device) · \(metric.label)", value: $0, kind: metric.kind)
            }
        }
    }

    init?(statistics: [String: Any]) {
        func reading(_ key: String, in range: ClosedRange<Double>) -> Double? {
            guard let number = statistics[key] as? NSNumber,
                  CFGetTypeID(number) != CFBooleanGetTypeID() else { return nil }
            let value = number.doubleValue
            return range.contains(value) ? value : nil
        }
        temperature = reading("Temperature(C)", in: -50...180)
        power = reading("Total Power(W)", in: 0...Double.greatestFiniteMagnitude)
        fanRPM = reading("Fan Speed(RPM)", in: 0...Double.greatestFiniteMagnitude)
        fanPercent = reading("Fan Speed(%)", in: 0...100)
        guard temperature != nil || power != nil || fanRPM != nil || fanPercent != nil else { return nil }
    }
}

struct GraphicsClocks: Codable {
    static let coreLabel = "GPU core clock"
    static let memoryLabel = "GPU memory clock"

    let coreMHz: Double?
    let memoryMHz: Double?

    static func isSensorName(_ name: String) -> Bool {
        name.hasSuffix(" · " + coreLabel) || name.hasSuffix(" · " + memoryLabel)
    }

    init?(statistics: [String: Any]) {
        func frequency(_ key: String) -> Double? {
            guard let number = statistics[key] as? NSNumber,
                  CFGetTypeID(number) != CFBooleanGetTypeID() else { return nil }
            let value = number.doubleValue
            return value.isFinite && value >= 0 ? value : nil
        }
        coreMHz = frequency("Core Clock(MHz)")
        memoryMHz = frequency("Memory Clock(MHz)")
        guard coreMHz != nil || memoryMHz != nil else { return nil }
    }
}

struct DedicatedGraphicsMemory: Codable {
    let used: UInt64?
    let free: UInt64?
    let capacity: UInt64?

    static func read(statistics: [String: Any], hasUnifiedMemory: Bool?,
                     property: (String) -> Any? = { _ in nil }) -> Self? {
        guard hasUnifiedMemory != true else { return nil }
        func capacityValue(_ key: String, unit: UInt64) -> UInt64? {
            func convert(_ raw: Any?) -> UInt64? {
                guard let count = bytes(raw), count > 0 else { return nil }
                let (value, overflow) = count.multipliedReportingOverflow(by: unit)
                return overflow ? nil : value
            }
            return convert(statistics[key]) ?? convert(property(key))
        }
        let capacity = capacityValue("VRAM,totalMB", unit: 1_048_576)
            ?? capacityValue("VRAM,totalsize", unit: 1)
            ?? capacityValue("VRAM,memsize", unit: 1)
        func counter(_ key: String) -> UInt64? {
            guard let value = bytes(statistics[key]), capacity.map({ value <= $0 }) ?? true else { return nil }
            return value
        }
        var used = counter("vramUsedBytes")
        var free = counter("vramFreeBytes")
        if capacity != nil || hasUnifiedMemory == false {
            used = used ?? counter("inUseVidMemoryBytes")
        }
        // Some Intel drivers mirror the video-memory counters in GART. A matching capacity
        // and a known dedicated-memory device are required before using that accounting.
        if used == nil, free == nil, hasUnifiedMemory == false,
           let capacity, bytes(statistics["gartSizeBytes"]) == capacity {
            used = counter("gartUsedBytes")
            free = counter("gartFreeBytes")
        }
        if let capacity {
            if let used, free == nil { free = capacity - used }
            if let free, used == nil { used = capacity - free }
        }
        guard capacity != nil || used != nil || free != nil else { return nil }
        return Self(used: used, free: free, capacity: capacity)
    }

    private static func bytes(_ raw: Any?) -> UInt64? {
        if let value = raw as? NSNumber {
            guard CFGetTypeID(value) != CFBooleanGetTypeID() else { return nil }
            return UInt64(value.stringValue) ?? UInt64(exactly: value.doubleValue)
        }
        if let value = raw as? Data {
            switch value.count {
            case 4: return value.withUnsafeBytes { UInt64(UInt32(littleEndian: $0.loadUnaligned(as: UInt32.self))) }
            case 8: return value.withUnsafeBytes { UInt64(littleEndian: $0.loadUnaligned(as: UInt64.self)) }
            default: return nil
            }
        }
        return (raw as? String).flatMap { UInt64($0) }
    }
}

struct BatteryHealth: Codable {
    static let currentSensor = "Battery current"
    static let powerSensor = "Battery power"

    let cycles: Int?
    let capacity: Double?
    let voltage: Double?
    let current: Double?
    let temperature: Double?
    var adapterConnected: Bool? = nil
    var condition: String? = nil
    var designCharge: Double? = nil
    var fullCharge: Double? = nil
    var cellVoltages: [Double?]? = nil

    var conditionLabel: String? {
        switch condition {
        case "Good", "Normal": String(localized: "Normal")
        case "Fair": String(localized: "Fair")
        case "Poor": String(localized: "Poor")
        case "Check Battery", "Permanent Battery Failure", "Service Battery", "Service Recommended":
            String(localized: "Service Recommended")
        case "Unknown": String(localized: "Unknown")
        default: condition
        }
    }

    static func capacityEstimate(design: Double?, fullCharge: Double?) -> Double? {
        guard let design = validCharge(design), let fullCharge = validCharge(fullCharge) else { return nil }
        return fullCharge / design
    }

    static func validCharge(_ charge: Double?) -> Double? {
        guard let charge, charge.isFinite, charge > 0 else { return nil }
        return charge
    }

    static func fullChargeCapacity(raw: Double?, full: Double?, legacy: Double?) -> Double? {
        // Modern batteries may publish MaxCapacity as a percentage.
        let legacyCharge = legacy.flatMap { $0 > 100 ? $0 : nil }
        return [raw, full, legacyCharge].lazy.compactMap(validCharge).first
    }

    static func decodeCellVoltages(_ values: [Any]?) -> [Double?]? {
        guard let values else { return nil }
        let voltages: [Double?] = values.map { value in
            guard let number = value as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID(),
                  (1...6000).contains(number.doubleValue) else { return nil }
            return number.doubleValue / 1000
        }
        return voltages.contains { $0 != nil } ? voltages : nil
    }

    var power: Double? {
        guard let voltage, voltage.isFinite, voltage > 0, let current, current.isFinite else { return nil }
        let watts = voltage * current
        return watts.isFinite ? watts : nil
    }
}

struct BatteryHealthReport {
    let maximumCapacity: Double?
    let condition: String?

    static func readSystem() -> Self? {
        let profiler = "/usr/sbin/system_profiler"
        let arguments = ["-json", "-timeout", "5", "-detailLevel", "mini", "SPPowerDataType"]
        #if arch(x86_64)
        var translated: Int32 = 0
        var size = MemoryLayout.size(ofValue: translated)
        // The translated profiler can omit maximum capacity on Apple Silicon.
        if sysctlbyname("sysctl.proc_translated", &translated, &size, nil, 0) == 0, translated == 1 {
            return SupplementalReader.run("/usr/bin/arch", ["-arm64", profiler] + arguments).flatMap(decode)
        }
        #endif
        return SupplementalReader.run(profiler, arguments).flatMap(decode)
    }

    static func decode(_ data: Data) -> Self? {
        guard let report = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let entries = report["SPPowerDataType"] as? [[String: Any]],
              let health = entries.lazy.compactMap({ $0["sppower_battery_health_info"] as? [String: Any] }).first else { return nil }
        let capacity = (health["sppower_battery_health_maximum_capacity"] as? String)?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let percent = capacity.flatMap { reading -> Double? in
            guard reading.hasSuffix("%"),
                  let value = Double(reading.dropLast().trimmingCharacters(in: .whitespaces)),
                  value > 0, value <= 100 else { return nil }
            return value / 100
        }
        let condition = (health["sppower_battery_health"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        return Self(maximumCapacity: percent, condition: condition.flatMap { $0.isEmpty ? nil : $0 })
    }
}

private final class BatteryHealthRefresh {
    private let lock = NSLock()
    private let queue = DispatchQueue(label: "PulseDeck.battery-health", qos: .utility)
    private var report: BatteryHealthReport?
    private var nextRead: TimeInterval = 0
    private var reading = false

    func latest() -> BatteryHealthReport? {
        lock.withLock {
            if !reading, ProcessInfo.processInfo.systemUptime >= nextRead {
                reading = true
                queue.async { [self] in
                    let result = BatteryHealthReport.readSystem()
                    lock.withLock {
                        report = result
                        nextRead = ProcessInfo.processInfo.systemUptime + 60
                        reading = false
                    }
                }
            }
            return report
        }
    }
}

enum SensorKind: String, Codable, CaseIterable {
    case temperature, fan, voltage, current, power, frequency, light, fanDuty, multiplier

    var title: String {
        switch self {
        case .temperature: return "Temperature"
        case .fan: return "Fan speed"
        case .voltage: return "Voltage"
        case .current: return "Current"
        case .power: return "Power"
        case .frequency: return "Frequency"
        case .light: return "Light"
        case .fanDuty: return "Fan duty"
        case .multiplier: return String(localized: "CPU multiplier")
        }
    }

    var unit: String {
        switch self {
        case .temperature: return "°C"
        case .fan: return "rpm"
        case .voltage: return "V"
        case .current: return "A"
        case .power: return "W"
        case .frequency: return "MHz"
        case .light: return "lux"
        case .fanDuty: return "%"
        case .multiplier: return "×"
        }
    }

    var decimals: Int {
        switch self {
        case .fan, .frequency, .fanDuty: return 0
        case .temperature: return 1
        default: return 2
        }
    }

    func readingText(_ value: Double, temperatureUnit: TemperatureUnit, decimals: Int) -> String {
        if self == .temperature { return temperatureUnit.text(value, decimals: decimals) }
        return value.formatted(.number.precision(.fractionLength(decimals))) + " " + unit
    }
}

enum ChipFrequency: String, CaseIterable {
    case efficiency = "CPU efficiency cores frequency"
    case performance = "CPU performance cores frequency"
    case superCores = "CPU super cores frequency"
    case graphics = "GPU frequency"

    func reading(_ value: Double?) -> Sensor? {
        guard let value, value.isFinite, value > 0 else { return nil }
        return Sensor(name: rawValue, value: value, kind: .frequency)
    }
}

enum ThermalDomain: String, Codable, CaseIterable {
    case cpuEfficiency, cpuPerformance, cpuSuper, gpu

    var temperatureName: String {
        switch self {
        case .cpuEfficiency: return "CPU efficiency temperature"
        case .cpuPerformance: return "CPU performance temperature"
        case .cpuSuper: return "CPU super core temperature"
        case .gpu: return "GPU temperature"
        }
    }

    func containsTemperature(named name: String) -> Bool {
        name == temperatureName || (name.hasPrefix(temperatureName + " (") && name.hasSuffix(")"))
    }
}

struct Sensor: Codable {
    static let ambientLightName = "Ambient light"
    static let packageMultiplierName = "CPU Package Multiplier"
    static let averageMultiplierName = "CPU Core Multiplier Average"

    let name: String
    let value: Double
    let isFan: Bool
    private let kind: SensorKind?
    let thermalDomain: ThermalDomain?
    let hidLocationID: UInt32?

    var category: SensorKind { kind ?? (isFan ? .fan : .temperature) }

    init(name: String, value: Double, kind: SensorKind, thermalDomain: ThermalDomain? = nil,
         hidLocationID: UInt32? = nil) {
        self.name = name
        self.value = value
        self.kind = kind
        self.isFan = kind == .fan
        self.thermalDomain = thermalDomain
        self.hidLocationID = hidLocationID
    }

    static func withChipTemperatureSummaries(_ sensors: [Sensor]) -> [Sensor] {
        let summaries: [Sensor] = ThermalDomain.allCases.compactMap { domain in
            let highest = sensors.lazy.filter { $0.thermalDomain == domain && $0.category == .temperature }
                .map(\.value).max()
            return highest.map { Sensor(name: domain.temperatureName, value: $0, kind: .temperature,
                                        thermalDomain: domain) }
        }
        return sensors + summaries
    }

    static func distinctHIDTemperatures(_ entries: [(sensor: Sensor, locationID: UInt32)]) -> [Sensor] {
        let products = Dictionary(grouping: entries, by: { $0.sensor.name })
        return products.keys.sorted().flatMap { name -> [Sensor] in
            guard let group = products[name],
                  let hottest = group.map(\.sensor).filter({ $0.value.isFinite }).max(by: { $0.value < $1.value })
            else { return [] }

            let locations = Dictionary(grouping: group.filter { $0.locationID != 0 }, by: \.locationID)
            guard locations.count > 1 else { return [hottest] }

            let individual = locations.keys.sorted().compactMap { location -> Sensor? in
                guard let locationReadings = locations[location],
                      let reading = locationReadings.map(\.sensor).filter({ $0.value.isFinite })
                        .max(by: { $0.value < $1.value })
                else { return nil }
                let bytes = [24, 16, 8, 0].map { UInt8(truncatingIfNeeded: location >> $0) }
                let printable = bytes.allSatisfy { (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0) }
                let key = printable ? String(decoding: bytes, as: UTF8.self) : String(format: "0x%08X", location)
                return Sensor(name: "\(name) (\(key))", value: reading.value, kind: .temperature,
                              thermalDomain: reading.thermalDomain, hidLocationID: location)
            }
            return [hottest] + individual
        }
    }
}

struct FanReading: Codable, Identifiable {
    enum FirmwareMode: Int {
        case automatic = 0, forced = 1, system = 3

        var title: String {
            switch self {
            case .automatic: "Automatic"
            case .forced: "Forced"
            case .system: "System-managed"
            }
        }
    }

    let id: Int
    let actualRPM: Double?
    let minimumRPM: Double?
    let maximumRPM: Double?
    let targetRPM: Double?
    let mode: Int?

    var name: String { "Fan \(id + 1)" }
    var firmwareMode: FirmwareMode? { mode.flatMap(FirmwareMode.init(rawValue:)) }

    init(index: Int, reading: PDFanReading) {
        id = index
        actualRPM = reading.actualRPM.isFinite ? reading.actualRPM : nil
        minimumRPM = reading.minimumRPM.isFinite ? reading.minimumRPM : nil
        maximumRPM = reading.maximumRPM.isFinite ? reading.maximumRPM : nil
        targetRPM = reading.targetRPM.isFinite ? reading.targetRPM : nil
        mode = reading.mode >= 0 ? Int(reading.mode) : nil
    }
}

enum CPUCoreType: String, Codable, CaseIterable {
    case superCore = "super"
    case performance, efficiency

    init?(code: UInt8) {
        switch code {
        case UInt8(ascii: "S"): self = .superCore
        case UInt8(ascii: "P"): self = .performance
        case UInt8(ascii: "E"): self = .efficiency
        default: return nil
        }
    }

    var label: String {
        switch self {
        case .superCore: "Super cores"
        case .performance: "Performance cores"
        case .efficiency: "Efficiency cores"
        }
    }

    var abbreviation: String {
        switch self {
        case .superCore: "S"
        case .performance: "P"
        case .efficiency: "E"
        }
    }
}

struct CPUExecutionUsage: Codable {
    let user: Double
    let system: Double

    var total: Double { min(1, user + system) }
}

struct IntelSMT {
    static let defaultsKey = "PulseDeck.CPU.combineHyperThreads"
    let physicalCount: Int
    let logicalCount: Int

    init?(physicalCount: Int, logicalCount: Int) {
        guard physicalCount > 0, logicalCount > 0, logicalCount.isMultiple(of: 2),
              logicalCount / 2 == physicalCount else { return nil }
        self.physicalCount = physicalCount
        self.logicalCount = logicalCount
    }

    static let current: Self? = {
        #if arch(x86_64)
        func readCount(_ name: String) -> Int? {
            var value: Int32 = 0
            var size = MemoryLayout.size(ofValue: value)
            guard sysctlbyname(name, &value, &size, nil, 0) == 0,
                  size == MemoryLayout<Int32>.size else { return nil }
            return Int(value)
        }
        guard readCount("sysctl.proc_translated") != 1,
              let physicalCount = readCount("hw.physicalcpu_max"),
              let logicalCount = readCount("hw.logicalcpu_max") else { return nil }
        return Self(physicalCount: physicalCount, logicalCount: logicalCount)
        #else
        return nil
        #endif
    }()

    func combinedUsage(_ threads: [CPUExecutionUsage?]) -> [CPUExecutionUsage?]? {
        guard threads.count == logicalCount else { return nil }
        // XNU numbers Intel logical CPUs in APIC topology order, with siblings adjacent.
        return (0..<physicalCount).map { index in
            guard let first = threads[2 * index], let second = threads[2 * index + 1] else { return nil }
            return CPUExecutionUsage(user: (first.user + second.user) / 2,
                                     system: (first.system + second.system) / 2)
        }
    }
}

struct CPUExecutionTicks {
    var user: UInt64 = 0
    var system: UInt64 = 0
    var idle: UInt64 = 0

    var usage: CPUExecutionUsage? {
        let total = Double(user + system + idle)
        guard total > 0 else { return nil }
        return CPUExecutionUsage(user: Double(user) / total, system: Double(system) / total)
    }

    mutating func add(_ ticks: Self) {
        user += ticks.user
        system += ticks.system
        idle += ticks.idle
    }
}

func cpuTickDelta(from previous: [UInt32], to current: [UInt32], at index: Int) -> CPUExecutionTicks {
    func delta(_ state: Int32) -> UInt64 {
        let offset = index + Int(state)
        return UInt64(current[offset] &- previous[offset])
    }
    return CPUExecutionTicks(user: delta(CPU_STATE_USER) + delta(CPU_STATE_NICE),
                             system: delta(CPU_STATE_SYSTEM), idle: delta(CPU_STATE_IDLE))
}

struct Snapshot: Codable {
    let date: Date
    let cpu: Double?
    let cores: [Double]
    let load: [Double]
    let uptime: Double
    let gpu: Double?
    var graphics: [Graphics]
    var efficiencyMHz: Double?
    var performanceMHz: Double?
    var graphicsMHz: Double?
    let memory: UInt64?
    let totalMemory: UInt64?
    let compressed: UInt64?
    let wired: UInt64?
    let swap: UInt64?
    let pressure: Int32?
    let read: Double?
    let write: Double?
    let download: Double?
    let upload: Double?
    let volumes: [Volume]
    let batteries: [Battery]
    let batteryHealth: BatteryHealth?
    var sensors: [Sensor]
    let assertions: [String]
    var processes: [ProcessRow]
    var powerSource: PowerSource? = nil
    var interfaces: [NetworkInterface]? = nil
    var pageIn: Double? = nil
    var pageOut: Double? = nil
    var pageInCount: UInt64? = nil
    var pageOutCount: UInt64? = nil
    var diskActivity: DiskActivity? = nil
    var disks: [DiskReading]? = nil
    var lowPowerMode: Bool? = nil
    var coreTypes: [CPUCoreType]? = nil
    var coreGroupUsage: [String: Double]? = nil
    var fans: [FanReading]? = nil
    var sleepAssertionOwners: [SleepAssertionOwner]? = nil
    var batteryWarning: BatteryWarning? = nil
    var cpuExecution: CPUExecutionUsage? = nil
    var coreExecution: [CPUExecutionUsage?]? = nil
    var physicalCoreExecution: [CPUExecutionUsage?]? = nil
    var coreGroupExecution: [String: CPUExecutionUsage]? = nil
    var memoryPressureFraction: Double? = nil
    var poweredOnTime: TimeInterval? = nil

    var sleepingTime: TimeInterval? {
        guard let poweredOnTime, poweredOnTime >= uptime else { return nil }
        return poweredOnTime - uptime
    }

    func menuDiskActivity(source: String) -> DiskActivity? {
        if source.isEmpty { return DiskActivity(read: read, write: write) }
        return disks?.first { $0.id == source }?.activity
    }

    func menuNetworkActivity(source: String?) -> NetworkThroughput? {
        guard let source else { return nil }
        if source.isEmpty { return NetworkThroughput(receive: download, send: upload) }
        return interfaces?.first { $0.name == source && $0.isUp }?.throughput
    }

    var memoryPressure: MemoryPressure? { pressure.flatMap(MemoryPressure.init(rawValue:)) }
    var memoryPressureLabel: String? {
        switch (memoryPressureFraction, memoryPressure) {
        case let (fraction?, level?): return percent(fraction) + " · " + level.label
        case let (fraction?, nil): return percent(fraction)
        case let (nil, level?): return level.label
        case (nil, nil): return nil
        }
    }
    func coreType(at index: Int) -> CPUCoreType? {
        guard let coreTypes, coreTypes.indices.contains(index) else { return nil }
        return coreTypes[index]
    }
    var internalBattery: Battery? { batteries.first { $0.isInternal == true && $0.isOnline } }
    var menuBattery: Battery? {
        if powerSource == .ups {
            let ups = batteries.filter { $0.isUPS == true && $0.isOnline }
            if let active = ups.first(where: \.isDraining) ?? ups.first { return active }
        }
        return internalBattery ?? batteries.first(where: \.isOnline)
    }

    func chipTemperature(_ domain: ThermalDomain) -> Double? {
        sensors.first { $0.thermalDomain == domain && $0.name == domain.temperatureName }?.value
    }

    mutating func removeFrequencies() {
        efficiencyMHz = nil
        performanceMHz = nil
        graphicsMHz = nil
        for index in graphics.indices { graphics[index].clocks = nil }
        sensors.removeAll { $0.category == .frequency }
    }
}

private struct MemoryPagingCounters {
    let pageIn: UInt64
    let pageOut: UInt64

    func changes(since previous: Self?) -> (pageIn: UInt64?, pageOut: UInt64?) {
        guard let previous else { return (nil, nil) }
        return (pageIn >= previous.pageIn ? pageIn - previous.pageIn : nil,
                pageOut >= previous.pageOut ? pageOut - previous.pageOut : nil)
    }
}

func rate(_ current: UInt64, _ previous: UInt64, _ seconds: Double) -> Double? {
    guard current >= previous, seconds > 0 else { return nil }
    return Double(current - previous) / seconds
}

final class Sampler {
    private var lastTime: Double?
    private var ticks: [UInt32] = []
    private lazy var coreTypes: [CPUCoreType]? = {
        var codes = [UInt8](repeating: 0, count: ProcessInfo.processInfo.processorCount)
        guard pd_cpu_core_types(&codes, codes.count) != 0 else { return nil }
        let types = codes.compactMap(CPUCoreType.init(code:))
        return types.count == codes.count ? types : nil
    }()
    private struct ProcessCounters {
        let entry: PDProcess
        let executablePath: String?
        let webAppBundlePath: String?
        let application: ProcessApplication?
    }

    private var processes: [Int32: ProcessCounters] = [:]
    private typealias ProcessResponsibility = @convention(c) (pid_t) -> pid_t
    private static let processResponsibility: ProcessResponsibility? = {
        guard let symbol = dlsym(UnsafeMutableRawPointer(bitPattern: -2),
                                 "responsibility_get_pid_responsible_for_pid") else { return nil }
        return unsafeBitCast(symbol, to: ProcessResponsibility.self)
    }()
    private var processCPUFallback = ProcessCPUFallback()
    private let processMemoryFallback = ProcessMemoryFallback()
    private var processDiskSampler = ProcessDiskSampler()
    private var graphicsProcesses = GraphicsProcessSampler()
    private var diskActivity = DiskActivitySampler()
    private var memoryPaging: MemoryPagingCounters?
    private var interfaceTraffic = InterfaceTrafficSampler()
    private var periodicSensors: [Sensor] = []
    static let currentModel: String? = {
        var model = [CChar](repeating: 0, count: 128)
        var length = model.count
        guard sysctlbyname("hw.model", &model, &length, nil, 0) == 0 else { return nil }
        return String(cString: model)
    }()
    private lazy var graphicsDevices = Dictionary(uniqueKeysWithValues: MTLCopyAllDevices().map {
        ($0.registryID, (name: $0.name, hasUnifiedMemory: $0.hasUnifiedMemory))
    })
    private var lastSystemDetails = -Double.infinity
    private let chipReader = pd_chip_create()
    private let networkCapacityRefresh = NetworkCapacityRefresh()
    private let batteryHealthRefresh = BatteryHealthRefresh()
    private var volumeMedia = VolumeMediaSampler()

    deinit {
        pd_chip_destroy(chipReader)
    }

    func waitForProcessMemoryFallback(until deadline: DispatchTime) {
        processMemoryFallback.waitForPendingRead(until: deadline)
    }

    func sample(networkMethod: NetworkSamplingMethod = .defaultMethod, packets: PacketCounterSnapshot? = nil,
                processDisk: ProcessDiskSnapshot? = nil, includeFrequency: Bool = true) -> Snapshot {
        let time = ProcessInfo.processInfo.systemUptime
        // MONOTONIC_RAW advances in sleep. systemUptime only counts awake time.
        var continuous = timespec()
        let poweredOnTime = clock_gettime(CLOCK_MONOTONIC_RAW, &continuous) == 0
            ? Double(continuous.tv_sec) + Double(continuous.tv_nsec) / 1_000_000_000
            : nil
        let seconds = lastTime.map { time - $0 }
        lastTime = time

        let states = Int(CPU_STATE_MAX)
        var newTicks = [UInt32](repeating: 0, count: ProcessInfo.processInfo.processorCount * states)
        let count = pd_cpu_ticks(&newTicks, newTicks.count)
        newTicks = Array(newTicks.prefix(count))
        let types = coreTypes.flatMap { count == 0 || $0.count == count / states ? $0 : nil }
        var cores: [Double] = []
        var coreExecution: [CPUExecutionUsage?] = []
        var allTicks = CPUExecutionTicks()
        var groupTicks: [CPUCoreType: CPUExecutionTicks] = [:]
        if ticks.count == newTicks.count {
            for index in stride(from: 0, to: count, by: states) {
                let delta = cpuTickDelta(from: ticks, to: newTicks, at: index)
                allTicks.add(delta)
                if let type = types?[index / states] {
                    groupTicks[type, default: CPUExecutionTicks()].add(delta)
                }
                coreExecution.append(delta.usage)
                cores.append(delta.usage?.total ?? 0)
            }
        }
        ticks = newTicks
        let cpuExecution = allTicks.usage
        let coreGroupExecution = Dictionary(uniqueKeysWithValues: groupTicks.compactMap { type, ticks in
            ticks.usage.map { (type.rawValue, $0) }
        })
        let coreGroupUsage = coreGroupExecution.mapValues(\.total)
        var load = [Double](repeating: 0, count: 3)
        let loadCount = getloadavg(&load, 3)
        var memory = PDMemory()
        let memoryAvailable = pd_memory(&memory) != 0
        let paging = memoryAvailable ? MemoryPagingCounters(pageIn: memory.pageIns, pageOut: memory.pageOuts) : nil
        let (pageIns, pageOuts) = paging?.changes(since: memoryPaging) ?? (nil, nil)
        memoryPaging = paging
        let pageRate: (UInt64?) -> Double? = { count in
            guard let count, let seconds, seconds > 0 else { return nil }
            return Double(count) / seconds * Double(memory.pageSize)
        }
        var pressure: Int32 = 0
        var pressureSize = MemoryLayout.size(ofValue: pressure)
        let pressureAvailable = sysctlbyname("kern.memorystatus_vm_pressure_level", &pressure, &pressureSize, nil, 0) == 0
        let pressureFraction = memoryAvailable ? MemoryPressure.fraction(wired: memory.wired,
                                                                         compressed: memory.compressed,
                                                                         total: memory.total) : nil

        let storage = diskActivity.sample(seconds: seconds)
        let network = interfaceTraffic.sample(seconds: seconds, method: networkMethod, packets: packets)

        let rows = sampleProcesses(seconds: seconds, processDisk: processDisk)
        let sleepAssertionOwners = SleepAssertionOwner.read(processes: rows)
        if time - lastSystemDetails >= 10 {
            periodicSensors = Self.readChipTemperatures()
            let lux = pd_hid_ambient_light()
            if lux.isFinite {
                periodicSensors.append(Sensor(name: Sensor.ambientLightName, value: lux, kind: .light))
            }
            lastSystemDetails = time
        }
        let graphics = gpuUsage(processes: rows, includeFrequency: includeFrequency)
        var chip = PDChipSample()
        pd_chip_sample(chipReader, includeFrequency ? 1 : 0, &chip)
        let performanceTier: ChipFrequency = types?.contains(.superCore) == true ? .superCores : .performance
        let efficiency = ChipFrequency.efficiency.reading(chip.efficiencyMHz)
        let performance = performanceTier.reading(chip.performanceMHz)
        let graphicsFrequency = ChipFrequency.graphics.reading(chip.graphicsMHz)
        let cardFrequencies = Dictionary(grouping: graphics.flatMap(\.clockSensorReadings), by: \.name)
        let cardSensors = Dictionary(grouping: graphics.flatMap(\.boardSensorReadings), by: \.name)
            .values.compactMap { $0.count == 1 ? $0.first : nil }
        let frequencies = [efficiency, performance, graphicsFrequency].compactMap { $0 }
            + cardFrequencies.values.compactMap { $0.count == 1 ? $0.first : nil }
        let health = batteryHealth()
        let powerSamples: [(String, Double)] = [
            ("CPU power", chip.cpuWatts), ("GPU power", chip.graphicsWatts),
            ("Neural Engine power", chip.neuralWatts), ("Memory power", chip.memoryWatts)
        ]
        let electrical: [Sensor] = powerSamples.compactMap { (name, reading) in
            guard reading.isFinite, reading >= 0 else { return nil }
            return Sensor(name: name, value: reading, kind: .power)
        } + batteryElectrical(health)
        let smc = Self.readSMC()
        let readings = (periodicSensors + smc.sensors + electrical + frequencies + cardSensors).sorted {
            $0.name.localizedStandardCompare($1.name) == .orderedAscending
        }
        let powerState = powerState()
        let batteryWarning = powerState.batteries.contains { $0.isInternal == true && $0.isOnline }
            ? BatteryWarning(systemLevel: IOPSGetBatteryWarningLevel())
            : nil
        return Snapshot(date: .now, cpu: cpuExecution?.total, cores: cores, load: Array(load.prefix(max(0, Int(loadCount)))),
                        uptime: time, gpu: graphics.compactMap(\.utilization).max(), graphics: graphics,
                        efficiencyMHz: efficiency?.value,
                        performanceMHz: performance?.value,
                        graphicsMHz: graphicsFrequency?.value,
                        memory: memoryAvailable ? memory.active + memory.wired + memory.compressed : nil,
                        totalMemory: memoryAvailable ? memory.total : nil, compressed: memoryAvailable ? memory.compressed : nil,
                        wired: memoryAvailable ? memory.wired : nil,
                        swap: memoryAvailable && memory.swapAvailable != 0 ? memory.swapUsed : nil,
                        pressure: pressureAvailable ? pressure : nil, read: storage.total.read, write: storage.total.write,
                        download: network.total.receive, upload: network.total.send, volumes: volumes(),
                        batteries: powerState.batteries, batteryHealth: health, sensors: readings,
                        assertions: sleepAssertionOwners?.flatMap(\.diagnosticLines) ?? [],
                        processes: rows, powerSource: powerState.source, interfaces: network.interfaces,
                        pageIn: pageRate(pageIns), pageOut: pageRate(pageOuts),
                        pageInCount: pageIns, pageOutCount: pageOuts,
                        diskActivity: storage.total.hasReading ? storage.total : nil, disks: storage.disks,
                        lowPowerMode: ProcessInfo.processInfo.isLowPowerModeEnabled, coreTypes: types,
                        coreGroupUsage: coreGroupUsage.isEmpty ? nil : coreGroupUsage,
                        fans: smc.fans, sleepAssertionOwners: sleepAssertionOwners, batteryWarning: batteryWarning,
                        cpuExecution: cpuExecution, coreExecution: coreExecution.isEmpty ? nil : coreExecution,
                        physicalCoreExecution: IntelSMT.current?.combinedUsage(coreExecution),
                        coreGroupExecution: coreGroupExecution.isEmpty ? nil : coreGroupExecution,
                        memoryPressureFraction: pressureFraction, poweredOnTime: poweredOnTime)
    }

    static func fanTelemetry() -> (fans: [FanReading]?, sensors: [Sensor]) {
        let smc = readSMC()
        return (smc.fans, readChipTemperatures() + smc.sensors)
    }

    static func resolveFanReadings(_ readings: [FanReading]?, model: String?) -> [FanReading]? {
        if let readings { return readings }
        // https://support.apple.com/en-asia/102869
        switch model {
        case "MacBookAir10,1", "Mac14,2", "Mac14,15", "Mac15,12", "Mac15,13",
             "Mac16,12", "Mac16,13", "Mac17,3", "Mac17,4":
            return []
        default:
            return nil
        }
    }

    private static func readChipTemperatures() -> [Sensor] {
        let hid = sensorEntries(pd_hid_temperatures, capacity: 256)
        return Sensor.withChipTemperatureSummaries(
            Sensor.distinctHIDTemperatures(hid) +
            sensorEntries(pd_smc_chip_temperatures, capacity: 32).map(\.sensor)
        )
    }

    private static func readSMC() -> (fans: [FanReading]?, sensors: [Sensor]) {
        var fanReadings = Array(repeating: PDFanReading(), count: Int(PDMaxFans))
        var fanCount: Int32 = -1
        let sensors = sensorEntries({ entries, capacity in
            pd_smc_sensors(entries, capacity, &fanReadings, &fanCount)
        }, capacity: 48).map(\.sensor)
        let fans = fanCount < 0 ? nil : fanReadings.prefix(Int(fanCount)).enumerated().map {
            FanReading(index: $0.offset, reading: $0.element)
        }
        return (resolveFanReadings(fans, model: currentModel), sensors)
    }

    private static func sensorEntries(_ read: (UnsafeMutablePointer<PDSensor>?, Int) -> Int, capacity: Int)
        -> [(sensor: Sensor, locationID: UInt32)] {
        var entries = [PDSensor](repeating: PDSensor(), count: capacity)
        let count = read(&entries, capacity)
        return entries.prefix(count).compactMap { entry in
            var nameBytes = entry.name
            let name = withUnsafeBytes(of: &nameBytes) {
                String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self)
            }
            let kind: SensorKind
            switch entry.kind {
            case Int32(PDSensorTemperature.rawValue): kind = .temperature
            case Int32(PDSensorFan.rawValue): kind = .fan
            case Int32(PDSensorVoltage.rawValue): kind = .voltage
            case Int32(PDSensorCurrent.rawValue): kind = .current
            case Int32(PDSensorPower.rawValue): kind = .power
            case Int32(PDSensorMultiplier.rawValue): kind = .multiplier
            default: return nil
            }
            let domain: ThermalDomain?
            switch entry.thermalDomain {
            case PDThermalCPUEfficiency: domain = .cpuEfficiency
            case PDThermalCPUPerformance: domain = .cpuPerformance
            case PDThermalCPUSuper: domain = .cpuSuper
            case PDThermalGPU: domain = .gpu
            default: domain = nil
            }
            return (Sensor(name: name, value: entry.value, kind: kind, thermalDomain: domain), entry.locationID)
        }
    }

    private func batteryElectrical(_ health: BatteryHealth?) -> [Sensor] {
        var readings: [Sensor] = []
        if let voltage = health?.voltage, voltage.isFinite, voltage > 0 {
            readings.append(Sensor(name: "Battery voltage", value: voltage, kind: .voltage))
        }
        if let current = health?.current, current.isFinite {
            readings.append(Sensor(name: BatteryHealth.currentSensor, value: current, kind: .current))
        }
        if let power = health?.power {
            readings.append(Sensor(name: BatteryHealth.powerSensor, value: power, kind: .power))
        }
        return readings
    }

    private func sampleProcesses(seconds: Double?, processDisk: ProcessDiskSnapshot?) -> [ProcessRow] {
        withProcessSnapshot { entries in
            processRows(entries, seconds: seconds, processDisk: processDisk)
        }
    }

    private func processRows(_ entries: UnsafeBufferPointer<PDProcess>, seconds: Double?,
                             processDisk: ProcessDiskSnapshot?) -> [ProcessRow] {
        let fallbackCPU = processCPUFallback.sample(entries)
        let fallbackMemory = processMemoryFallback.sample(entries)
        let fallbackDisk = processDiskSampler.sample(processDisk)
        var current: [Int32: ProcessCounters] = [:]
        var pathBuffer = [CChar](repeating: 0, count: 4096)
        func readPath(_ length: Int32) -> String? {
            guard length > 0 else { return nil }
            return pathBuffer.withUnsafeBytes { bytes in
                String(decoding: bytes.prefix(Int(length)).prefix { $0 != 0 }, as: UTF8.self)
            }
        }
        let rows = entries.map { entry in
            var nameBytes = entry.name
            let name = withUnsafeBytes(of: &nameBytes) {
                String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self)
            }
            let isStopped: Bool? = entry.hasStatus != 0 ? entry.isStopped != 0 : nil
            let wallStarted = entry.wallStartUS > 0 ? entry.wallStartUS : nil
            guard entry.hasUsage != 0 else {
                let disk = fallbackDisk[entry.pid].flatMap { $0.start == entry.wallStartUS ? $0 : nil }
                return ProcessRow(id: entry.pid, name: name, cpu: fallbackCPU[entry.pid], memory: fallbackMemory[entry.pid],
                                  read: disk?.read, write: disk?.write,
                                  wakeups: nil, parentID: entry.parent > 0 ? entry.parent : nil,
                                  isStopped: isStopped, wallStarted: wallStarted)
            }
            let prior = processes[entry.pid].flatMap { $0.entry.started == entry.started ? $0 : nil }
            // exec can change the executable while preserving the PID, start time and process name.
            let pathLength = pd_process_path(entry.pid, &pathBuffer, pathBuffer.count)
            let executablePath = readPath(pathLength)
            let webAppBundlePath: String?
            if let executablePath, ProcessApplication.isSafariWebAppLauncher(executablePath) {
                let bundlePathLength = pd_process_web_app_path(entry.pid, &pathBuffer, pathBuffer.count)
                webAppBundlePath = readPath(bundlePathLength)
            } else {
                webAppBundlePath = nil
            }
            let app = prior?.executablePath == executablePath && prior?.webAppBundlePath == webAppBundlePath
                ? prior?.application
                : webAppBundlePath.flatMap(ProcessApplication.init(safariWebAppBundlePath:))
                    ?? executablePath.flatMap(ProcessApplication.init(executable:))
            current[entry.pid] = ProcessCounters(entry: entry, executablePath: executablePath,
                                                 webAppBundlePath: webAppBundlePath, application: app)
            let previous = prior?.entry
            let elapsed = seconds ?? 0
            let cpu = previous.flatMap { rate(entry.cpuNS, $0.cpuNS, elapsed) }.map { $0 / 1e9 }
            let energyImpact = previous.flatMap {
                processEnergyImpact(cpu: cpu, packageIdleWakeups: rate(entry.packageIdleWakeups, $0.packageIdleWakeups, elapsed))
            }
            let perProcessPower: Double? = previous.flatMap {
                guard entry.hasEnergy != 0, $0.hasEnergy != 0 else { return nil }
                return rate(entry.energyNanojoules, $0.energyNanojoules, elapsed).map { $0 / 1e9 }
            }
            return ProcessRow(id: entry.pid, name: name, cpu: cpu, memory: entry.memory,
                              read: previous.flatMap { rate(entry.readBytes, $0.readBytes, elapsed) },
                              write: previous.flatMap { rate(entry.writeBytes, $0.writeBytes, elapsed) },
                              wakeups: previous.flatMap { rate(entry.wakeups, $0.wakeups, elapsed) },
                              parentID: entry.parent > 0 ? entry.parent : nil, started: entry.started,
                              application: app, cpuPowerWatts: perProcessPower,
                              energyImpact: energyImpact, isStopped: isStopped,
                              responsibleID: app == nil ? Self.responsibleProcess(for: entry) : nil,
                              wallStarted: wallStarted)
        }
        processes = current
        return rows
    }

    private static func responsibleProcess(for entry: PDProcess) -> Int32? {
        guard entry.started > 0, let owner = processResponsibility?(entry.pid),
              owner > 1, owner != entry.pid, owner != entry.parent,
              pd_process_start(entry.pid) == entry.started else { return nil }
        return owner
    }

    private func volumes() -> [Volume] {
        let keys: Set<URLResourceKey> = [.volumeNameKey, .volumeTotalCapacityKey, .volumeAvailableCapacityKey]
        let extraKeys: Set<URLResourceKey> = [.volumeUUIDStringKey, .volumeAvailableCapacityForImportantUsageKey]
        let mediaKeys: Set<URLResourceKey> = [.volumeIsRemovableKey, .volumeIsEjectableKey]
        let mounts = MountedFilesystem.visible()
        let virtualMedia = volumeMedia.sample(mounts)
        networkCapacityRefresh.request(mounts)
        return mounts.compactMap { mount in
            if !mount.isLocal { return mount.networkVolume }
            let url = URL(fileURLWithPath: mount.path, isDirectory: true)
            guard let values = try? url.resourceValues(forKeys: keys),
                  let capacity = values.volumeTotalCapacity, capacity > 0,
                  let available = values.volumeAvailableCapacity else { return nil }
            let extra = try? url.resourceValues(forKeys: extraKeys)
            let media = try? url.resourceValues(forKeys: mediaKeys)
            return Volume(id: url.path, name: values.volumeName ?? url.lastPathComponent,
                          capacity: Int64(capacity), free: Int64(available),
                          importantFree: extra?.volumeAvailableCapacityForImportantUsage, uuid: extra?.volumeUUIDString,
                          isRemovable: media.map { $0.volumeIsRemovable == true || $0.volumeIsEjectable == true },
                          mountIdentity: mount.mountIdentity, isVirtualMedia: virtualMedia[mount.path])
        }
    }

    private func powerState() -> (source: PowerSource?, batteries: [Battery]) {
        guard let source = IOPSCopyPowerSourcesInfo()?.takeRetainedValue() else { return (nil, []) }
        let providingSource = IOPSGetProvidingPowerSourceType(source)?.takeUnretainedValue() as String?
        let items = IOPSCopyPowerSourcesList(source)?.takeRetainedValue() as? [CFTypeRef] ?? []
        let batteries = items.compactMap { item -> Battery? in
            let info = IOPSGetPowerSourceDescription(source, item)?.takeUnretainedValue() as? [String: Any]
            return info.flatMap(Battery.decodePowerSource)
        }
        return (providingSource.flatMap(PowerSource.init(iopsValue:)), batteries)
    }

    private func batteryHealth() -> BatteryHealth? {
        let service = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("AppleSmartBattery"))
        guard service != 0 else { return nil }
        defer { IOObjectRelease(service) }
        func property(_ name: String) -> Any? {
            IORegistryEntryCreateCFProperty(service, name as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue()
        }
        func number(_ name: String) -> NSNumber? {
            property(name) as? NSNumber
        }
        let report = batteryHealthRefresh.latest()
        let designCharge = BatteryHealth.validCharge(number("DesignCapacity")?.doubleValue)
        let fullCharge = BatteryHealth.fullChargeCapacity(
            raw: number("AppleRawMaxCapacity")?.doubleValue,
            full: number("FullChargeCapacity")?.doubleValue, legacy: number("MaxCapacity")?.doubleValue)
        let estimate = BatteryHealth.capacityEstimate(design: designCharge, fullCharge: fullCharge)
        let batteryData = property("BatteryData") as? [String: Any]
        let cells = BatteryHealth.decodeCellVoltages(batteryData?["CellVoltage"] as? [Any])
            ?? BatteryHealth.decodeCellVoltages(property("CellVoltage") as? [Any])
        return BatteryHealth(cycles: number("CycleCount")?.intValue, capacity: report?.maximumCapacity ?? estimate,
                             voltage: number("Voltage").map { $0.doubleValue / 1000 },
                             current: number("InstantAmperage").map { Double($0.int64Value) / 1000 },
                             temperature: number("Temperature").map { $0.doubleValue / 100 },
                             adapterConnected: number("ExternalConnected")?.boolValue, condition: report?.condition,
                             designCharge: designCharge, fullCharge: fullCharge, cellVoltages: cells)
    }

    private func gpuUsage(processes: [ProcessRow], includeFrequency: Bool) -> [Graphics] {
        var iterator: io_iterator_t = 0
        var observedDevices: Set<UInt64> = []
        defer { graphicsProcesses.retainDevices(observedDevices) }
        guard IOServiceGetMatchingServices(kIOMainPortDefault, IOServiceMatching("IOAccelerator"), &iterator) == KERN_SUCCESS else { return [] }
        defer { IOObjectRelease(iterator) }
        var result: [Graphics] = []
        let devices = graphicsDevices
        let processByPID = Dictionary(uniqueKeysWithValues: processes.map { ($0.id, $0) })
        let processNames = processByPID.mapValues(\.name)
        while case let service = IOIteratorNext(iterator), service != 0 {
            defer { IOObjectRelease(service) }
            let registryPath = IORegistryEntryCopyPath(service, kIOServicePlane)?.takeRetainedValue() as String?
            // Rosetta also publishes a compatibility accelerator for the same physical GPU.
            if let registryPath, Graphics.isCompatibilityAccelerator(registryPath) { continue }

            let stats = (IORegistryEntryCreateCFProperty(service, "PerformanceStatistics" as CFString, kCFAllocatorDefault, 0)?
                .takeRetainedValue() as? [String: Any]) ?? [:]
            func utilization(_ key: String) -> Double? {
                guard let value = (stats[key] as? NSNumber)?.doubleValue, (0...100).contains(value) else { return nil }
                return value / 100
            }
            func bytes(_ key: String) -> UInt64? {
                guard let value = stats[key] as? NSNumber, value.doubleValue >= 0 else { return nil }
                return value.uint64Value
            }
            var registryID: UInt64 = 0
            let hasRegistryID = IORegistryEntryGetRegistryEntryID(service, &registryID) == KERN_SUCCESS
            let device = devices[registryID]
            let name = device?.name ?? (devices.count == 1 ? devices.values.first?.name : nil) ?? "GPU \(result.count + 1)"
            let power = IORegistryEntryCreateCFProperty(service, "IOPowerManagement" as CFString,
                                                        kCFAllocatorDefault, 0)?.takeRetainedValue() as? [String: Any]
            let dedicatedMemory = DedicatedGraphicsMemory.read(statistics: stats, hasUnifiedMemory: device?.hasUnifiedMemory) { key in
                IORegistryEntrySearchCFProperty(service, kIOServicePlane, key as CFString, kCFAllocatorDefault,
                                                IOOptionBits(kIORegistryIterateRecursively | kIORegistryIterateParents))
            }
            var processActivity: [GraphicsProcessActivity]?
            if hasRegistryID {
                observedDevices.insert(registryID)
                processActivity = graphicsProcesses.sample(device: registryID, service: service, processNames: processNames)?
                    .map { activity in
                        var attributed = activity
                        if let process = processByPID[activity.id], process.application == nil {
                            attributed.applicationName = process.containingApplication(in: processByPID)?.name
                        }
                        return attributed
                    }
            }
            guard !stats.isEmpty || dedicatedMemory != nil || processActivity != nil else { continue }
            result.append(Graphics(name: name, utilization: utilization("Device Utilization %"),
                                   renderer: utilization("Renderer Utilization %"), tiler: utilization("Tiler Utilization %"),
                                   memoryAllocated: bytes("Alloc system memory"),
                                   memoryInUse: bytes("In use system memory"),
                                   registryPath: registryPath,
                                   dedicatedMemory: dedicatedMemory, processActivity: processActivity,
                                   clocks: includeFrequency ? GraphicsClocks(statistics: stats) : nil,
                                   board: GraphicsBoardReadings(statistics: stats),
                                   registryID: hasRegistryID ? registryID : nil, isPowered: power.flatMap(Graphics.powerState)))
        }
        return result
    }

}
