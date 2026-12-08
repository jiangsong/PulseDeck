import Foundation

enum HistoryAggregation {
    case maximum, latest, largestMagnitude

    static func sensor(_ name: String) -> Self {
        switch name {
        case BatteryHealth.currentSensor, BatteryHealth.powerSensor: return .largestMagnitude
        default: return .maximum
        }
    }

    func replaces(_ previous: Double, with next: Double) -> Bool {
        switch self {
        case .maximum: return next > previous
        case .latest: return true
        case .largestMagnitude: return abs(next) > abs(previous)
        }
    }
}

struct SensorHistoryExtrema: Codable {
    let minimum: Double
    let maximum: Double

    init(_ range: ClosedRange<Double>) {
        minimum = range.lowerBound
        maximum = range.upperBound
    }

    var range: ClosedRange<Double>? {
        guard minimum.isFinite, maximum.isFinite, minimum <= maximum else { return nil }
        return minimum...maximum
    }
}

struct BatteryHistory: Codable {
    let date: Date
    let name: String
    let level: Double
    let minutesToEmpty: Double?
    let minutesToFull: Double?

    init(_ battery: Battery, at date: Date) {
        self.date = date
        name = battery.displayName
        level = battery.percent
        minutesToEmpty = battery.isDraining ? battery.minutesRemaining.map(Double.init) : nil
        minutesToFull = battery.charging ? battery.minutesRemaining.map(Double.init) : nil
    }
}

struct AccessoryBatteryObservation: Codable {
    struct Reading: Codable {
        let name: String
        let level: Double
    }

    let date: Date
    let readings: [String: Reading]

    init(_ accessories: [AccessoryBattery], at date: Date) {
        self.date = date
        readings = Dictionary(accessories.map { accessory in
            var namedAccessory = accessory
            namedAccessory.addressSuffix = accessory.address.map { String($0.suffix(6)).uppercased() }
            return (accessory.historyID, Reading(name: namedAccessory.displayName, level: accessory.percent))
        }, uniquingKeysWith: { _, latest in latest })
    }
}

struct GraphicsMemoryReading: Codable {
    let name: String
    let inUse: UInt64?
    let allocated: UInt64?
    var dedicatedUsed: UInt64? = nil
    var dedicatedCapacity: UInt64? = nil

    var usageFraction: Double? {
        if dedicatedUsed != nil || dedicatedCapacity != nil {
            return GraphicsMemoryMenu.fraction(used: dedicatedUsed, capacity: dedicatedCapacity)
        }
        return GraphicsMemoryMenu.fraction(used: inUse, capacity: allocated)
    }
}

struct MenuHistoryInterval {
    static let duration: TimeInterval = 60

    let start: Double
    let end: Double

    static func recent(_ history: [HistoryPoint], endingAt end: Date) -> [(MenuHistoryInterval, HistoryPoint)] {
        let start = end.addingTimeInterval(-duration)
        let points = history.reversed().prefix { $0.date > start }.reversed()
        var previous = start
        return points.compactMap { point in
            guard point.date <= end else { return nil }
            let coverage = (point.samplingCoverage ?? 4) - 1
            let resume = point.sleepResumeDates?.filter { $0 <= point.date }.max() ?? start
            let lower = max(previous, resume, point.date.addingTimeInterval(-max(1, coverage)))
            previous = point.date
            guard lower < point.date else { return nil }
            let interval = Self(start: lower.timeIntervalSince(start) / duration,
                                end: point.date.timeIntervalSince(start) / duration)
            return (interval, point)
        }
    }
}

struct HistoryAverage: Codable {
    private(set) var sum: Double
    private(set) var count: Int
    private(set) var lastSample: Date

    init?(_ value: Double?, at date: Date, within bounds: ClosedRange<Double> = 0...1) {
        guard let value, bounds.contains(value) else { return nil }
        sum = value
        count = 1
        lastSample = date
    }

    var mean: Double { sum / Double(count) }

    func isValid(within bounds: ClosedRange<Double>) -> Bool { count > 0 && bounds.contains(mean) }

    mutating func append(_ sample: Self) {
        // The archive is written before the raw history. A stale raw file can replay these samples.
        guard sample.lastSample > lastSample else { return }
        sum += sample.sum
        count += sample.count
        lastSample = sample.lastSample
    }
}

enum UtilizationHistoryMetric: Equatable {
    case cpu, cpuUser, cpuSystem, gpu, memory, core(Int), physicalCore(Int), coreGroup(String)

    var key: String {
        switch self {
        case .cpu: return "cpu"
        case .cpuUser: return "cpu.user"
        case .cpuSystem: return "cpu.system"
        case .gpu: return "gpu"
        case .memory: return "memory"
        case .core(let index): return "core." + String(index)
        case .physicalCore(let index): return "physicalCore." + String(index)
        case .coreGroup(let name): return "group." + name
        }
    }

    func fraction(in point: HistoryPoint) -> Double? {
        switch self {
        case .cpu: return point.cpu
        case .cpuUser, .cpuSystem:
            guard let usage = point.cpuExecution, (0...1).contains(usage.user),
                  (0...1).contains(usage.system), usage.user + usage.system <= 1.000_001 else { return nil }
            return self == .cpuUser ? usage.user : usage.system
        case .gpu: return point.gpu
        case .memory: return point.memory
        case .core(let index): return point.coreUsage(at: index)
        case .physicalCore(let index):
            guard let cores = point.physicalCores, cores.indices.contains(index) else { return nil }
            return cores[index]
        case .coreGroup(let name): return point.coreGroupUsage?[name]
        }
    }
}

enum TransferHistoryMetric {
    enum Disk: String, CaseIterable {
        case read, write, readOperations, writeOperations

        var metric: KeyPath<DiskActivity, Double?> {
            switch self {
            case .read: return \.read
            case .write: return \.write
            case .readOperations: return \.readOperations
            case .writeOperations: return \.writeOperations
            }
        }
    }

    enum Network: String, CaseIterable {
        case receive, send

        var metric: KeyPath<NetworkThroughput, Double?> {
            switch self {
            case .receive: return \.receive
            case .send: return \.send
            }
        }
    }

    case totalDisk, totalNetwork
    case disk(String, Disk)
    case network(String, Network)

    static let bounds = 0...Double(Int64.max)

    var key: String {
        switch self {
        case .totalDisk: return "total.disk"
        case .totalNetwork: return "total.network"
        case .disk(let source, let measure): return "disk.\(measure.rawValue).\(source)"
        case .network(let source, let direction): return "network.\(direction.rawValue).\(source)"
        }
    }

    func reading(in point: HistoryPoint) -> Double? {
        switch self {
        case .totalDisk: return point.disk
        case .totalNetwork: return point.network
        case .disk(let source, let measure): return point.diskActivity(source: source)?[keyPath: measure.metric]
        case .network(let source, let direction):
            let rates = source.isEmpty ? point.networkThroughput : point.interfaceThroughput?[source]
            return rates?[keyPath: direction.metric]
        }
    }
}

struct AveragedHistorySeries {
    let averages: [HistoryMark]
    let legacyPeaks: [HistoryMark]

    var isEmpty: Bool { averages.isEmpty && legacyPeaks.isEmpty }
}

enum VolumeCapacityMetric: String, CaseIterable {
    case used, free, usedWithReclaimable, freeWithReclaimable

    func reading(_ volume: Volume) -> Double {
        let includesReclaimable = self == .usedWithReclaimable || self == .freeWithReclaimable
        let free = volume.available(includingReclaimable: includesReclaimable)
        return Double(self == .used || self == .usedWithReclaimable ? volume.capacity - free : free)
    }

    static let bounds = 0...Double(Int64.max)
}

struct VolumeCapacitySummary: Codable {
    private(set) var name: String
    private(set) var lastSample: Date
    private var metrics: [String: HistoryAverage]

    init(_ volume: Volume, at date: Date) {
        name = volume.name
        lastSample = date
        metrics = [:]
        for metric in VolumeCapacityMetric.allCases {
            metrics[metric.rawValue] = HistoryAverage(metric.reading(volume), at: date, within: VolumeCapacityMetric.bounds)
        }
    }

    func average(_ metric: VolumeCapacityMetric) -> HistoryAverage? { metrics[metric.rawValue] }

    mutating func append(_ volume: Volume, at date: Date) {
        guard date > lastSample else { return }
        let sample = Self(volume, at: date)
        name = sample.name
        lastSample = date
        for (key, value) in sample.metrics {
            if metrics[key] == nil { metrics[key] = value }
            else { metrics[key]?.append(value) }
        }
    }
}

struct HistoryPoint: Codable {
    let date: Date
    var samplingCoverage: TimeInterval?
    var sleepResumeDates: [Date]?
    var averageSegments: [HistoryPoint]?
    var peakSegments: [HistoryPoint]?
    var peakLastSample: Date?
    var cpu: Double?
    var loadAverages: [Int: Double]?
    var loadAverageSummaries: [String: HistoryAverage]?
    var cores: [Double]?
    var physicalCores: [Double?]?
    var coreGroupUsage: [String: Double]?
    var cpuExecution: CPUExecutionUsage?
    var coreGroupExecution: [String: CPUExecutionUsage]?
    var gpu: Double?
    var graphicsMemory: [String: GraphicsMemoryReading]?
    var memory: Double?
    var memoryMenuBreakdown: MemoryHistoryBreakdown?
    var memoryPressureFraction: Double?
    var memoryPressureAverage: HistoryAverage?
    var utilizationAverages: [String: HistoryAverage]?
    var transferAverages: [String: HistoryAverage]?
    var compressedMemory: Double?
    var swap: Double?
    var pageIn: Double?
    var pageOut: Double?
    var disk: Double?
    var diskActivity: DiskActivity?
    var physicalDisks: [String: DiskReading]?
    var volumeCapacity: [String: Volume]?
    var volumeCapacitySummaries: [String: VolumeCapacitySummary]?
    var network: Double?
    var networkThroughput: NetworkThroughput?
    var interfaceThroughput: [String: NetworkThroughput]?
    var sensors: [String: Double]?
    var signedSensorExtrema: [String: SensorHistoryExtrema]?
    var sensorSamplingCoverage: TimeInterval?
    var sensorAverages: [String: HistoryAverage]?
    var individualHIDTemperatureNames: Set<String>?
    var fanTargets: [Int: Double]?
    var batteries: [String: BatteryHistory]?
    var accessoryObservations: [AccessoryBatteryObservation]?

    func diskActivity(source: String) -> DiskActivity? {
        source.isEmpty ? diskActivity : physicalDisks?[source]?.activity
    }

    func sensorExtent(_ name: String) -> ClosedRange<Double>? {
        if let extent = signedSensorExtrema?[name]?.range { return extent }
        guard let reading = sensors?[name], reading.isFinite else { return nil }
        return reading...reading
    }

    init(date: Date) { self.date = date }

    fileprivate func repairingMemoryCapacity() -> Self {
        func repaired(_ value: Double?) -> Double? {
            guard let value, value > 0, value < Double.leastNormalMagnitude else { return value }
            // Older releases stored UInt64 byte counts as Double bit patterns.
            return Double(value.bitPattern)
        }
        var point = self
        point.compressedMemory = repaired(compressedMemory)
        point.swap = repaired(swap)
        return point
    }

    init(_ sample: Snapshot, includeSensors: Bool, samplingCoverage: TimeInterval? = nil) {
        date = sample.date
        self.samplingCoverage = samplingCoverage
        cpu = sample.cpu
        let load = LoadAverageWindow.allCases.compactMap { window in
            window.reading(sample.load).map { (window.rawValue, $0) }
        }
        if !load.isEmpty { loadAverages = Dictionary(uniqueKeysWithValues: load) }
        if sample.cpu != nil && !sample.cores.isEmpty { cores = sample.cores }
        physicalCores = sample.physicalCoreExecution?.map { $0?.total }
        coreGroupUsage = sample.coreGroupUsage
        cpuExecution = sample.cpuExecution
        coreGroupExecution = sample.coreGroupExecution
        gpu = sample.gpu
        let gpuMemory = sample.graphics.compactMap { graphics -> (String, GraphicsMemoryReading)? in
            guard let path = graphics.registryPath, graphics.memoryInUse != nil ||
                    graphics.memoryAllocated != nil || graphics.dedicatedMemory != nil else {
                return nil
            }
            return (path, GraphicsMemoryReading(name: graphics.name, inUse: graphics.memoryInUse,
                                               allocated: graphics.memoryAllocated,
                                               dedicatedUsed: graphics.dedicatedMemory?.used,
                                               dedicatedCapacity: graphics.dedicatedMemory?.capacity))
        }
        if !gpuMemory.isEmpty { graphicsMemory = Dictionary(gpuMemory, uniquingKeysWith: { _, latest in latest }) }
        if let used = sample.memory, let total = sample.totalMemory, total > 0 {
            memory = Double(used) / Double(total)
        } else { memory = nil }
        memoryMenuBreakdown = MemoryHistoryBreakdown(MemoryMenuUsage(sample))
        memoryPressureFraction = sample.memoryPressureFraction
        compressedMemory = sample.compressed.map { Double($0) }
        swap = sample.swap.map { Double($0) }
        pageIn = sample.pageIn
        pageOut = sample.pageOut
        disk = sample.read.flatMap { read in sample.write.map { read + $0 } }
        diskActivity = sample.diskActivity
        let disks = (sample.disks ?? []).filter { $0.activity.hasReading }
        if !disks.isEmpty {
            physicalDisks = Dictionary(disks.map { ($0.id, $0) }, uniquingKeysWith: { _, latest in latest })
        }
        let volumes = sample.volumes.filter { $0.capacity > 0 }
        if !volumes.isEmpty {
            volumeCapacity = Dictionary(volumes.map { ($0.visibilityID, $0) }, uniquingKeysWith: { first, _ in first })
        }
        network = sample.download.flatMap { down in sample.upload.map { down + $0 } }
        let throughput = NetworkThroughput(receive: sample.download, send: sample.upload)
        networkThroughput = throughput.hasReading ? throughput : nil
        let interfaces = (sample.interfaces ?? []).filter { $0.throughput.hasReading }
        if !interfaces.isEmpty {
            interfaceThroughput = Dictionary(uniqueKeysWithValues: interfaces.map { ($0.name, $0.throughput) })
        }
        sensors = includeSensors ? Dictionary(sample.sensors.map { ($0.name, $0.value) }, uniquingKeysWith: max) : nil
        if includeSensors {
            let names = Set(sample.sensors.lazy.filter { $0.hidLocationID != nil }.map(\.name))
            if !names.isEmpty { individualHIDTemperatureNames = names }
            let targets = (sample.fans ?? []).compactMap { fan -> (Int, Double)? in
                guard let rpm = fan.targetRPM, rpm.isFinite, rpm >= 0 else { return nil }
                return (fan.id, rpm)
            }
            if !targets.isEmpty { fanTargets = Dictionary(targets, uniquingKeysWith: max) }
        }
        let levels = sample.batteries.compactMap { battery -> (String, BatteryHistory)? in
            guard battery.isOnline, let id = battery.historyID else { return nil }
            return (id, BatteryHistory(battery, at: sample.date))
        }
        if !levels.isEmpty { batteries = Dictionary(levels, uniquingKeysWith: { first, _ in first }) }
    }

    mutating func includeArchivedPeaks(from point: HistoryPoint) {
        if let resume = point.sleepResumeDates?.filter({ date < $0 && $0 <= point.date }).max(),
           let previous = peakLastSample, previous < resume,
           sleepResumeDates?.contains(resume) != true {
            if peakSegments == nil {
                var first = HistoryPoint(date: date)
                first.includePeaks(from: self, includeObservations: false)
                first.peakLastSample = previous
                peakSegments = [first]
            }
            peakSegments?.append(HistoryPoint(date: resume))
        }
        if let index = peakSegments?.lastIndex(where: { $0.date <= point.date }),
           var segment = peakSegments?[index] {
            segment.includePeaks(from: point, includeObservations: false)
            segment.peakLastSample = max(segment.peakLastSample ?? point.date, point.date)
            peakSegments?[index] = segment
        }
        includePeaks(from: point)
        peakLastSample = max(peakLastSample ?? point.date, point.date)
    }

    mutating func includePeaks(from point: HistoryPoint, includeObservations: Bool = true) {
        if let resumes = point.sleepResumeDates {
            sleepResumeDates = Set(sleepResumeDates ?? []).union(resumes).sorted()
        }
        cpu = Self.maximum(cpu, point.cpu)
        if let readings = point.loadAverages {
            loadAverages = (loadAverages ?? [:]).merging(readings, uniquingKeysWith: max)
        }
        if let readings = point.cores {
            var peaks = cores ?? []
            for (index, reading) in readings.enumerated() {
                if index < peaks.count {
                    peaks[index] = max(peaks[index], reading)
                } else {
                    peaks.append(reading)
                }
            }
            cores = peaks
        }
        if let readings = point.coreGroupUsage {
            coreGroupUsage = (coreGroupUsage ?? [:]).merging(readings, uniquingKeysWith: max)
        }
        if let reading = point.cpuExecution, cpuExecution.map({ reading.total > $0.total }) ?? true {
            cpuExecution = reading
        }
        if let readings = point.coreGroupExecution {
            coreGroupExecution = (coreGroupExecution ?? [:]).merging(readings) { old, next in
                old.total >= next.total ? old : next
            }
        }
        gpu = Self.maximum(gpu, point.gpu)
        if let readings = point.graphicsMemory {
            graphicsMemory = (graphicsMemory ?? [:]).merging(readings) { previous, next in
                GraphicsMemoryReading(name: next.name, inUse: Self.maximum(previous.inUse, next.inUse),
                                      allocated: Self.maximum(previous.allocated, next.allocated),
                                      dedicatedUsed: Self.maximum(previous.dedicatedUsed, next.dedicatedUsed),
                                      dedicatedCapacity: Self.maximum(previous.dedicatedCapacity, next.dedicatedCapacity))
            }
        }
        memory = Self.maximum(memory, point.memory)
        compressedMemory = Self.maximum(compressedMemory, point.compressedMemory)
        swap = Self.maximum(swap, point.swap)
        pageIn = Self.maximum(pageIn, point.pageIn)
        pageOut = Self.maximum(pageOut, point.pageOut)
        disk = Self.maximum(disk, point.disk)
        if let reading = point.diskActivity {
            diskActivity = diskActivity.map { Self.peaks($0, reading) } ?? reading
        }
        if let readings = point.physicalDisks {
            if physicalDisks == nil { physicalDisks = [:] }
            physicalDisks?.merge(readings) { previous, next in
                var reading = next
                reading.activity = Self.peaks(previous.activity, next.activity)
                return reading
            }
        }
        network = Self.maximum(network, point.network)
        if let reading = point.networkThroughput {
            networkThroughput = networkThroughput.map { Self.peaks($0, reading) } ?? reading
        }
        if let readings = point.interfaceThroughput {
            if interfaceThroughput == nil { interfaceThroughput = [:] }
            interfaceThroughput?.merge(readings, uniquingKeysWith: Self.peaks)
        }
        if let readings = point.sensors {
            if sensors == nil { sensors = [:] }
            for (name, next) in readings where next.isFinite {
                let aggregation = HistoryAggregation.sensor(name)
                if aggregation == .largestMagnitude, let incoming = point.sensorExtent(name) {
                    let previous = sensorExtent(name) ?? incoming
                    let combined = min(previous.lowerBound, incoming.lowerBound)...max(previous.upperBound, incoming.upperBound)
                    if combined.lowerBound < combined.upperBound {
                        if signedSensorExtrema == nil { signedSensorExtrema = [:] }
                        signedSensorExtrema?[name] = SensorHistoryExtrema(combined)
                    }
                }
                if let previous = sensors?[name], !aggregation.replaces(previous, with: next) {
                    continue
                }
                sensors?[name] = next
            }
        }
        if let names = point.individualHIDTemperatureNames {
            individualHIDTemperatureNames = (individualHIDTemperatureNames ?? []).union(names)
        }
        if let readings = point.batteries {
            if batteries == nil { batteries = [:] }
            batteries?.merge(readings) { previous, next in previous.date > next.date ? previous : next }
        }
        if includeObservations, let observations = point.accessoryObservations {
            if let previous = accessoryObservations, let last = previous.last, let first = observations.first,
               last.date >= first.date {
                let byDate = Dictionary((previous + observations).map { ($0.date, $0) },
                                        uniquingKeysWith: { _, latest in latest })
                accessoryObservations = byDate.values.sorted { $0.date < $1.date }
            } else {
                if accessoryObservations == nil { accessoryObservations = [] }
                accessoryObservations?.append(contentsOf: observations)
            }
        }
        if let targets = point.fanTargets {
            fanTargets = (fanTargets ?? [:]).merging(targets, uniquingKeysWith: max)
        }
    }

    private static func maximum<T: Comparable>(_ previous: T?, _ next: T?) -> T? {
        guard let next else { return previous }
        return previous.map { max($0, next) } ?? next
    }

    func coreUsage(at index: Int) -> Double? {
        guard let cores, cores.indices.contains(index) else { return nil }
        return cores[index]
    }

    var selectableTemperatureNames: [String] {
        (sensors?.keys).map { names in
            names.filter { name in
                DriveStatus.isTemperatureSensor(name) || GraphicsBoardReadings.isTemperatureSensor(name) ||
                    ThermalDomain.allCases.contains { $0.containsTemperature(named: name) } ||
                    individualHIDTemperatureNames?.contains(name) == true
            }
        } ?? []
    }

    var selectableFrequencyNames: [String] {
        sensors?.keys.filter { ChipFrequency(rawValue: $0) != nil || GraphicsClocks.isSensorName($0) } ?? []
    }

    var selectableBoardSensorNames: [String] {
        sensors?.keys.filter { name in
            GraphicsBoardReadings.sensorKind(named: name).map { $0 != .temperature } ?? false
        } ?? []
    }

    private static func peaks(_ previous: NetworkThroughput, _ next: NetworkThroughput) -> NetworkThroughput {
        NetworkThroughput(receive: maximum(previous.receive, next.receive), send: maximum(previous.send, next.send))
    }

    private static func peaks(_ previous: DiskActivity, _ next: DiskActivity) -> DiskActivity {
        var activity = previous
        for metric in DiskActivity.metrics {
            activity[keyPath: metric] = maximum(previous[keyPath: metric], next[keyPath: metric])
        }
        return activity
    }
}

enum HistoryRange: Int, CaseIterable, Identifiable {
    case fiveMinutes = 5, tenMinutes = 10, fifteenMinutes = 15
    case hour = 60, threeHours = 180, sixHours = 360, twelveHours = 720
    case day = 1440, threeDays = 4320, week = 10080, fortnight = 20160, fourWeeks = 40320, month = 43200

    var id: Self { self }
    var seconds: TimeInterval { Double(rawValue * 60) }
    var title: String {
        switch rawValue {
        case ..<60: return "\(rawValue) min"
        case 60: return "1 hour"
        case ..<1440: return "\(rawValue / 60) hours"
        case 1440: return "1 day"
        default: return "\(rawValue / 1440) days"
        }
    }

    func window(endingAt end: Date) -> ClosedRange<Date> {
        end.addingTimeInterval(-seconds)...end
    }
}

struct HistoryMark: Identifiable {
    let date: Date
    let value: Double
    let segment: Int

    var id: Date { date }
}

struct HistoryTimeline {
    static let bucketSeconds: TimeInterval = 300
    static let dailyBucketSeconds: TimeInterval = 144
    static let daySeconds: TimeInterval = 86_400

    private(set) var recent: [HistoryPoint]
    private var days: [Int: [Int: HistoryPoint]]
    private var changedBuckets: [Int: Set<Int>] = [:]
    private var recentChangeBoundary: Date?
    private var dailySummaries: [Int: [Int: HistoryPoint]]
    private var changedDailyBuckets: [Int: Set<Int>] = [:]

    var recordedTemperatureNames: Set<String> {
        recordedSensorNames(\.selectableTemperatureNames)
    }

    var recordedFrequencyNames: Set<String> {
        recordedSensorNames(\.selectableFrequencyNames)
    }

    var recordedBoardSensorNames: Set<String> {
        recordedSensorNames(\.selectableBoardSensorNames)
    }

    var hasAmbientLightHistory: Bool {
        recent.contains { $0.sensors?[Sensor.ambientLightName] != nil } ||
            days.values.contains { day in day.values.contains { $0.sensors?[Sensor.ambientLightName] != nil } }
    }

    private func recordedSensorNames(_ selection: KeyPath<HistoryPoint, [String]>) -> Set<String> {
        var names = Set<String>()
        for day in days.values {
            for point in day.values { names.formUnion(point[keyPath: selection]) }
        }
        for point in recent { names.formUnion(point[keyPath: selection]) }
        return names
    }

    var recordedCoreCount: Int {
        var count = 0
        for point in recent { count = max(count, point.cores?.count ?? 0) }
        for day in days.values {
            for point in day.values { count = max(count, point.cores?.count ?? 0) }
        }
        return count
    }

    var recordedInterfaceNames: Set<String> {
        var names = Set<String>()
        for point in recent {
            if let readings = point.interfaceThroughput { names.formUnion(readings.keys) }
        }
        for day in days.values {
            for point in day.values {
                if let readings = point.interfaceThroughput { names.formUnion(readings.keys) }
            }
        }
        return names
    }

    var recordedDiskLabels: [String: String] {
        recordedLabels { $0.physicalDisks?.mapValues(\.label) ?? [:] }
    }

    var recordedVolumeNames: [String: String] {
        recordedLabels { point in
            let archived = point.volumeCapacitySummaries?.mapValues(\.name) ?? [:]
            return archived.merging(point.volumeCapacity?.mapValues(\.name) ?? [:]) { _, latest in latest }
        }
    }

    var recordedGraphicsNames: [String: String] {
        recordedLabels { $0.graphicsMemory?.mapValues(\.name) ?? [:] }
            .filter { !Graphics.isCompatibilityAccelerator($0.key) }
    }

    private func recordedLabels(in readings: (HistoryPoint) -> [String: String]) -> [String: String] {
        var labels: [String: (date: Date, label: String)] = [:]
        func include(_ point: HistoryPoint) {
            for (id, label) in readings(point) {
                if labels[id].map({ $0.date <= point.date }) ?? true {
                    labels[id] = (point.date, label)
                }
            }
        }
        for day in days.values { day.values.forEach(include) }
        recent.forEach(include)
        return labels.mapValues(\.label)
    }

    var recordedBatteryNames: [String: String] {
        var readings: [String: BatteryHistory] = [:]
        func include(_ point: HistoryPoint) {
            if let batteries = point.batteries {
                readings.merge(batteries) { previous, next in previous.date > next.date ? previous : next }
            }
        }
        for day in days.values { day.values.forEach(include) }
        recent.forEach(include)
        return readings.mapValues(\.name)
    }

    var recordedAccessoryBatteryNames: [String: String] {
        recordedLabels { point in
            var labels: [String: String] = [:]
            for observation in point.accessoryObservations ?? [] {
                labels.merge(observation.readings.mapValues(\.name)) { _, latest in latest }
            }
            return labels
        }
    }

    init(recent: [HistoryPoint] = [], archive: [Int: [HistoryPoint]] = [:],
         dailyArchive: [Int: [HistoryPoint]] = [:], now: Date) {
        let recentCutoff = now.addingTimeInterval(-HistoryRange.hour.seconds)
        let raw = recent.filter { HistoryRange.month.window(endingAt: now).contains($0.date) }
            .sorted { $0.date < $1.date }
            .map { $0.repairingMemoryCapacity() }
        self.recent = raw.filter { $0.date >= recentCutoff }
        self.dailySummaries = dailyArchive.mapValues { points in
            Dictionary(points.map { (Self.dailyBucket(for: $0.date), $0.repairingMemoryCapacity()) },
                       uniquingKeysWith: Self.mergeAverages)
        }
        self.days = archive.mapValues { points in
            Dictionary(points.map { (Self.bucket(for: $0.date), $0.repairingMemoryCapacity()) }, uniquingKeysWith: { old, new in
                var result = Self.mergeAverages(old, new)
                result.includePeaks(from: new)
                result.peakLastSample = [old.peakLastSample, new.peakLastSample].compactMap { $0 }.max()
                if let incoming = new.peakSegments {
                    let segments = (old.peakSegments ?? []) + incoming
                    result.peakSegments = Dictionary(segments.map { ($0.date, $0) }, uniquingKeysWith: { old, new in
                        var segment = old
                        segment.includePeaks(from: new, includeObservations: false)
                        segment.peakLastSample = [old.peakLastSample, new.peakLastSample].compactMap { $0 }.max()
                        return segment
                    }).values.sorted { $0.date < $1.date }
                }
                result.memoryPressureFraction = [old.memoryPressureFraction, new.memoryPressureFraction].compactMap { $0 }.max()
                return result
            })
        }
        // Existing releases stored up to a day of raw readings in history.json.
        for point in raw {
            addToArchive(point)
            if point.date < recentCutoff { archiveAverages(point, now: now) }
        }
    }

    mutating func record(_ point: HistoryPoint) {
        let oldest = point.date.addingTimeInterval(-HistoryRange.hour.seconds)
        if let last = recent.last, point.date <= last.date {
            recent.removeAll { $0.date >= point.date }
        }
        recent.append(point)
        recentChangeBoundary = min(recentChangeBoundary ?? point.date, point.date)
        if let count = recent.firstIndex(where: { $0.date >= oldest }), count > 0 {
            for expired in recent.prefix(count) { archiveAverages(expired, now: point.date) }
            recent.removeFirst(count)
        }
        addToArchive(point)
        let cutoff = Self.day(for: point.date.addingTimeInterval(-HistoryRange.month.seconds))
        if let first = days.keys.min(), first < cutoff {
            days = days.filter { $0.key >= cutoff }
            changedBuckets = changedBuckets.filter { $0.key >= cutoff }
        }
        let dailyCutoff = Self.dailyArchiveCutoff(point.date)
        for day in Array(dailySummaries.keys) where day < dailyCutoff {
            dailySummaries.removeValue(forKey: day)
            changedDailyBuckets.removeValue(forKey: day)
        }
    }

    mutating func takeRecentChangeBoundary() -> Date {
        defer { recentChangeBoundary = nil }
        return recentChangeBoundary ?? .distantFuture
    }

    mutating func takeChangedDays(onlyUpdated: Bool = false) -> [Int: [HistoryPoint]] {
        defer { changedBuckets.removeAll() }
        return Self.archiveUpdates(days, changed: changedBuckets, onlyUpdated: onlyUpdated)
    }

    mutating func takeChangedDailySummaries(onlyUpdated: Bool = false) -> [Int: [HistoryPoint]] {
        defer { changedDailyBuckets.removeAll() }
        return Self.archiveUpdates(dailySummaries, changed: changedDailyBuckets, onlyUpdated: onlyUpdated)
    }

    private static func archiveUpdates(_ archive: [Int: [Int: HistoryPoint]], changed: [Int: Set<Int>],
                                       onlyUpdated: Bool) -> [Int: [HistoryPoint]] {
        var updates: [Int: [HistoryPoint]] = [:]
        for (day, ids) in changed {
            guard let buckets = archive[day] else { continue }
            let points = onlyUpdated ? ids.compactMap { buckets[$0] } : Array(buckets.values)
            updates[day] = points.sorted { $0.date < $1.date }
        }
        return updates
    }

    private func sleepResumes(in window: ClosedRange<Date>) -> [Date] {
        var dates: [Date] = []
        for day in Self.day(for: window.lowerBound)...Self.day(for: window.upperBound) {
            guard let buckets = days[day] else { continue }
            for point in buckets.values {
                if let resumes = point.sleepResumeDates { dates.append(contentsOf: resumes.filter(window.contains)) }
            }
        }
        return dates
    }

    func series(range: HistoryRange, end: Date, recentCoverage: TimeInterval = 30,
                followsSamplingInterval: Bool = true, aggregation: HistoryAggregation = .maximum,
                value: (HistoryPoint) -> Double?) -> [HistoryMark] {
        let window = range.window(endingAt: end)
        let samples = historySamples(in: window, value: { point -> Double? in
            guard let reading = value(point), reading.isFinite else { return nil }
            return reading
        }) { point in
            followsSamplingInterval ? point.samplingCoverage ?? recentCoverage : recentCoverage
        }
        let step = max(3, range.seconds / 320)
        let resumes = sleepResumes(in: window)
        var marks: [HistoryMark] = []
        var previous: (date: Date, coverage: TimeInterval)?
        var lastBin: Int?
        var segment = 0
        for sample in samples {
            if let previous, sample.date.timeIntervalSince(previous.date) > max(sample.coverage, previous.coverage) * 2
                || resumes.contains(where: { previous.date < $0 && $0 <= sample.date }) {
                segment += 1
                lastBin = nil
            }
            previous = (sample.date, sample.coverage)
            let bin = Int(sample.date.timeIntervalSince(window.lowerBound) / step)
            let mark = HistoryMark(date: sample.date, value: sample.value, segment: segment)
            if lastBin == bin, let last = marks.last {
                if aggregation.replaces(last.value, with: mark.value) { marks[marks.count - 1] = mark }
            } else {
                marks.append(mark)
                lastBin = bin
            }
        }
        return marks
    }

    func sensorHistoryBounds(range: HistoryRange, end: Date, name: String) -> ClosedRange<Double>? {
        let samples = historySamples(in: range.window(endingAt: end), value: { $0.sensorExtent(name) }) { _ in 0 }
        guard let first = samples.first?.value else { return nil }
        return samples.dropFirst().reduce(first) { bounds, sample in
            min(bounds.lowerBound, sample.value.lowerBound)...max(bounds.upperBound, sample.value.upperBound)
        }
    }

    private func historySamples<Value>(in window: ClosedRange<Date>, value: (HistoryPoint) -> Value?,
                                       recentCoverage: (HistoryPoint) -> TimeInterval) -> [(date: Date, value: Value, coverage: TimeInterval)] {
        let recentStart = recent.first?.date ?? window.upperBound
        var samples: [(date: Date, value: Value, coverage: TimeInterval)] = []
        if window.lowerBound < recentStart {
            let bucketsPerDay = Int(Self.daySeconds / Self.bucketSeconds)
            let firstDay = Self.day(for: window.lowerBound)
            let lastDay = Self.day(for: recentStart)
            for day in firstDay...lastDay {
                guard let buckets = days[day] else { continue }
                for index in (day * bucketsPerDay)..<((day + 1) * bucketsPerDay) {
                    guard let point = buckets[index] else { continue }
                    if let segments = point.peakSegments {
                        for segment in segments {
                            guard let date = segment.peakLastSample, date < recentStart, window.contains(date),
                                  let reading = value(segment) else { continue }
                            samples.append((date, reading, Self.bucketSeconds))
                        }
                        continue
                    }
                    guard recent.isEmpty || point.date.addingTimeInterval(Self.bucketSeconds) <= recentStart,
                          window.contains(point.date), let reading = value(point) else { continue }
                    samples.append((point.date, reading, Self.bucketSeconds))
                }
            }
        }
        for point in recent where window.contains(point.date) {
            if let reading = value(point) {
                samples.append((point.date, reading, recentCoverage(point)))
            }
        }

        return samples
    }

    func accessoryBatterySeries(range: HistoryRange, end: Date, battery: String) -> [HistoryMark] {
        let window = range.window(endingAt: end)
        let recentStart = recent.first?.date ?? end
        var observations: [Date: AccessoryBatteryObservation] = [:]
        for day in Self.day(for: window.lowerBound)...Self.day(for: max(window.lowerBound, recentStart)) {
            guard let points = days[day] else { continue }
            for point in points.values where point.date < recentStart {
                for observation in point.accessoryObservations ?? [] where window.contains(observation.date) {
                    observations[observation.date] = observation
                }
            }
        }
        for point in recent where point.date >= window.lowerBound {
            for observation in point.accessoryObservations ?? [] where window.contains(observation.date) {
                observations[observation.date] = observation
            }
        }

        let step = max(3, range.seconds / 320)
        let resumes = sleepResumes(in: window)
        var marks: [HistoryMark] = []
        var previousDate: Date?
        var lastBin: Int?
        var segment = 0
        for observation in observations.values.sorted(by: { $0.date < $1.date }) {
            guard let level = observation.readings[battery]?.level, (0...1).contains(level) else {
                previousDate = nil
                lastBin = nil
                continue
            }
            if previousDate.map({ previous in
                observation.date.timeIntervalSince(previous) > 120
                    || resumes.contains(where: { previous < $0 && $0 <= observation.date })
            }) ?? true {
                segment += 1
                lastBin = nil
            }
            previousDate = observation.date
            let bin = Int(observation.date.timeIntervalSince(window.lowerBound) / step)
            let mark = HistoryMark(date: observation.date, value: level, segment: segment)
            if lastBin == bin { marks[marks.count - 1] = mark }
            else { marks.append(mark) }
            lastBin = bin
        }
        return marks
    }

    func memoryPressureSeries(range: HistoryRange, end: Date) -> AveragedHistorySeries {
        averageSeries(range: range, end: end, step: Self.averageStep(for: range),
                      value: { $0.memoryPressureFraction }, summary: { $0.memoryPressureAverage })
    }

    func utilizationSeries(range: HistoryRange, end: Date, metric: UtilizationHistoryMetric) -> AveragedHistorySeries {
        let key = metric.key
        return averageSeries(range: range, end: end, step: Self.averageStep(for: range),
                             value: metric.fraction, summary: { $0.utilizationAverages?[key] })
    }

    func loadAverageSeries(range: HistoryRange, end: Date, window: LoadAverageWindow) -> AveragedHistorySeries {
        let key = String(window.rawValue)
        return averageSeries(range: range, end: end, step: Self.averageStep(for: range), bounds: Self.loadBounds,
                             value: { $0.loadAverages?[window.rawValue] }, summary: { $0.loadAverageSummaries?[key] })
    }

    func volumeCapacitySeries(range: HistoryRange, end: Date, volumeID: String,
                              metric: VolumeCapacityMetric) -> [HistoryMark] {
        averageSeries(range: range, end: end, step: Self.averageStep(for: range), bounds: VolumeCapacityMetric.bounds,
                      value: { ($0.volumeCapacity?[volumeID]).map(metric.reading) },
                      summary: { $0.volumeCapacitySummaries?[volumeID]?.average(metric) }).averages
    }

    private static let loadBounds = 0...Double(Int64.max)
    private static let sensorBounds = -Double(Int64.max)...Double(Int64.max)

    func sensorAverageSeries(range: HistoryRange, end: Date, name: String) -> AveragedHistorySeries {
        averageSeries(range: range, end: end, step: Self.averageStep(for: range), bounds: Self.sensorBounds,
                      fineCoverageByMetric: true, value: { $0.sensors?[name] }, summary: { $0.sensorAverages?[name] })
    }

    func transferSeries(range: HistoryRange, end: Date, metric: TransferHistoryMetric) -> AveragedHistorySeries {
        let key = metric.key
        return averageSeries(range: range, end: end, step: Self.averageStep(for: range), bounds: TransferHistoryMetric.bounds,
                             value: metric.reading, summary: { $0.transferAverages?[key] })
    }

    func diskPeakSeries(range: HistoryRange, end: Date, source: String,
                        direction: TransferHistoryMetric.Disk) -> [HistoryMark] {
        transferPeakSeries(range: range, end: end, metric: .disk(source, direction))
    }

    func transferPeakSeries(range: HistoryRange, end: Date, metric: TransferHistoryMetric) -> [HistoryMark] {
        series(range: range, end: end) { point in
            guard let reading = metric.reading(in: point), TransferHistoryMetric.bounds.contains(reading) else {
                return nil
            }
            return reading
        }
    }

    private static func averageStep(for range: HistoryRange) -> TimeInterval {
        switch range {
        case .hour: return 6
        case .day: return dailyBucketSeconds
        default: return max(3, range.seconds / 320)
        }
    }

    private func averageSeries(range: HistoryRange, end: Date, step: TimeInterval, bounds: ClosedRange<Double> = 0...1,
                               fineCoverageByMetric: Bool = false,
                               value: (HistoryPoint) -> Double?,
                               summary: (HistoryPoint) -> HistoryAverage?) -> AveragedHistorySeries {
        let window = range.window(endingAt: end)
        let raw = recent.compactMap { point -> (HistoryAverage, TimeInterval)? in
            guard window.contains(point.date), let reading = HistoryAverage(value(point), at: point.date, within: bounds) else { return nil }
            let coverage = fineCoverageByMetric ? point.sensorSamplingCoverage ?? 30 : point.samplingCoverage ?? 4
            return (reading, coverage)
        }
        let rawBuckets = Set(raw.map { Self.bucket(for: $0.0.lastSample) })
        let dailyPoints = range == .day ? dailySummaries.values.flatMap { $0.values } : []
        func validSummaries(_ point: HistoryPoint) -> [HistoryAverage] {
            (point.averageSegments ?? [point]).compactMap { segment in
                guard let average = summary(segment), average.isValid(within: bounds),
                      window.contains(average.lastSample) else { return nil }
                return average
            }
        }
        var fine: [Int: [HistoryAverage]] = [:]
        var firstFine: Date?
        for point in dailyPoints {
            let summaries = validSummaries(point)
            fine[Self.dailyBucket(for: point.date)] = summaries
            if !fineCoverageByMetric || !summaries.isEmpty {
                firstFine = min(firstFine ?? point.date, point.date)
            }
        }
        let firstRaw = fineCoverageByMetric ? raw.first?.0.lastSample : recent.first?.date
        let fineStart = range == .day ? [firstFine, firstRaw].compactMap { $0 }.min() : nil
        var archived: [Int: [HistoryAverage]] = [:]
        var legacyPeaks: [HistoryMark] = []
        for day in Self.day(for: window.lowerBound)...Self.day(for: end) {
            guard let buckets = days[day] else { continue }
            for (bucket, point) in buckets {
                let recorded = validSummaries(point)
                let averages = recorded.filter { average in
                    fineStart.map { average.lastSample < $0 } ?? true
                }
                if !averages.isEmpty {
                    archived[bucket] = averages
                } else if fineCoverageByMetric, recorded.isEmpty, let segments = point.peakSegments {
                    let cutoff = [fineStart, firstRaw].compactMap { $0 }.min() ?? end
                    for segment in segments {
                        guard let date = segment.peakLastSample, date < cutoff, window.contains(date),
                              let peak = value(segment), bounds.contains(peak) else { continue }
                        legacyPeaks.append(HistoryMark(date: date, value: peak, segment: 0))
                    }
                } else if !rawBuckets.contains(bucket), window.contains(point.date),
                          !fineCoverageByMetric || recorded.isEmpty,
                          fineStart.map({ point.date.addingTimeInterval(Self.bucketSeconds) <= $0 }) ?? true,
                          let peak = value(point), bounds.contains(peak) {
                    legacyPeaks.append(HistoryMark(date: point.date, value: peak, segment: 0))
                }
            }
        }
        let newReadings = raw.filter { reading, _ in
            let coarse = archived[Self.bucket(for: reading.lastSample)]?.last
            let daily = fine[Self.dailyBucket(for: reading.lastSample)]?.last
            return [coarse, daily].compactMap { $0 }.allSatisfy { $0.lastSample < reading.lastSample }
        }
        let samples = (archived.values.joined().map { ($0, Self.bucketSeconds) } +
                       fine.values.joined().map { ($0, Self.dailyBucketSeconds) } + newReadings)
            .sorted { $0.0.lastSample < $1.0.lastSample }

        let resumes = sleepResumes(in: window)
        var marks: [HistoryMark] = []
        var previous: (date: Date, coverage: TimeInterval)?
        var binAverage: HistoryAverage?
        var lastBin: Int?
        var segment = 0
        for (reading, coverage) in samples {
            let date = reading.lastSample
            let missedDailyBucket = previous.map {
                guard let fineStart, $0.date >= fineStart else { return false }
                return Self.dailyBucket(for: date) > Self.dailyBucket(for: $0.date) + 1
            } ?? false
            if let previous, missedDailyBucket || date.timeIntervalSince(previous.date) > max(coverage, previous.coverage) * 2
                || resumes.contains(where: { previous.date < $0 && $0 <= date }) {
                segment += 1
                lastBin = nil
            }
            previous = (date, coverage)
            let bin: Int
            switch range {
            case .hour:
                bin = Int(floor(date.timeIntervalSince1970 / step))
            case .day:
                bin = Self.dailyBucket(for: date)
            default:
                bin = Int(date.timeIntervalSince(window.lowerBound) / step)
            }
            if lastBin != bin {
                binAverage = reading
                lastBin = bin
                marks.append(HistoryMark(date: date, value: reading.mean, segment: segment))
            } else if var combined = binAverage {
                combined.append(reading)
                binAverage = combined
                marks[marks.count - 1] = HistoryMark(date: date, value: combined.mean, segment: segment)
            }
        }
        return AveragedHistorySeries(averages: marks, legacyPeaks: legacyPeaks.sorted { $0.date < $1.date })
    }

    static func day(for date: Date) -> Int {
        Int(floor(date.timeIntervalSince1970 / daySeconds))
    }

    private static func bucket(for date: Date) -> Int {
        Int(floor(date.timeIntervalSince1970 / bucketSeconds))
    }

    private static func dailyBucket(for date: Date) -> Int {
        Int(floor(date.timeIntervalSince1970 / dailyBucketSeconds))
    }

    static func dailyArchiveCutoff(_ now: Date) -> Int {
        day(for: now.addingTimeInterval(-HistoryRange.day.seconds))
    }

    private mutating func addToArchive(_ point: HistoryPoint) {
        let day = Self.day(for: point.date)
        let bucket = Self.bucket(for: point.date)
        let date = Date(timeIntervalSince1970: Double(bucket) * Self.bucketSeconds)
        days[day, default: [:]][bucket, default: HistoryPoint(date: date)].includeArchivedPeaks(from: point)
        changedBuckets[day, default: []].insert(bucket)
    }

    private mutating func archiveAverages(_ point: HistoryPoint, now: Date) {
        let day = Self.day(for: point.date)
        let bucket = Self.bucket(for: point.date)
        let date = Date(timeIntervalSince1970: Double(bucket) * Self.bucketSeconds)
        Self.includeArchivedAverages(from: point, in: &days[day, default: [:]][bucket, default: HistoryPoint(date: date)])
        changedBuckets[day, default: []].insert(bucket)
        guard day >= Self.dailyArchiveCutoff(now) else { return }
        let dailyBucket = Self.dailyBucket(for: point.date)
        let dailyDate = Date(timeIntervalSince1970: Double(dailyBucket) * Self.dailyBucketSeconds)
        Self.includeArchivedAverages(from: point, in: &dailySummaries[day, default: [:]][dailyBucket, default: HistoryPoint(date: dailyDate)])
        changedDailyBuckets[day, default: []].insert(dailyBucket)
    }

    private static func includeArchivedAverages(from point: HistoryPoint, in stored: inout HistoryPoint) {
        if let resume = point.sleepResumeDates?.filter({ stored.date < $0 && $0 <= point.date }).max(),
           let previous = latestAverageSample(in: stored), previous < resume,
           stored.averageSegments?.last.map({ $0.date < resume }) ?? true {
            if stored.averageSegments == nil {
                stored.averageSegments = [mergeAverages(HistoryPoint(date: stored.date), stored)]
            }
            stored.averageSegments?.append(HistoryPoint(date: resume))
        }
        if let index = stored.averageSegments?.lastIndex(where: { $0.date <= point.date }),
           var segment = stored.averageSegments?[index] {
            includeAverages(from: point, in: &segment)
            stored.averageSegments?[index] = segment
        }
        includeAverages(from: point, in: &stored)
    }

    private static func latestAverageSample(in point: HistoryPoint) -> Date? {
        [point.memoryPressureAverage?.lastSample,
         point.utilizationAverages?.values.map(\.lastSample).max(),
         point.transferAverages?.values.map(\.lastSample).max(),
         point.loadAverageSummaries?.values.map(\.lastSample).max(),
         point.sensorAverages?.values.map(\.lastSample).max(),
         point.volumeCapacitySummaries?.values.map(\.lastSample).max()]
            .compactMap { $0 }.max()
    }

    private static func includeAverages(from point: HistoryPoint, in stored: inout HistoryPoint) {
        if let sensors = point.sensors {
            var summaries = stored.sensorAverages ?? [:]
            for (name, value) in sensors {
                if let reading = HistoryAverage(value, at: point.date, within: sensorBounds) {
                    addSummary(reading, to: &summaries, key: name)
                }
            }
            if !summaries.isEmpty { stored.sensorAverages = summaries }
        }
        if let volumes = point.volumeCapacity {
            var summaries = stored.volumeCapacitySummaries ?? [:]
            for (id, volume) in volumes {
                if summaries[id] == nil { summaries[id] = VolumeCapacitySummary(volume, at: point.date) }
                else { summaries[id]?.append(volume, at: point.date) }
            }
            if !summaries.isEmpty { stored.volumeCapacitySummaries = summaries }
        }
        if let readings = point.loadAverages {
            var summaries = stored.loadAverageSummaries ?? [:]
            for (minutes, value) in readings {
                if let reading = HistoryAverage(value, at: point.date, within: loadBounds) {
                    addSummary(reading, to: &summaries, key: String(minutes))
                }
            }
            if !summaries.isEmpty { stored.loadAverageSummaries = summaries }
        }
        if let reading = HistoryAverage(point.memoryPressureFraction, at: point.date) {
            if stored.memoryPressureAverage == nil {
                stored.memoryPressureAverage = reading
            } else {
                stored.memoryPressureAverage?.append(reading)
            }
        }
        var utilization = stored.utilizationAverages ?? [:]
        func includeUtilization(_ metric: UtilizationHistoryMetric) {
            if let sample = HistoryAverage(metric.fraction(in: point), at: point.date) {
                Self.addSummary(sample, to: &utilization, key: metric.key)
            }
        }
        includeUtilization(.cpu)
        includeUtilization(.cpuUser)
        includeUtilization(.cpuSystem)
        includeUtilization(.gpu)
        includeUtilization(.memory)
        for index in point.cores?.indices ?? 0..<0 { includeUtilization(.core(index)) }
        for index in point.physicalCores?.indices ?? 0..<0 { includeUtilization(.physicalCore(index)) }
        if let groups = point.coreGroupUsage {
            for name in groups.keys { includeUtilization(.coreGroup(name)) }
        }
        if !utilization.isEmpty { stored.utilizationAverages = utilization }

        var transfers = stored.transferAverages ?? [:]
        func includeTransfer(_ metric: TransferHistoryMetric) {
            if let sample = HistoryAverage(metric.reading(in: point), at: point.date, within: TransferHistoryMetric.bounds) {
                Self.addSummary(sample, to: &transfers, key: metric.key)
            }
        }
        includeTransfer(.totalDisk)
        includeTransfer(.totalNetwork)
        for measure in TransferHistoryMetric.Disk.allCases {
            includeTransfer(.disk("", measure))
            if let disks = point.physicalDisks {
                for id in disks.keys { includeTransfer(.disk(id, measure)) }
            }
        }
        for direction in TransferHistoryMetric.Network.allCases {
            includeTransfer(.network("", direction))
            if let interfaces = point.interfaceThroughput {
                for name in interfaces.keys { includeTransfer(.network(name, direction)) }
            }
        }
        if !transfers.isEmpty { stored.transferAverages = transfers }
    }

    private static func mergeAverages(_ old: HistoryPoint, _ new: HistoryPoint) -> HistoryPoint {
        var result = old
        if let incoming = new.memoryPressureAverage,
           old.memoryPressureAverage.map({ $0.lastSample <= incoming.lastSample }) ?? true {
            result.memoryPressureAverage = incoming
        }
        result.utilizationAverages = mergeSummaries(old.utilizationAverages, new.utilizationAverages)
        result.transferAverages = mergeSummaries(old.transferAverages, new.transferAverages)
        result.loadAverageSummaries = mergeSummaries(old.loadAverageSummaries, new.loadAverageSummaries)
        result.sensorAverages = mergeSummaries(old.sensorAverages, new.sensorAverages)
        if let incoming = new.volumeCapacitySummaries {
            result.volumeCapacitySummaries = (old.volumeCapacitySummaries ?? [:]).merging(incoming) { older, newer in
                older.lastSample > newer.lastSample ? older : newer
            }
        }
        if let incoming = new.averageSegments {
            let segments = (old.averageSegments ?? []) + incoming
            result.averageSegments = Dictionary(segments.map { ($0.date, $0) }, uniquingKeysWith: mergeAverages)
                .values.sorted { $0.date < $1.date }
        }
        return result
    }

    private static func addSummary(_ sample: HistoryAverage, to summaries: inout [String: HistoryAverage], key: String) {
        if summaries[key] == nil { summaries[key] = sample }
        else { summaries[key]?.append(sample) }
    }

    private static func mergeSummaries(_ old: [String: HistoryAverage]?,
                                       _ new: [String: HistoryAverage]?) -> [String: HistoryAverage]? {
        guard let new else { return old }
        return (old ?? [:]).merging(new) { older, newer in
            older.lastSample > newer.lastSample ? older : newer
        }
    }
}
