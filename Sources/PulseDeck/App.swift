import AppKit
import Charts
import Combine
import CoreGraphics
import NotificationDelivery
import SwiftUI
import UserNotifications

enum TelemetryInterval: Int, CaseIterable, Identifiable {
    case oneSecond = 1, standard = 3, fiveSeconds = 5, tenSeconds = 10

    static let defaultsKey = "PulseDeck.Telemetry.interval"

    var id: Self { self }
    var label: String { Duration.seconds(rawValue).formatted(.units(allowed: [.seconds], width: .wide)) }
    var duration: DispatchTimeInterval { .seconds(rawValue) }
    var leeway: DispatchTimeInterval { .milliseconds(min(rawValue * 100, 500)) }
    var historyCoverage: TimeInterval { TimeInterval(rawValue) + 1 }
    var alertGap: TimeInterval { max(10, TimeInterval(rawValue) + 2) }

    init(defaults: UserDefaults) {
        self = TelemetryInterval(rawValue: defaults.integer(forKey: Self.defaultsKey)) ?? .standard
    }
}

@MainActor final class Monitor: ObservableObject {
    @Published private(set) var sample: Snapshot?
    private(set) var displayGraphics: DisplayGraphics?
    private(set) var windowServerFrameRate: Double?
    @Published private(set) var interval: TelemetryInterval
    @Published private(set) var smartMonitoringEnabled: Bool
    @Published private(set) var accessoryMonitoringEnabled: Bool
    @Published private(set) var frequencyMonitoringEnabled: Bool
    @Published private(set) var networkUsage: NetworkUsage
    @Published private(set) var isPaused = false
    private let defaults: UserDefaults
    private let queue = DispatchQueue(label: "PulseDeck.telemetry", qos: .utility)
    private var timer: DispatchSourceTimer?
    private var samplingGeneration = 0
    private var systemSleeping = false
    private var pendingSleepBreak = false
    private var sleepObservations = Set<AnyCancellable>()
    private var lastSave = Date.distantPast
    private var lastAccessoryObservation: Date?
    private var historyStartUptime: TimeInterval = 0
    let space: SpaceManagement
    let alerts: AlertRules
    let shortcuts: GlobalShortcuts
    private let scheduledAlerts = ScheduledAlerts()
    let connections: Connections
    let fanService = FanServiceClient()
    private var fanPowerTransitions = FanPowerTransitions()
    let packetCounters = PacketCounterClient()
    let processDisk = ProcessDiskClient()
    let energyMode = EnergyModeControl()
    let networkChecks = NetworkChecks()
    private var internetCheckEndpoint: InternetCheckEndpoint?
    let weather = WeatherStatus()
    let astronomy = AstronomyStatus()
    let weatherLocation = WeatherLocationProvider()
    private let historyDisk: HistoryDisk
    private var history: HistoryTimeline
    private(set) var recordedCoreCount: Int
    private(set) var recordedInterfaceNames: Set<String>
    private(set) var recordedDiskLabels: [String: String]
    private(set) var recordedVolumeNames: [String: String]
    private(set) var recordedGraphicsNames: [String: String]
    private(set) var recordedBatteryNames: [String: String]
    private(set) var recordedTemperatureNames: Set<String>
    private(set) var recordedFrequencyNames: Set<String>
    private(set) var recordedBoardSensorNames: Set<String>
    private(set) var hasAmbientLightHistory: Bool

    init(defaults: UserDefaults = .standard,
         historyDirectory: URL = HistoryDisk.defaultDirectory,
         workspaceNotifications: NotificationCenter = NSWorkspace.shared.notificationCenter) {
        self.defaults = defaults
        space = SpaceManagement(defaults: defaults)
        MenuLayout.migrateCombinedMenu(defaults)
        interval = TelemetryInterval(defaults: defaults)
        let smartEnabled = DriveStatus.monitoringEnabled(in: defaults)
        let bluetoothEnabled = AccessoryBattery.monitoringEnabled(in: defaults)
        smartMonitoringEnabled = smartEnabled
        accessoryMonitoringEnabled = bluetoothEnabled
        frequencyMonitoringEnabled = SensorPreferences.frequencyMonitoringEnabled(in: defaults)
        connections = Connections(smartMonitoringEnabled: smartEnabled, accessoryMonitoringEnabled: bluetoothEnabled)
        networkUsage = defaults.data(forKey: NetworkUsage.defaultsKey)
            .flatMap { try? PropertyListDecoder().decode(NetworkUsage.self, from: $0) } ?? NetworkUsage()
        alerts = AlertRules(settings: defaults)
        shortcuts = GlobalShortcuts(defaults: defaults)
        let disk = HistoryDisk(directory: historyDirectory)
        historyDisk = disk
        history = disk.load(now: Date())
        recordedCoreCount = history.recordedCoreCount
        recordedInterfaceNames = history.recordedInterfaceNames
        recordedDiskLabels = history.recordedDiskLabels
        recordedVolumeNames = history.recordedVolumeNames
        recordedGraphicsNames = history.recordedGraphicsNames
        recordedBatteryNames = history.recordedBatteryNames.merging(history.recordedAccessoryBatteryNames) { _, accessory in accessory }
        recordedTemperatureNames = history.recordedTemperatureNames
        recordedFrequencyNames = history.recordedFrequencyNames
        recordedBoardSensorNames = history.recordedBoardSensorNames
        hasAmbientLightHistory = history.hasAmbientLightHistory
        for (name, sleeping) in [(NSWorkspace.willSleepNotification, true), (NSWorkspace.didWakeNotification, false)] {
            let token = workspaceNotifications.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.setSystemSleeping(sleeping) }
            }
            sleepObservations.insert(AnyCancellable { workspaceNotifications.removeObserver(token) })
        }
        startSampling()
    }

    func setPaused(_ paused: Bool) {
        guard isPaused != paused else { return }
        isPaused = paused
        space.suspend(paused || systemSleeping)
        if paused {
            fanPowerTransitions = FanPowerTransitions()
            fanService.disconnect()
            suspendSampling()
            weather.cancelRefresh()
            astronomy.cancelRefresh()
            scheduledAlerts.cancelRefresh()
            weatherLocation.discard()
            alerts.resetObservation()
        } else if !systemSleeping {
            startSampling()
        }
    }

    private func setSystemSleeping(_ sleeping: Bool) {
        guard systemSleeping != sleeping else { return }
        systemSleeping = sleeping
        space.suspend(isPaused || sleeping)
        if !sleeping { pendingSleepBreak = true }
        guard !isPaused else { return }
        if sleeping {
            fanService.disconnect()
            weather.cancelRefresh()
            astronomy.cancelRefresh()
            alerts.interruptContinuousSampling()
            suspendSampling()
        } else {
            startSampling()
        }
    }

    private func suspendSampling() {
        guard let timer else { return }
        samplingGeneration += 1
        timer.cancel()
        self.timer = nil
        connections.stop()
        packetCounters.stop()
        processDisk.stop()
        networkChecks.cancelMonitoring()
        if let sample { saveHistory(at: sample.date) }
    }

    private func startSampling() {
        connections.start()
        samplingGeneration += 1
        let generation = samplingGeneration
        let sampler = Sampler()
        let defaults = self.defaults
        let inbox = packetCounters.inbox
        let diskInbox = processDisk.inbox
        let source = DispatchSource.makeTimerSource(queue: queue)
        source.schedule(deadline: .now(), repeating: interval.duration, leeway: interval.leeway)
        source.setEventHandler { [weak self, sampler] in
            let method = NetworkSamplingMethod(defaults: defaults)
            let packets = method == .packets ? inbox.latest(maximumAge: 15) : nil
            let snapshot = sampler.sample(networkMethod: method, packets: packets, processDisk: diskInbox.latest(),
                                          includeFrequency: SensorPreferences.frequencyMonitoringEnabled(in: defaults))
            Task { @MainActor in
                guard let self, !self.isPaused, self.samplingGeneration == generation else { return }
                self.packetCounters.update(active: NetworkSamplingMethod(defaults: defaults) == .packets)
                self.processDisk.update()
                self.receive(snapshot)
            }
        }
        source.resume()
        timer = source
    }

    func setInterval(_ newValue: TelemetryInterval) {
        guard interval != newValue else { return }
        defaults.set(newValue.rawValue, forKey: TelemetryInterval.defaultsKey)
        applyInterval(newValue)
    }

    func setSMARTMonitoringEnabled(_ enabled: Bool) {
        guard smartMonitoringEnabled != enabled else { return }
        defaults.set(enabled, forKey: DriveStatus.monitoringKey)
        applySMARTMonitoring(enabled)
    }

    private func applySMARTMonitoring(_ enabled: Bool) {
        guard smartMonitoringEnabled != enabled else { return }
        smartMonitoringEnabled = enabled
        connections.setSMARTMonitoringEnabled(enabled)
        alerts.resetSMARTObservation()
        if !enabled, var current = sample {
            current.sensors.removeAll { DriveStatus.isTemperatureSensor($0.name) }
            sample = current
        }
    }

    func setFrequencyMonitoringEnabled(_ enabled: Bool) {
        guard frequencyMonitoringEnabled != enabled else { return }
        defaults.set(enabled, forKey: SensorPreferences.frequencyMonitoringKey)
        applyFrequencyMonitoring(enabled)
    }

    func setAccessoryMonitoringEnabled(_ enabled: Bool) {
        guard accessoryMonitoringEnabled != enabled else { return }
        defaults.set(enabled, forKey: AccessoryBattery.monitoringKey)
        applyAccessoryMonitoring(enabled)
    }

    private func applyAccessoryMonitoring(_ enabled: Bool) {
        guard accessoryMonitoringEnabled != enabled else { return }
        accessoryMonitoringEnabled = enabled
        connections.setAccessoryMonitoringEnabled(enabled)
        lastAccessoryObservation = nil
        alerts.resetAccessoryObservation()
    }

    private func applyFrequencyMonitoring(_ enabled: Bool) {
        guard frequencyMonitoringEnabled != enabled else { return }
        frequencyMonitoringEnabled = enabled
        if !enabled, var current = sample {
            current.removeFrequencies()
            sample = current
        }
    }

    func reloadSettings() {
        let restoredInterval = TelemetryInterval(defaults: defaults)
        if interval != restoredInterval { applyInterval(restoredInterval) }
        applySMARTMonitoring(DriveStatus.monitoringEnabled(in: defaults))
        applyAccessoryMonitoring(AccessoryBattery.monitoringEnabled(in: defaults))
        applyFrequencyMonitoring(SensorPreferences.frequencyMonitoringEnabled(in: defaults))
        alerts.reloadSettings()
        shortcuts.reloadSettings()
        ScreenshotWindows.shared.reloadGroupsFromDefaults()
    }

    func applyFanShortcut(_ mode: FanControlMode) {
        guard !isPaused, !systemSleeping, FanService.supportsFanControl else { return }
        let fans = sample?.fans ?? []
        guard mode == .system || !fans.isEmpty else { return }
        fanService.apply(mode.request(fans: fans, manual: fanService.manualFloors, curve: fanCurve))
    }

    private var fanCurve: FanCurve {
        defaults.string(forKey: FanCurve.defaultsKey).flatMap(FanCurve.init(rawValue:)) ?? FanCurve()
    }

    private func applyFanPowerPolicy(_ snapshot: Snapshot) {
        guard FanService.supportsFanControl else { return }
        let policy = defaults.string(forKey: FanPowerPolicy.defaultsKey).flatMap(FanPowerPolicy.init(rawValue:)) ?? FanPowerPolicy()
        let service = fanService
        let settings = defaults
        fanPowerTransitions.observe(snapshot.powerSource, policy: policy) { mode in
            guard !service.isApplying else { return false }
            if mode == .system, !service.active { return true }
            let curve = settings.string(forKey: FanCurve.defaultsKey).flatMap(FanCurve.init(rawValue:)) ?? FanCurve()
            guard let request = mode.powerRuleRequest(fans: snapshot.fans ?? [], manual: service.manualFloors,
                                                     curve: curve) else { return false }
            if request == service.appliedRequest { return true }
            service.refreshRegistration()
            guard service.registration == .enabled else { return false }
            service.apply(request)
            return true
        }
    }

    private func applyInterval(_ newValue: TelemetryInterval) {
        let nextDelay = min(interval.rawValue, newValue.rawValue)
        interval = newValue
        // Retain the counter baselines and give the next sample a measurable interval.
        timer?.schedule(deadline: .now() + .seconds(nextDelay),
                        repeating: newValue.duration, leeway: newValue.leeway)
    }

    var historyEnd: Date { sample?.date ?? Date() }

    func clearHistory() throws -> Bool {
        let removedFiles = try historyDisk.reset()
        objectWillChange.send()
        history = HistoryTimeline(now: Date())
        historyStartUptime = ProcessInfo.processInfo.systemUptime
        lastSave = .distantPast
        lastAccessoryObservation = connections.accessoryObservation?.date
        recordedCoreCount = 0
        recordedInterfaceNames = []
        recordedDiskLabels = [:]
        recordedVolumeNames = [:]
        recordedGraphicsNames = [:]
        recordedBatteryNames = [:]
        recordedTemperatureNames = []
        recordedFrequencyNames = []
        recordedBoardSensorNames = []
        hasAmbientLightHistory = false
        return removedFiles
    }

    func historicalSeries(range: HistoryRange, value: KeyPath<HistoryPoint, Double?>) -> [HistoryMark] {
        history.series(range: range, end: historyEnd, recentCoverage: 4) { $0[keyPath: value] }
    }

    func utilizationSeries(range: HistoryRange, metric: UtilizationHistoryMetric) -> AveragedHistorySeries {
        history.utilizationSeries(range: range, end: historyEnd, metric: metric)
    }

    func loadAverageSeries(range: HistoryRange, window: LoadAverageWindow) -> AveragedHistorySeries {
        history.loadAverageSeries(range: range, end: historyEnd, window: window)
    }

    func memoryPressureSeries(range: HistoryRange) -> AveragedHistorySeries {
        history.memoryPressureSeries(range: range, end: historyEnd)
    }

    func sensorSeries(range: HistoryRange, name: String) -> [HistoryMark] {
        history.series(range: range, end: historyEnd, followsSamplingInterval: false, aggregation: .sensor(name)) { $0.sensors?[name] }
    }

    func sensorAverageSeries(range: HistoryRange, name: String) -> AveragedHistorySeries {
        history.sensorAverageSeries(range: range, end: historyEnd, name: name)
    }

    func sensorHistoryBounds(range: HistoryRange, name: String) -> ClosedRange<Double>? {
        history.sensorHistoryBounds(range: range, end: historyEnd, name: name)
    }

    func fanTargetSeries(range: HistoryRange, fanID: Int) -> [HistoryMark] {
        history.series(range: range, end: historyEnd, followsSamplingInterval: false) { $0.fanTargets?[fanID] }
    }

    func coreSeries(range: HistoryRange, selection: CPUHistorySelection) -> AveragedHistorySeries {
        switch selection {
        case .core(let index): return utilizationSeries(range: range, metric: .core(index))
        case .physicalCore(let index): return utilizationSeries(range: range, metric: .physicalCore(index))
        case .group(let type): return utilizationSeries(range: range, metric: .coreGroup(type.rawValue))
        }
    }

    func transferSeries(range: HistoryRange, metric: TransferHistoryMetric) -> AveragedHistorySeries {
        history.transferSeries(range: range, end: historyEnd, metric: metric)
    }

    func diskPeakSeries(range: HistoryRange, source: String,
                        direction: TransferHistoryMetric.Disk) -> [HistoryMark] {
        history.diskPeakSeries(range: range, end: historyEnd, source: source, direction: direction)
    }

    func transferPeakSeries(range: HistoryRange, metric: TransferHistoryMetric) -> [HistoryMark] {
        history.transferPeakSeries(range: range, end: historyEnd, metric: metric)
    }

    func resetNetworkUsage(interface: String) {
        var usage = networkUsage
        usage.reset(interface, at: sample?.date ?? Date())
        saveNetworkUsage(usage)
    }

    private func saveNetworkUsage(_ usage: NetworkUsage) {
        guard usage != networkUsage else { return }
        networkUsage = usage
        if let data = try? PropertyListEncoder().encode(usage) {
            defaults.set(data, forKey: NetworkUsage.defaultsKey)
        }
    }

    func graphicsMemorySeries(range: HistoryRange, device: String,
                              value: KeyPath<GraphicsMemoryReading, UInt64?>) -> [HistoryMark] {
        history.series(range: range, end: historyEnd, recentCoverage: 4) { point in
            point.graphicsMemory?[device]?[keyPath: value].map { Double($0) }
        }
    }

    func diskMenuHistory(source: String = "") -> [TransferMenuSample] {
        TransferMenuSample.recent(history.recent, endingAt: historyEnd) {
            let activity = $0.diskActivity(source: source)
            return (activity?.read, activity?.write)
        }
    }

    var diskLabels: [String: String] {
        var labels = recordedDiskLabels
        for disk in sample?.disks ?? [] { labels[disk.id] = disk.label }
        return labels
    }

    func volumeCapacitySeries(range: HistoryRange, volumeID: String, metric: VolumeCapacityMetric) -> [HistoryMark] {
        history.volumeCapacitySeries(range: range, end: historyEnd, volumeID: volumeID, metric: metric)
    }

    func networkMenuHistory(source: String? = "") -> [TransferMenuSample] {
        guard let source else { return [] }
        return TransferMenuSample.recent(history.recent, endingAt: historyEnd) { point in
            let activity = source.isEmpty ? point.networkThroughput : point.interfaceThroughput?[source]
            return (activity?.receive, activity?.send)
        }
    }

    func pagingMenuHistory() -> [TransferMenuSample] {
        TransferMenuSample.recent(history.recent, endingAt: historyEnd) { ($0.pageIn, $0.pageOut) }
    }

    func memoryMenuHistory(pressure: Bool) -> [MemoryMenuHistorySample] {
        MemoryMenuHistorySample.recent(history.recent, endingAt: historyEnd, pressure: pressure)
    }

    func cpuMenuHistory(scope: CPUMenuScope = .all, usageMode: CPUUsageMode = .total) -> [CPUMenuHistorySample] {
        CPUMenuHistorySample.recent(history.recent, endingAt: historyEnd, scope: scope, usageMode: usageMode)
    }

    func gpuMenuHistory() -> [GraphicsMenuHistorySample] {
        GraphicsMenuHistorySample.recent(history.recent, endingAt: historyEnd) { $0.gpu }
    }

    func graphicsMemoryMenuHistory(device: String) -> [GraphicsMenuHistorySample] {
        GraphicsMenuHistorySample.recent(history.recent, endingAt: historyEnd) {
            $0.graphicsMemory?[device]?.usageFraction
        }
    }

    func batterySeries(range: HistoryRange, battery: String,
                       value: (BatteryHistory) -> Double?) -> [HistoryMark] {
        history.series(range: range, end: historyEnd, recentCoverage: 4, aggregation: .latest) { point in
            point.batteries?[battery].flatMap(value)
        }
    }

    func accessoryBatterySeries(range: HistoryRange, battery: String) -> [HistoryMark] {
        history.accessoryBatterySeries(range: range, end: historyEnd, battery: battery)
    }

    private func receive(_ reading: Snapshot) {
        applyFanPowerPolicy(reading)
        var snapshot = reading
        ApplicationResponsiveness.update(&snapshot.processes)
        if !frequencyMonitoringEnabled { snapshot.removeFrequencies() }
        snapshot.sensors.append(contentsOf: connections.driveTemperatures)
        if snapshot.uptime >= historyStartUptime {
            var point = HistoryPoint(snapshot, includeSensors: true, samplingCoverage: interval.historyCoverage)
            point.sensorSamplingCoverage = interval.historyCoverage
            if pendingSleepBreak { point.sleepResumeDates = [point.date] }
            if let observation = connections.accessoryObservation, observation.date != lastAccessoryObservation,
               observation.date <= snapshot.date {
                lastAccessoryObservation = observation.date
                point.accessoryObservations = [observation]
                for (id, reading) in observation.readings { recordedBatteryNames[id] = reading.name }
            }
            recordedTemperatureNames.formUnion(point.selectableTemperatureNames)
            recordedFrequencyNames.formUnion(point.selectableFrequencyNames)
            recordedBoardSensorNames.formUnion(point.selectableBoardSensorNames)
            hasAmbientLightHistory = hasAmbientLightHistory || point.sensors?[Sensor.ambientLightName] != nil
            recordedCoreCount = max(recordedCoreCount, point.cores?.count ?? 0)
            if let interfaces = point.interfaceThroughput { recordedInterfaceNames.formUnion(interfaces.keys) }
            for (id, disk) in point.physicalDisks ?? [:] { recordedDiskLabels[id] = disk.label }
            for (id, volume) in point.volumeCapacity ?? [:] { recordedVolumeNames[id] = volume.name }
            for (id, gpu) in point.graphicsMemory ?? [:] { recordedGraphicsNames[id] = gpu.name }
            for (id, battery) in point.batteries ?? [:] { recordedBatteryNames[id] = battery.name }
            history.record(point)
            if pendingSleepBreak || abs(snapshot.date.timeIntervalSince(lastSave)) >= 60 { saveHistory(at: snapshot.date) }
            pendingSleepBreak = false
        }
        if let interfaces = snapshot.interfaces {
            var usage = networkUsage
            usage.record(interfaces, at: snapshot.date)
            saveNetworkUsage(usage)
        }
        displayGraphics = DisplayGraphics.current()
        windowServerFrameRate = WindowServerFrameRate.current()
        space.startupFree = snapshot.volumes.first { $0.id == "/" }?.free
        sample = snapshot
        let networkDisplays = MenuLayout.configuredNetworkDisplays(defaults)
        let combinedNetworkDisplays = MenuLayout.configuredCombinedNetworkDisplays(defaults)
        let ipDisplay = defaults.string(forKey: PublicIPDisplay.defaultsKey)
            .flatMap(PublicIPDisplay.init(rawValue:)) ?? .both
        let showsIPCountry = networkDisplays.contains(.publicIPCountry) || combinedNetworkDisplays.contains(.publicIPCountry)
        let flagVPNOnlyKey = NetworkDisplay.countryFlagVPNOnlyKey
        let checksVPN = networkDisplays.contains(.vpnStatus) || combinedNetworkDisplays.contains(.vpnStatus)
            || (networkDisplays.contains(.publicIPCountry) && defaults.bool(forKey: flagVPNOnlyKey))
            || (combinedNetworkDisplays.contains(.publicIPCountry)
                && defaults.bool(forKey: MenuLayout.combinedAppearanceKey(flagVPNOnlyKey)))
        let pingTarget = networkDisplays.contains(where: \.usesPing)
            ? NetworkPingTarget(defaults.string(forKey: NetworkPingTarget.defaultsKey) ?? NetworkPingTarget.defaultHost)
            : nil
        let combinedPingTarget = combinedNetworkDisplays.contains(where: \.usesPing)
            ? NetworkPingTarget(defaults.string(forKey: MenuLayout.combinedAppearanceKey(NetworkPingTarget.defaultsKey))
                                ?? NetworkPingTarget.defaultHost)
            : nil
        let panelPingTargets = NetworkPanelPingHosts.enabledTargets(in: defaults)
        let endpoint = defaults.string(forKey: InternetCheckEndpoint.defaultsKey).flatMap(InternetCheckEndpoint.init)
        if internetCheckEndpoint != endpoint {
            internetCheckEndpoint = endpoint
            alerts.resetInternetObservation()
        }
        let statusSources = [
            (networkDisplays, NetworkMenuSource.defaultsKey),
            (combinedNetworkDisplays, MenuLayout.combinedAppearanceKey(NetworkMenuSource.defaultsKey))
        ].compactMap { displays, key in
            displays.contains(where: \.usesInternetStatus) ? defaults.string(forKey: key) ?? "" : nil
        }
        let observations = statusSources.map { connections.internetObservation(source: $0, interfaces: snapshot.interfaces) }
        networkChecks.update(pathAvailable: connections.connected,
                             checksInternet: alerts.isEnabled(.offline) || alerts.isEnabled(.internetChanged)
                                || observations.contains { $0 == nil },
                             checksAddress: alerts.isEnabled(.publicIP), uptime: snapshot.uptime,
                             checksWiFi: alerts.isEnabled(.wifiChanged) || networkDisplays.contains(where: \.usesWiFi)
                                || combinedNetworkDisplays.contains(where: \.usesWiFi),
                             checksInterface: alerts.isEnabled(.primaryInterfaceChanged),
                             checksVPN: checksVPN,
                             countryFamilies: showsIPCountry ? ipDisplay.families : [],
                             pingTarget: pingTarget,
                             combinedPingTarget: combinedPingTarget, panelPingTargets: panelPingTargets,
                             internetEndpoint: endpoint,
                             internetInterface: connections.networkInterface,
                             interfaceTargets: Set(observations.compactMap { $0?.target }))
        alerts.evaluate(snapshot, internetAvailable: networkChecks.internetAvailable, publicIPReadings: networkChecks.addressesForAlerts,
                        networkIdentity: networkChecks.identity,
                        accessories: connections.accessories, drives: connections.drives,
                        localAddresses: connections.observedAddresses,
                        displayGraphics: displayGraphics,
                        maximumSampleGap: interval.alertGap)
        let currentWeatherRule = usesCurrentWeatherRule
        let notificationRules = alerts.activeRules
        let menuWeatherEnabled = WeatherRefreshInterval.selection(in: defaults) != .off
            && MenuLayout.usesWeather(defaults)
        if currentWeatherRule || PlacesPreferences.usesCurrentLocation(defaults) {
            if currentWeatherRule || menuWeatherEnabled || MenuLayout.usesAstronomy(defaults)
                || MenuLayout.usesClockMoonPhase(defaults)
                || notificationRules.contains(where: { $0.metric.usesWeatherLocation && $0.weatherPlace == .selected }) {
                weatherLocation.refreshIfNeeded(now: snapshot.date)
            }
        } else {
            weatherLocation.discard()
        }
        let currentPlace = weatherLocation.place
        scheduledAlerts.update(rules: notificationRules, now: snapshot.date, currentPlace: currentPlace)
        weather.update(now: snapshot.date, defaults: defaults, currentPlace: currentPlace)
        astronomy.update(now: snapshot.date, defaults: defaults, currentPlace: currentPlace)
    }

    var usesCurrentWeatherRule: Bool {
        alerts.activeRules.contains { $0.metric.usesWeatherLocation && $0.weatherPlace == .current }
    }

    private func saveHistory(at date: Date) {
        guard lastSave != date else { return }
        lastSave = date
        let coarse = history.takeChangedDays(onlyUpdated: true)
        let daily = history.takeChangedDailySummaries(onlyUpdated: true)
        let boundary = history.takeRecentChangeBoundary()
        historyDisk.save(recent: history.recent, changedDays: coarse, changedDailySummaries: daily,
                         now: date, replacingRecentFrom: boundary)
    }
}

private enum Page: String, CaseIterable {
    case combined = "Combined"
    case summary = "Overview", activity = "Activity", hardware = "Hardware", network = "Network"
    case power = "Power", places = "Places", tools = "Tools", settings = "Settings"

    init(metric: MenuMetric) {
        switch metric {
        case .cpu, .memory, .gpu: self = .activity
        case .disk, .temperature, .fan, .gpuMemory: self = .hardware
        case .network: self = .network
        case .battery: self = .power
        case .clock, .weather, .astronomy: self = .places
        }
    }
}

enum CPUHistorySelection: Hashable {
    case core(Int)
    case physicalCore(Int)
    case group(CPUCoreType)

    func coreType(in sample: Snapshot) -> CPUCoreType? {
        switch self {
        case .core(let index): sample.coreType(at: index)
        case .physicalCore: nil
        case .group(let type): type
        }
    }

    func label(in sample: Snapshot) -> String {
        switch self {
        case .core(let index):
            let name = "Core \(index + 1)"
            return coreType(in: sample).map { name + " (" + $0.abbreviation + ")" } ?? name
        case .physicalCore(let index): return "Physical core \(index + 1)"
        case .group(let type): return type.label
        }
    }

    func currentUsage(in sample: Snapshot) -> Double? {
        switch self {
        case .core(let index): sample.cores.indices.contains(index) ? sample.cores[index] : nil
        case .physicalCore(let index):
            sample.physicalCoreExecution.flatMap { $0.indices.contains(index) ? $0[index]?.total : nil }
        case .group(let type): sample.coreGroupUsage?[type.rawValue]
        }
    }
}

private enum ActivityChart: String, CaseIterable {
    case utilization = "Utilization", cpuUsage = "CPU user and system usage", cores = "CPU cores",
         loadAverage = "Load average", memory = "Memory"

    init(metric: MenuMetric?, cpuDisplay: CPUMenuDisplay) {
        switch metric {
        case .memory: self = .memory
        case .cpu where cpuDisplay.usesLoadAverage: self = .loadAverage
        case .cpu: self = .cpuUsage
        default: self = .utilization
        }
    }
}

private enum HardwareView: String, CaseIterable {
    case components = "Components", storage = "Storage", sensors = "Sensors"

    init(metric: MenuMetric?) {
        if metric == .disk { self = .storage }
        else if metric?.sensorKind != nil { self = .sensors }
        else { self = .components }
    }
}

enum DiskChart: String, CaseIterable {
    case throughput = "Throughput", peaks = "Peak throughput", operations = "IOPS"
}

enum NetworkHistoryChart: String, CaseIterable {
    static let defaultsKey = "PulseDeck.Network.historyChart"
    case throughput = "Throughput", peaks = "Peak throughput"

    var intervalHelp: LocalizedStringKey {
        switch self {
        case .throughput: return "Each interval shows the average transfer rate."
        case .peaks: return "Each interval shows the highest sampled receive and send rates."
        }
    }
}

enum StorageSection: String, CaseIterable {
    case activity = "Disk activity", capacity = "Volume capacity"
}

enum BatteryChart: String, CaseIterable {
    case level = "Charge level", estimate = "Time estimate"
}

@MainActor struct PulseDeckApp: App {
    @NSApplicationDelegateAdaptor(StatusBarController.self) private var statusBar

    var body: some Scene {
        Settings { EmptyView() }
    }
}

@MainActor final class StatusBarController: NSObject, NSApplicationDelegate, NSPopoverDelegate, NSMenuDelegate {
    private let offerSetup = FirstRunSetup.shouldOffer()
    private lazy var monitor = Monitor()
    private let popover = NSPopover()
    private var overviewPanel: ShortcutPanel?
    private var shortcutsPanel: ShortcutPanel?
    private var statusItem: NSStatusItem?
    private var screenshotStatusItem: NSStatusItem?
    private var screenshotCaptureItem: NSMenuItem?
    private var pastePinItem: NSMenuItem?
    private var togglePinsItem: NSMenuItem?
    private var restoreClickablePinsItem: NSMenuItem?
    private var repeatScreenshotItem: NSMenuItem?
    private var latestScreenshotItem: NSMenuItem?
    private var retryScreenshotShortcutItem: NSMenuItem?
    private var defaultsObserver: NSObjectProtocol?
    private let notificationResponses = NotificationResponseHandler()

    func applicationWillFinishLaunching(_ notification: Notification) {
        UNUserNotificationCenter.current().delegate = notificationResponses
        DistributedNotificationCenter.default().addObserver(
            self, selector: #selector(reopenOverview(_:)), name: ApplicationInstance.showOverview,
            object: ApplicationInstance.user, suspensionBehavior: .deliverImmediately
        )
        DistributedNotificationCenter.default().addObserver(
            self, selector: #selector(handleScreenshotCommand(_:)), name: ScreenshotAutomation.commandNotification,
            object: ApplicationInstance.user, suspensionBehavior: .deliverImmediately
        )
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        #if PULSEDECK_SPARKLE
        _ = SparkleReleaseUpdates.shared
        #endif
        popover.delegate = self
        popover.behavior = .transient
        popover.animates = false
        installStatusItem()
        installScreenshotStatusItem()
        applyPanelAppearance()
        ImageTextWindow.shared.onBeginCapture = { [weak self] in
            self?.popover.close()
            self?.overviewPanel?.orderOut(nil)
            self?.shortcutsPanel?.orderOut(nil)
        }
        defaultsObserver = NotificationCenter.default.addObserver(
            forName: UserDefaults.didChangeNotification, object: UserDefaults.standard, queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                self?.applyPanelAppearance()
                self?.syncScreenshotStatusItemVisibility()
            }
        }
        monitor.shortcuts.onShortcut = { [weak self] target in
            guard let self else { return }
            switch target {
            case .fanMode(let mode):
                monitor.applyFanShortcut(mode)
            case .panel(let metric):
                dashboardPanel(for: metric).toggle(metric, monitor: monitor)
            case .captureImageText:
                ImageTextWindow.shared.capture()
            case .pasteClipboardPin:
                _ = ScreenshotWindows.shared.pasteFromClipboard()
            case .toggleAllPins:
                ScreenshotWindows.shared.toggleAllPinsVisibility()
            case .captureOCRToClipboard:
                ImageTextWindow.shared.captureOCRToClipboard()
            case .captureFullScreen:
                ImageTextWindow.shared.captureFullScreen()
            case .repeatLastCapture:
                if let region = ScreenshotWindows.shared.lastRegion {
                    ImageTextWindow.shared.capture(repeating: region)
                }
            }
        }
        monitor.shortcuts.start()
        ScreenshotWindows.shared.restorePersistedPins()
        if let command = ScreenshotCommand.parse(arguments: Array(CommandLine.arguments.dropFirst())) {
            ScreenshotAutomation.execute(command)
        } else if CommandLine.arguments.dropFirst().contains("--show-overview") {
            showOverview()
        } else if offerSetup {
            FirstRunSetup.shared.show(monitor: monitor, firstRun: true)
        }
    }

    func application(_ application: NSApplication, open urls: [URL]) {
        for url in urls {
            if let command = ScreenshotCommand.parse(url: url) {
                ScreenshotAutomation.execute(command)
            }
        }
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        showOverview()
        return false
    }

    private func showOverview() {
        dashboardPanel(for: nil).show(nil, monitor: monitor)
    }

    @objc private func reopenOverview(_ notification: Notification) {
        showOverview()
    }

    @objc private func handleScreenshotCommand(_ notification: Notification) {
        ScreenshotAutomation.handleNotification(notification)
    }

    private func dashboardPanel(for metric: MenuMetric?) -> ShortcutPanel {
        popover.close()
        if metric == nil {
            if let overviewPanel { return overviewPanel }
            let panel = ShortcutPanel(persistent: true)
            overviewPanel = panel
            return panel
        }
        if let shortcutsPanel { return shortcutsPanel }
        let panel = ShortcutPanel()
        shortcutsPanel = panel
        return panel
    }

    func applicationWillTerminate(_ notification: Notification) {
        if let defaultsObserver { NotificationCenter.default.removeObserver(defaultsObserver) }
        DistributedNotificationCenter.default().removeObserver(self, name: ApplicationInstance.showOverview,
                                                                object: ApplicationInstance.user)
        DistributedNotificationCenter.default().removeObserver(self, name: ScreenshotAutomation.commandNotification,
                                                                object: ApplicationInstance.user)
    }

    func popoverDidClose(_ notification: Notification) {
        popover.contentViewController = nil
    }

    private func applyPanelAppearance() {
        PanelAppearance.apply(to: popover)
        if let overviewPanel { PanelAppearance.apply(to: overviewPanel) }
        if let shortcutsPanel { PanelAppearance.apply(to: shortcutsPanel) }
    }

    private func syncScreenshotStatusItemVisibility() {
        let shouldShow = ScreenshotPreferences.load().showScreenshotMenuBarItem
        if screenshotStatusItem?.isVisible != shouldShow {
            screenshotStatusItem?.isVisible = shouldShow
        }
    }

    private func installStatusItem() {
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        item.autosaveName = "PulseDeck.MenuBar.Primary"
        if !item.isVisible { item.isVisible = true }
        statusItem = item
        guard let button = item.button else { return }
        button.target = self
        button.action = #selector(showPanel(_:))
        button.toolTip = AppBrand.displayName
        button.setAccessibilityLabel(AppBrand.displayName)
        host(PulseDeckStatusContent(monitor: monitor), in: item, button: button)
    }

    private func installScreenshotStatusItem() {
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        item.autosaveName = "PulseDeck.MenuBar.Screenshot"
        item.isVisible = ScreenshotPreferences.load().showScreenshotMenuBarItem
        screenshotStatusItem = item
        let title = String(localized: "Screenshot and Translation")
        item.button?.image = NSImage(systemSymbolName: "viewfinder", accessibilityDescription: title)
        item.button?.toolTip = title
        item.button?.setAccessibilityLabel(title)

        let menu = NSMenu(title: title)
        menu.delegate = self
        screenshotCaptureItem = addScreenshotItem(String(localized: "Capture Region"), action: #selector(captureRegion), to: menu)
        _ = addScreenshotItem(String(localized: "Capture Active Display"), action: #selector(captureFullScreen), to: menu)
        _ = addScreenshotItem(String(localized: "Capture and Copy OCR Text"), action: #selector(captureOCRToClipboard), to: menu)

        let delayed = NSMenuItem(title: String(localized: "Delayed Capture"), action: nil, keyEquivalent: "")
        let delays = NSMenu()
        for seconds in [3, 5, 10] {
            let item = addScreenshotItem(String(localized: "\(seconds) seconds"), action: #selector(captureDelayed(_:)), to: delays)
            item.tag = seconds
        }
        delayed.submenu = delays
        menu.addItem(delayed)

        let fixed = NSMenuItem(title: String(localized: "Capture with Fixed Ratio"), action: nil, keyEquivalent: "")
        let sizes = NSMenu()
        for aspect in CaptureAspect.allCases {
            let item = addScreenshotItem(aspect.rawValue, action: #selector(captureFixedRegion(_:)), to: sizes)
            item.representedObject = aspect.rawValue
        }
        fixed.submenu = sizes
        menu.addItem(fixed)
        repeatScreenshotItem = addScreenshotItem(String(localized: "Repeat Last Region"), action: #selector(repeatScreenshot), to: menu)
        menu.addItem(.separator())

        pastePinItem = addScreenshotItem(String(localized: "Pin Clipboard to Screen"), action: #selector(pasteClipboardPin), to: menu)
        togglePinsItem = addScreenshotItem(String(localized: "Hide All Pinned Images"), action: #selector(toggleAllPins), to: menu)
        restoreClickablePinsItem = addScreenshotItem(String(localized: "Restore Clickable Pins"), action: #selector(restoreClickablePins), to: menu)
        restoreClickablePinsItem?.isHidden = true
        latestScreenshotItem = addScreenshotItem(String(localized: "Show Latest Screenshot"), action: #selector(showLatestScreenshot), to: menu)
        _ = addScreenshotItem(String(localized: "Manage Pinned Images…"), action: #selector(showPinnedImages), to: menu)
        _ = addScreenshotItem(title, action: #selector(showScreenshotWindow), to: menu)
        menu.addItem(.separator())
        _ = addScreenshotItem(String(localized: "Open Image…"), action: #selector(openScreenshotImage), to: menu)
        _ = addScreenshotItem(String(localized: "Paste Image"), action: #selector(pasteScreenshotImage), to: menu)
        retryScreenshotShortcutItem = addScreenshotItem(String(localized: "Retry Screenshot Shortcut"),
                                                        action: #selector(retryScreenshotShortcut), to: menu)
        retryScreenshotShortcutItem?.isHidden = true
        item.menu = menu
    }

    private func addScreenshotItem(_ title: String, action: Selector, to menu: NSMenu) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: action, keyEquivalent: "")
        item.target = self
        menu.addItem(item)
        return item
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        guard menu === screenshotStatusItem?.menu else { return }
        let title = String(localized: "Capture Region")
        if let key = monitor.shortcuts.activeKey(for: .captureImageText) {
            screenshotCaptureItem?.title = "\(title) (\(key.label))"
        } else {
            screenshotCaptureItem?.title = title
        }
        let pasteTitle = String(localized: "Pin Clipboard to Screen")
        if let key = monitor.shortcuts.activeKey(for: .pasteClipboardPin) {
            pastePinItem?.title = "\(pasteTitle) (\(key.label))"
        } else {
            pastePinItem?.title = pasteTitle
        }
        let toggleTitle = ScreenshotWindows.shared.allPinsHidden
            ? String(localized: "Show All Pinned Images")
            : String(localized: "Hide All Pinned Images")
        if let key = monitor.shortcuts.activeKey(for: .toggleAllPins) {
            togglePinsItem?.title = "\(toggleTitle) (\(key.label))"
        } else {
            togglePinsItem?.title = toggleTitle
        }
        togglePinsItem?.isHidden = ScreenshotWindows.shared.pins.isEmpty
        restoreClickablePinsItem?.isHidden = !ScreenshotWindows.shared.hasClickThroughPins
        retryScreenshotShortcutItem?.isHidden = monitor.shortcuts.errors[.captureImageText] == nil
        latestScreenshotItem?.isHidden = !ScreenshotWindows.shared.hasScreenshot
        repeatScreenshotItem?.isHidden = ScreenshotWindows.shared.lastRegion == nil
    }

    @objc private func captureRegion() {
        Task { @MainActor in ImageTextWindow.shared.capture() }
    }

    @objc private func captureFullScreen() {
        Task { @MainActor in ImageTextWindow.shared.captureFullScreen() }
    }

    @objc private func captureOCRToClipboard() {
        Task { @MainActor in ImageTextWindow.shared.captureOCRToClipboard() }
    }

    @objc private func captureDelayed(_ sender: NSMenuItem) {
        let delay = max(1, sender.tag)
        Task { @MainActor in ImageTextWindow.shared.capture(delaySeconds: delay) }
    }

    @objc private func pasteClipboardPin() {
        _ = ScreenshotWindows.shared.pasteFromClipboard()
    }

    @objc private func toggleAllPins() {
        ScreenshotWindows.shared.toggleAllPinsVisibility()
    }

    @objc private func restoreClickablePins() {
        ScreenshotWindows.shared.disableAllClickThrough()
    }

    @objc private func captureFixedRegion(_ sender: NSMenuItem) {
        guard let value = sender.representedObject as? String, let aspect = CaptureAspect(rawValue: value) else { return }
        Task { @MainActor in ImageTextWindow.shared.capture(aspect: aspect) }
    }

    @objc private func repeatScreenshot() {
        guard let region = ScreenshotWindows.shared.lastRegion else { return }
        Task { @MainActor in ImageTextWindow.shared.capture(repeating: region) }
    }

    @objc private func showPinnedImages() { ScreenshotWindows.shared.showPinManager() }

    @objc private func showScreenshotWindow() { ImageTextWindow.shared.show() }

    @objc private func showLatestScreenshot() { ScreenshotWindows.shared.showLatest() }

    @objc private func openScreenshotImage() {
        ImageTextWindow.shared.show()
        ImageTextWindow.shared.openImage()
    }

    @objc private func pasteScreenshotImage() {
        ImageTextWindow.shared.show()
        ImageTextWindow.shared.pasteImage()
    }

    @objc private func retryScreenshotShortcut() {
        if let key = monitor.shortcuts.bindings[ShortcutTarget.captureImageText.key] {
            monitor.shortcuts.set(key, for: .captureImageText)
        }
    }

    private func host<Content: View>(_ content: Content, in item: NSStatusItem, button: NSStatusBarButton) {
        let linkRegion = MenuBarLinkRegion()
        let view = StatusHostingView(rootView: MenuBarItemContent(content: content, onLinkChange: {
            linkRegion.frame = $0
        }) { [weak item] width in
            guard let item else { return }
            let length = max(18, ceil(width))
            if item.length != length { item.length = length }
        })
        view.linkRegion = linkRegion
        view.frame = button.bounds
        view.autoresizingMask = [.width, .height]
        button.addSubview(view)
    }

    @objc private func showPanel(_ sender: NSStatusBarButton) {
        guard sender === statusItem?.button else { return }
        let layout = MenuLayout()
        if layout.showsOverviewIcon {
            dashboardPanel(for: nil).toggle(nil, monitor: monitor)
            return
        }
        if popover.isShown {
            popover.close()
            return
        }
        shortcutsPanel?.close()
        let dashboard = Dashboard(monitor: monitor, connections: monitor.connections,
                                  initialMetric: layout.isCombined ? nil : layout.primaryMetric,
                                  opensCombined: layout.isCombined,
                                  onNetworkAddressCopied: { [weak self] in self?.popover.close() })
        popover.contentSize = NSSize(width: 460, height: 510)
        popover.contentViewController = NSHostingController(rootView: dashboard)
        popover.show(relativeTo: sender.bounds, of: sender, preferredEdge: .minY)
    }
}

private struct PulseDeckStatusContent: View {
    @ObservedObject var monitor: Monitor
    @ObservedObject private var connections: Connections
    @ObservedObject private var networkChecks: NetworkChecks
    private var layout = MenuLayout()

    init(monitor: Monitor) {
        self.monitor = monitor
        connections = monitor.connections
        networkChecks = monitor.networkChecks
    }

    private var additionalReadouts: [MenuMetric] {
        let metrics = layout.additionalReadouts
        guard metrics.contains(.network) else { return metrics }
        let status = networkChecks.internetStatus(connections, source: layout.networkActivitySource,
                                                  interfaces: monitor.sample?.interfaces)
        return layout.showsNetworkIndicator(networkChecks.identity.vpnStatus, internetStatus: status)
            ? metrics : metrics.filter { $0 != .network }
    }

    var body: some View {
        HStack(spacing: 7) {
            MetricStatusItem(monitor: monitor, connections: connections)
            if !monitor.isPaused {
                ForEach(additionalReadouts) { metric in
                    MetricStatusItem(monitor: monitor, connections: connections, metric: metric)
                }
                if layout.showSensorPins, !layout.sensorPins.items.isEmpty {
                    SensorPinsStatus(pins: layout.sensorPins.items, readings: monitor.sample?.sensors ?? [],
                                     style: layout.statusStyle, layout: layout.sensorPinLayout)
                }
            }
        }
    }
}

@MainActor
final class MenuBarDisplayConfiguration: ObservableObject {
    static let shared = MenuBarDisplayConfiguration()

    @Published private(set) var hasMultipleDisplays: Bool
    private var observation: AnyCancellable?

    convenience init() {
        self.init(readDisplayCount: Self.onlineDisplayCount)
    }

    init(readDisplayCount: @escaping () -> Int) {
        hasMultipleDisplays = readDisplayCount() > 1
        observation = NotificationCenter.default.publisher(for: NSApplication.didChangeScreenParametersNotification)
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in
                guard let self else { return }
                let hasMultipleDisplays = readDisplayCount() > 1
                if self.hasMultipleDisplays != hasMultipleDisplays {
                    self.hasMultipleDisplays = hasMultipleDisplays
                }
            }
    }

    private static func onlineDisplayCount() -> Int {
        var count: UInt32 = 0
        if CGGetOnlineDisplayList(0, nil, &count) == .success {
            return Int(count)
        }
        return NSScreen.screens.count
    }
}

struct MenuBarItemContent<Content: View>: View {
    let content: Content
    let onWidthChange: (CGFloat) -> Void
    let onLinkChange: (CGRect?) -> Void
    @ObservedObject private var displays: MenuBarDisplayConfiguration
    @AppStorage(MenuBarSpacing.defaultsKey) private var spacing = MenuBarSpacing.standard
    @AppStorage(MenuBarFontWeight.defaultsKey) private var fontWeight = MenuBarFontWeight.automatic
    @AppStorage(MenuBarFontSize.defaultsKey) private var fontSize = MenuBarFontSize.standard
    @AppStorage(MenuBarTypography.condensedKey) private var condensedFont = false

    @MainActor
    init(content: Content, displays: MenuBarDisplayConfiguration? = nil,
         onLinkChange: @escaping (CGRect?) -> Void = { _ in }, onWidthChange: @escaping (CGFloat) -> Void) {
        self.content = content
        self.displays = displays ?? .shared
        self.onLinkChange = onLinkChange
        self.onWidthChange = onWidthChange
    }

    var body: some View {
        let effectiveSpacing: MenuBarSpacing = displays.hasMultipleDisplays ? .standard : spacing
        content
            .environment(\.menuBarTypography, MenuBarTypography(weight: fontWeight, size: fontSize,
                                                               condensed: condensedFont))
            .fixedSize()
            .padding(.horizontal, effectiveSpacing.horizontalPadding)
            .background {
                GeometryReader { geometry in
                    Color.clear
                        .onAppear { onWidthChange(geometry.size.width) }
                        .onChange(of: geometry.size.width) { onWidthChange($0) }
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .coordinateSpace(name: MenuBarLinkRegion.coordinateSpace)
            .onPreferenceChange(MenuBarLinkRegion.self, perform: onLinkChange)
    }
}

private struct MenuBarSpacingControls: View {
    @Binding var spacing: MenuBarSpacing
    @ObservedObject private var displays = MenuBarDisplayConfiguration.shared

    init(spacing: Binding<MenuBarSpacing>) {
        _spacing = spacing
    }

    var body: some View {
        Picker("Menu bar spacing", selection: $spacing) {
            ForEach(MenuBarSpacing.allCases, id: \.self) { Text(LocalizedStringKey($0.rawValue)).tag($0) }
        }
        if displays.hasMultipleDisplays && spacing == .compact {
            Text("Standard spacing is in use while multiple displays are connected.")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }
}

private final class MenuBarLinkRegion: PreferenceKey {
    static let coordinateSpace = "PulseDeck status item"
    static var defaultValue: CGRect? { nil }

    var frame: CGRect?

    static func reduce(value: inout CGRect?, nextValue: () -> CGRect?) {
        if let region = nextValue() { value = region }
    }
}

private final class StatusHostingView<Content: View>: NSHostingView<Content> {
    var linkRegion: MenuBarLinkRegion?

    override func hitTest(_ point: NSPoint) -> NSView? {
        if NSApp.currentEvent?.modifierFlags.contains(.command) == true { return nil }
        guard let frame = linkRegion?.frame else { return nil }
        let local = convert(point, from: superview)
        let relativePoint = CGPoint(x: local.x - bounds.minX,
                                    y: isFlipped ? local.y - bounds.minY : bounds.maxY - local.y)
        guard frame.contains(relativePoint) else { return nil }
        return super.hitTest(point)
    }
}

@MainActor final class ShortcutPanel: NSPanel {
    private let persistent: Bool
    private var hasPositioned = false
    private var metric: MenuMetric?

    init(persistent: Bool = false) {
        self.persistent = persistent
        super.init(contentRect: NSRect(x: 0, y: 0, width: 460, height: 510),
                   styleMask: [.titled, .closable, .utilityWindow],
                   backing: .buffered, defer: false)
        isReleasedWhenClosed = false
        hidesOnDeactivate = !persistent
        if persistent {
            isFloatingPanel = true
            level = .floating
            isMovableByWindowBackground = true
        }
        collectionBehavior = [.moveToActiveSpace, .fullScreenAuxiliary]
    }

    func toggle(_ metric: MenuMetric?, monitor: Monitor) {
        if isVisible && self.metric == metric {
            close()
            return
        }
        show(metric, monitor: monitor)
    }

    func show(_ metric: MenuMetric?, monitor: Monitor) {
        PanelAppearance.apply(to: self)
        if self.metric != metric || !(contentView is NSHostingView<Dashboard>) {
            self.metric = metric
            title = "PulseDeck · " + (metric?.rawValue ?? "Overview")
            contentView = NSHostingView(rootView: Dashboard(monitor: monitor, connections: monitor.connections,
                                                            initialMetric: metric,
                                                            onClosePanel: { [weak self] in self?.close() }))
        }
        let screens = NSScreen.screens
        let dragArea = NSRect(x: frame.midX - 20, y: frame.maxY - 18, width: 40, height: 16)
        if (!persistent || !hasPositioned || !screens.contains { $0.visibleFrame.intersects(dragArea) }),
           let screen = screens.first(where: { $0.frame.contains(NSEvent.mouseLocation) }) ?? NSScreen.main {
            let area = screen.visibleFrame
            setFrameOrigin(NSPoint(x: max(area.minX, area.maxX - frame.width - 8),
                                   y: max(area.minY, area.maxY - frame.height - 8)))
            hasPositioned = true
        }
        NSApp.activate(ignoringOtherApps: true)
        makeKeyAndOrderFront(nil)
    }

    override func cancelOperation(_ sender: Any?) { close() }

    override func close() {
        super.close()
        contentView = nil
        metric = nil
    }
}

struct MetricStatusItem: View {
    @ObservedObject var monitor: Monitor
    @ObservedObject var connections: Connections
    @ObservedObject private var weather: WeatherStatus
    @ObservedObject private var astronomy: AstronomyStatus
    @ObservedObject private var networkChecks: NetworkChecks
    @AppStorage(PublicIPDisplay.defaultsKey) private var publicIPDisplay = PublicIPDisplay.both
    let metric: MenuMetric?
    private var primaryLayout = MenuLayout()
    private var combinedLayout = MenuLayout(combinedAppearance: true)
    private var appearance = AppearancePreferences()
    @Environment(\.menuBarTypography) private var sharedTypography
    @Environment(\.colorScheme) private var colorScheme

    private var layout: MenuLayout {
        metric == nil && primaryLayout.isCombined ? combinedLayout : primaryLayout
    }

    init(monitor: Monitor, connections: Connections, metric: MenuMetric? = nil) {
        self.monitor = monitor
        self.connections = connections
        self.weather = monitor.weather
        self.astronomy = monitor.astronomy
        self.networkChecks = monitor.networkChecks
        self.metric = metric
    }

    private var selected: MenuMetric? { metric ?? (layout.isCombined ? nil : layout.primaryMetric) }

    var body: some View {
        if metric == nil && primaryLayout.showsOverviewIcon {
            if primaryLayout.showsOverviewCPU && !monitor.isPaused {
                StatusLabel(title: percent(monitor.sample?.cpu), name: "CPU", symbol: "waveform.path",
                            style: .iconAndValue)
                    .environment(\.menuBarTypography, typography(for: .cpu))
            } else {
                Image(systemName: monitor.isPaused ? "pause.fill" : "waveform.path")
                    .accessibilityHidden(true)
            }
        } else {
            statusContent
                .environment(\.menuBarTypography, selected.map(typography) ?? sharedTypography)
        }
    }

    private func typography(for metric: MenuMetric) -> MenuBarTypography {
        layout.metricTypography[metric] ?? sharedTypography
    }

    @ViewBuilder private var statusContent: some View {
        let selected = self.selected
        let battery = layout.batteryMenuEntry(monitor.sample)
        let customPower = battery.usesCustomDisplay || layout.accessoryBatteries.hasMenuItems
        let entries = selected == nil ? combinedEntries : []
        let combined = entries.compactMap(\.metric)
        let hasSpacer = entries.contains { $0.metric == nil }
        let cpuBars = layout.statusStyle == .icon ? [] : layout.cpuDisplay.bars(
            for: monitor.sample, scope: layout.cpuScope, usageMode: layout.cpuUsageMode,
            combineHyperThreads: layout.combineHyperThreads
        )
        let showCPUGraph = layout.statusStyle != .icon &&
            (layout.cpuDisplay == .pie || layout.cpuDisplay == .history || !cpuBars.isEmpty)
        let showCPULabel = layout.statusStyle != .icon && layout.cpuDisplay.usesLabel
        let showCPUIcon = layout.cpuDisplay == .icon
        let hasCPUReadouts = !layout.cpuReadouts.items.isEmpty
        let showDiskActivity = layout.statusStyle != .icon &&
            (layout.diskDisplay == .activity || layout.diskDisplay.activityIndicator != nil)
        let hasNetworkReadouts = !layout.networkReadouts.items.isEmpty
        let showNetworkActivity = layout.statusStyle != .icon &&
            (layout.networkDisplay == .activity || layout.networkDisplay.activityIndicator != nil)
        let showDiskRates = layout.statusStyle != .icon && layout.diskDisplay == .stackedRates
        let showDiskCapacity = layout.statusStyle != .icon && layout.diskDisplay.usesCustomCapacityStatus
        let showNetworkRates = layout.statusStyle != .icon && layout.networkDisplay == .stackedRates
        let showNetworkIcon = layout.networkDisplay.usesIndicator
        let showMemoryStatus = layout.memoryDisplay == .icon ||
            (layout.statusStyle != .icon && layout.memoryDisplay.usesCustomStatus)
        if monitor.isPaused {
            StatusLabel(title: "Paused", name: metric?.rawValue ?? AppBrand.displayName,
                        symbol: "pause.fill", style: layout.statusStyle)
        } else if selected == nil && combined.isEmpty {
            Image(systemName: AppBrand.symbol).accessibilityLabel(AppBrand.displayName)
        } else if selected == .battery {
            batteryStatus(battery)
        } else if selected == .weather && weather.hasAttribution {
            weatherStatus(style: layout.statusStyle)
        } else if selected == .clock {
            clockStatus(style: layout.statusStyle)
        } else if selected == .astronomy && layout.astronomyMoonPhase {
            MoonMenuStatus(locationProvider: monitor.weatherLocation, style: layout.statusStyle)
        } else if selected == .gpu && layout.gpuDisplay != .utilization {
            gpuStatus(style: layout.statusStyle)
        } else if selected == .gpuMemory && layout.graphicsMemoryDisplay != .amount {
            graphicsMemoryStatus(style: layout.statusStyle)
        } else if selected == .temperature && layout.temperatureDisplay == .icon {
            temperatureIcon
        } else if selected == .memory && showMemoryStatus {
            HStack(spacing: 4) {
                if layout.statusStyle == .iconAndValue && layout.memoryDisplay != .icon {
                    Image(systemName: MenuMetric.memory.symbol).accessibilityHidden(true)
                }
                memoryStatus
            }
        } else if selected == .disk && showDiskActivity {
            HStack(spacing: 4) {
                if layout.statusStyle == .iconAndValue {
                    Image(systemName: MenuMetric.disk.symbol).accessibilityHidden(true)
                }
                diskStatus
            }
        } else if selected == .disk && showDiskRates {
            diskRateStatus(style: layout.statusStyle)
        } else if selected == .disk && showDiskCapacity {
            diskCapacityStatus(style: layout.statusStyle)
        } else if selected == .network && hasNetworkReadouts {
            networkReadoutList(style: layout.statusStyle)
        } else if selected == .network && showNetworkIcon {
            if showsNetworkIndicator {
                networkIndicator()
            } else {
                StatusLabel(title: AppBrand.displayName, name: AppBrand.displayName, symbol: AppBrand.symbol, style: layout.statusStyle)
            }
        } else if selected == .network && showNetworkActivity {
            HStack(spacing: 4) {
                if layout.statusStyle == .iconAndValue {
                    Image(systemName: statusSymbol(.network)).accessibilityHidden(true)
                }
                networkStatus()
            }
        } else if selected == .network && showNetworkRates {
            networkRateStatus(style: layout.statusStyle)
        } else if selected == .network && layout.networkDisplay == .label {
            networkLabel
        } else if selected == .network && layout.networkDisplay.showsRate && layout.statusStyle != .icon {
            networkRateText(style: layout.statusStyle)
        } else if selected == .network && layout.networkDisplay.usesWiFi && layout.statusStyle != .icon {
            wifiStatus(style: layout.statusStyle)
        } else if selected == .network && layout.networkDisplay.usesPing {
            if showsNetworkIndicator {
                pingStatus(style: layout.statusStyle)
            } else {
                StatusLabel(title: AppBrand.displayName, name: AppBrand.displayName, symbol: AppBrand.symbol, style: layout.statusStyle)
            }
        } else if selected == .cpu && hasCPUReadouts {
            cpuReadoutList(style: layout.statusStyle)
        } else if selected == .cpu && (showCPULabel || showCPUIcon) {
            cpuLabeledStatus(style: layout.statusStyle)
        } else if selected == .cpu && showCPUGraph {
            HStack(spacing: 4) {
                if layout.statusStyle == .iconAndValue {
                    Image(systemName: MenuMetric.cpu.symbol).accessibilityHidden(true)
                }
                cpuStatus(cpuBars)
            }
        } else if combined.contains(.clock) || (customPower && combined.contains(.battery))
                    || (combined.contains(.weather) && weather.hasAttribution)
                    || (combined.contains(.astronomy) && layout.astronomyMoonPhase)
                    || (combined.contains(.cpu) && (hasCPUReadouts || showCPUGraph || showCPULabel || showCPUIcon))
                    || (combined.contains(.disk) && (showDiskActivity || showDiskRates || showDiskCapacity))
                    || (combined.contains(.network) && (hasNetworkReadouts || showNetworkActivity || showNetworkIcon || showNetworkRates))
                    || (combined.contains(.network) && layout.networkDisplay == .pingAndStatus)
                    || (combined.contains(.network) && layout.networkDisplay == .label)
                    || (combined.contains(.network) && layout.networkDisplay.usesWiFi && layout.statusStyle != .icon)
                    || (combined.contains(.memory) && showMemoryStatus)
                    || (combined.contains(.gpu) && layout.gpuDisplay != .utilization
                        && (layout.gpuDisplay == .icon || layout.statusStyle != .icon))
                    || (combined.contains(.gpuMemory) && layout.graphicsMemoryDisplay != .amount && layout.statusStyle != .icon)
                    || (combined.contains(.temperature) && layout.temperatureDisplay == .icon) {
            combinedItems(entries, battery: customPower ? battery : nil,
                          cpuBars: showCPUGraph ? cpuBars : nil, showMemoryStatus: showMemoryStatus)
        } else if layout.statusStyle != .icon &&
                    (hasSpacer || combined.contains(where: { layout.metricTypography[$0] != nil })
                     || (combined.contains(.network) && !layout.networkDisplay.textColorRoles.isEmpty)) {
            combinedText(entries)
        } else if hasSpacer {
            combinedItems(entries, battery: nil, cpuBars: nil, showMemoryStatus: false)
        } else {
            StatusLabel(title: title, name: metric?.rawValue ?? "PulseDeck",
                        symbol: selected.map(statusSymbol) ?? "waveform.path", style: layout.statusStyle)
        }
    }

    private func weatherStatus(style: StatusStyle) -> some View {
        HStack(spacing: 4) {
            StatusLabel(title: metricTitle(.weather), name: MenuMetric.weather.rawValue,
                        symbol: statusSymbol(.weather), style: style)
            Group {
                if weather.usesWillyWeather {
                    WillyWeatherAttribution(inMenuBar: true)
                } else if weather.usesChinaWeather, let url = WeatherProvider.chinaWeather.attributionURL {
                    Link("CMA", destination: url).accessibilityLabel("China Meteorological Administration").font(.caption2)
                } else {
                    AccuWeatherAttribution(inMenuBar: true)
                }
            }
            .background {
                GeometryReader { geometry in
                    Color.clear.preference(key: MenuBarLinkRegion.self,
                                           value: geometry.frame(in: .named(MenuBarLinkRegion.coordinateSpace)))
                }
            }
        }
    }

    private func clockStatus(style: StatusStyle) -> some View {
        HStack(spacing: 5) {
            if style != .icon || !layout.clockMoonPhase {
                MenuClockStatus(layout: layout.clocks, automaticSeconds: layout.clockSeconds, style: style,
                                flashSeparators: layout.flashClockSeparators)
            }
            if layout.clockMoonPhase {
                MoonMenuStatus(locationProvider: monitor.weatherLocation)
            }
        }
    }

    private func cpuStatus(_ bars: [CPUMenuBar], readout: CPUMenuReadout? = nil) -> some View {
        let display = readout?.display ?? layout.cpuDisplay
        let showsBackground = readout?.showsBackground ?? layout.cpuShowsBackground
        let scope = readout?.scope ?? layout.cpuScope
        let mode = readout?.usageMode ?? layout.cpuUsageMode
        let reading = mode.reading(total: scope.usage(in: monitor.sample), execution: scope.execution(in: monitor.sample))
        let marker = display == .groups ? nil : scope.type?.abbreviation
        return Group {
            if display.showsCoreBars {
                CPUMenuStatus(bars: bars, showGroupLabels: display == .groups,
                              distinguishTypes: layout.distinguishCoreTypes, scope: scope,
                              theme: appearance.menuBarGraphs, usageMode: mode, coreColors: layout.cpuCoreColors,
                              showsBackground: showsBackground)
            } else {
                CPUMenuGraph(display: display, usage: reading.usage,
                             history: display == .history ? monitor.cpuMenuHistory(scope: scope, usageMode: mode) : [],
                             scope: scope, distinguishTypes: layout.distinguishCoreTypes,
                             theme: appearance.menuBarGraphs, system: reading.system, usageMode: mode,
                             historyWidth: readout?.historyWidth ?? layout.cpuHistoryWidth, coreColors: layout.cpuCoreColors,
                             showsBackground: showsBackground)
            }
        }
        .padding(.leading, marker == nil ? 0 : 11)
        .overlay(alignment: .leading) {
            if let marker {
                Text(marker).menuBarText(size: 9, weight: .semibold)
                    .foregroundStyle(.primary).accessibilityHidden(true)
            }
        }
    }

    private func cpuLabeledStatus(style: StatusStyle, readout: CPUMenuReadout? = nil) -> some View {
        let display = readout?.display ?? layout.cpuDisplay
        let scope = readout?.scope ?? layout.cpuScope
        let mode = readout?.usageMode ?? layout.cpuUsageMode
        let reading = mode.reading(total: scope.usage(in: monitor.sample), execution: scope.execution(in: monitor.sample))
        let suffix: String
        switch mode {
        case .total: suffix = ""
        case .user: suffix = " User"
        case .system: suffix = " System"
        case .userAndSystem: suffix = " U/S"
        }
        let coreColor = layout.distinguishCoreTypes ? scope.type.map(layout.cpuCoreColors.color(for:)) : nil
        let color = coreColor ?? appearance.menuBarGraphs.cpuColor
        let name = scope.accessibilityLabel + (mode == .userAndSystem ? "" : suffix)
        return LabeledMetricStatus(label: scope.statusLabel + suffix, symbol: MenuMetric.cpu.symbol,
                                   style: display == .icon ? .icon : style,
                                   reading: display == .labeledBar
                                       ? .bar(reading.usage, color: color, secondaryFraction: reading.system ?? 0)
                                       : .value(reading.compactValue),
                                   accessibilityValue: reading.spokenValue, accessibilityName: name,
                                   showsBarBackground: readout?.showsBackground ?? layout.cpuShowsBackground)
    }

    private func cpuReadoutList(style: StatusStyle) -> some View {
        let readouts = layout.cpuReadouts.items
        return HStack(spacing: 5) {
            if style == .icon {
                Image(systemName: MenuMetric.cpu.symbol)
                    .accessibilityLabel(readouts.map { $0.title(sample: monitor.sample) }.joined(separator: ", "))
            } else {
                if style == .iconAndValue && !readouts.contains(where: { $0.display == .icon }) {
                    Image(systemName: MenuMetric.cpu.symbol).accessibilityHidden(true)
                }
                ForEach(readouts) { readout in
                    cpuReadout(readout)
                }
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("CPU")
    }

    @ViewBuilder private func cpuReadout(_ readout: CPUMenuReadout) -> some View {
        if readout.display.usesLabel || readout.display == .icon {
            cpuLabeledStatus(style: .value, readout: readout)
        } else if readout.display == .history || readout.display == .pie || readout.display.showsCoreBars {
            let bars = readout.display.bars(for: monitor.sample, scope: readout.scope, usageMode: readout.usageMode,
                                            combineHyperThreads: layout.combineHyperThreads)
            if readout.display.showsCoreBars && bars.isEmpty {
                Text(readout.title(sample: monitor.sample)).menuBarText()
            } else {
                cpuStatus(bars, readout: readout)
            }
        } else if readout.display == .percentage {
            Text(readout.percentageText(sample: monitor.sample)).menuBarText()
                .accessibilityLabel(readout.title(sample: monitor.sample))
        } else {
            Text(readout.title(sample: monitor.sample)).menuBarText()
        }
    }

    @ViewBuilder private func gpuStatus(style: StatusStyle) -> some View {
        let display = monitor.displayGraphics
        let usage = monitor.sample?.gpu
        let mode = layout.gpuDisplay
        let rate = monitor.windowServerFrameRate
        let title = mode.title(utilization: usage, display: display, frameRate: rate)
        let accessibility = mode.accessibilityTitle(utilization: usage, display: display, frameRate: rate)
        if mode == .labeledFrameRate {
            LabeledFrameRateStatus(value: title, style: style, accessibleTitle: accessibility ?? title)
        } else if mode == .history {
            GraphicsMenuHistoryGraph(label: "GPU", symbol: MenuMetric.gpu.symbol, style: style,
                                     samples: style == .icon ? [] : monitor.gpuMenuHistory(),
                                     width: layout.graphicsHistoryWidth,
                                     color: appearance.menuBarGraphs.colors(for: layout.palette).gpu,
                                     accessibilityValue: percent(usage),
                                     showsBackground: layout.graphBackgrounds[.gpuHistory])
        } else if mode == .labeledValue || mode == .labeledBar {
            let value = percent(usage)
            let color = appearance.menuBarGraphs.colors(for: layout.palette).gpu
            LabeledMetricStatus(label: "GPU", symbol: MenuMetric.gpu.symbol, style: style,
                                  reading: mode == .labeledBar ? .bar(usage, color: color) : .value(value),
                                  accessibilityValue: value)
        } else {
            StatusLabel(title: title, name: "GPU", symbol: MenuMetric.gpu.symbol, style: mode == .icon ? .icon : style,
                        accessibleTitle: accessibility)
        }
    }

    @ViewBuilder private func graphicsMemoryStatus(style: StatusStyle) -> some View {
        let source = GraphicsMemoryMenu.effectiveSource(layout.graphicsMemorySource)
        let memory = GraphicsMemoryMenu.reading(in: monitor.sample?.graphics ?? [], source: source)
        let color = appearance.menuBarGraphs.colors(for: layout.palette).memory
        if layout.graphicsMemoryDisplay == .history {
            let device = source.isEmpty ? memory.graphics?.registryPath : source
            let samples = style == .icon ? [] : device.map(monitor.graphicsMemoryMenuHistory(device:)) ?? []
            GraphicsMenuHistoryGraph(label: memory.label, symbol: MenuMetric.gpuMemory.symbol, style: style,
                                     samples: samples, width: layout.graphicsHistoryWidth, color: color,
                                     accessibilityValue: memory.barAccessibilityValue,
                                     showsBackground: layout.graphBackgrounds[.gpuMemoryHistory])
        } else {
            let showsBar = layout.graphicsMemoryDisplay == .labeledBar
            LabeledMetricStatus(label: memory.label, symbol: MenuMetric.gpuMemory.symbol, style: style,
                                  reading: showsBar ? .bar(memory.barFraction, color: color) : .value(memory.value),
                                  accessibilityValue: showsBar ? memory.barAccessibilityValue : memory.value)
        }
    }

    private var temperatureIcon: some View {
        StatusLabel(title: metricTitle(.temperature), name: MenuMetric.temperature.rawValue,
                    symbol: MenuMetric.temperature.symbol, style: .icon)
    }

    @ViewBuilder private var diskStatus: some View {
        let source = layout.diskActivitySource
        let label = source.isEmpty ? "Disk activity" : "Activity for " + (monitor.diskLabels[source] ?? "previous disk")
        let activity = monitor.sample?.menuDiskActivity(source: source)
        let value = "Read \(rateLabel(activity?.read)), write \(rateLabel(activity?.write))"
        if let indicator = layout.diskDisplay.activityIndicator {
            let colors = appearance.menuBarGraphs.colors(for: layout.palette)
            TransferActivityIndicator(style: indicator, incoming: activity?.read, outgoing: activity?.write,
                                      incomingColor: colors.memory, outgoingColor: colors.gpu,
                                      label: label, value: value, showsBackground: layout.graphBackgrounds[indicator.diskBackground],
                                      minimumActiveReading: layout.diskActivityThreshold.bytesPerSecond,
                                      activityColors: layout.diskIndicatorColors(indicator).wrappedValue)
        } else {
            TransferMenuGraph(samples: monitor.diskMenuHistory(source: source), style: layout.diskGraphStyle,
                              palette: layout.palette, label: label + ", last minute", value: value,
                              theme: appearance.menuBarGraphs, showsBackground: layout.graphBackgrounds[.diskActivity],
                              width: layout.diskHistoryWidth, graphColors: layout.diskHistoryColors, scaling: .disk)
        }
    }

    @ViewBuilder private func networkStatus(for display: NetworkDisplay? = nil) -> some View {
        let source = NetworkMenuSource.resolved(layout.networkActivitySource, routes: connections.defaultRoutes)
        let activity = monitor.sample?.menuNetworkActivity(source: source)
        let label = networkActivityLabel(source)
        let value = "Download \(layout.networkRateLabel(activity?.receive, fullUnit: true)), upload \(layout.networkRateLabel(activity?.send, fullUnit: true))"
        if let indicator = (display ?? layout.networkDisplay).activityIndicator {
            let colors = appearance.menuBarGraphs.colors(for: layout.palette)
            TransferActivityIndicator(style: indicator, incoming: activity?.receive, outgoing: activity?.send,
                                      incomingColor: colors.memory, outgoingColor: colors.gpu,
                                      label: label, value: value, showsBackground: layout.graphBackgrounds[indicator.networkBackground],
                                      minimumActiveReading: layout.networkActivityThreshold.bytesPerSecond,
                                      activityColors: layout.networkIndicatorColors(indicator).wrappedValue)
        } else {
            TransferMenuGraph(samples: monitor.networkMenuHistory(source: source), style: layout.networkGraphStyle,
                              palette: layout.palette, label: label + ", last minute", value: value,
                              theme: appearance.menuBarGraphs, showsBackground: layout.graphBackgrounds[.networkActivity],
                              width: layout.networkHistoryWidth, graphColors: layout.networkHistoryColors, scaling: .network)
        }
    }

    private func networkActivityLabel(_ source: String?) -> String {
        if let source, !source.isEmpty { return "Network activity for " + source }
        return source == nil ? "Primary network activity" : "Network activity"
    }

    private func diskRateStatus(style: StatusStyle) -> some View {
        let activity = monitor.sample?.menuDiskActivity(source: layout.diskActivitySource)
        return StackedMetricStatus(symbol: style == .iconAndValue ? statusSymbol(.disk) : nil,
                                     name: "Disk activity",
                                     top: .init(name: "Read", marker: "R", value: rateLabel(activity?.read)),
                                     bottom: .init(name: "Write", marker: "W", value: rateLabel(activity?.write)),
                                     showMarkers: layout.diskRateLabels)
    }

    private func diskCapacityStatus(style: StatusStyle) -> some View {
        let volumes = monitor.sample?.volumes ?? []
        let capacities = layout.diskCapacityVolumes.capacities(volumes: volumes,
                                                               includeReclaimable: layout.includeReclaimableSpace)
        let startupName = volumes.first { $0.id == "/" }?.name ?? "Startup volume"
        return HStack(spacing: 5) {
            if style == .iconAndValue {
                Image(systemName: MenuMetric.disk.symbol).accessibilityHidden(true)
            }
            ForEach(capacities) { capacity in
                if layout.diskDisplay == .capacityBar {
                    VolumeCapacityMenuBar(name: capacity.name ?? startupName, capacity: capacity,
                                          color: appearance.menuBarGraphs.colors(for: layout.palette).memory)
                } else {
                    HStack(spacing: 3) {
                        if let name = capacity.name {
                            Text(name).menuBarText(size: 9).lineLimit(1).frame(maxWidth: 72)
                                .accessibilityHidden(true)
                        }
                        StackedMetricStatus(symbol: nil, name: capacity.name ?? "Startup volume",
                                            top: .init(name: "Used", marker: "U", value: bytes(capacity.used)),
                                            bottom: .init(name: "Available", marker: "A", value: bytes(capacity.available)),
                                            showMarkers: layout.diskCapacityLabels)
                    }
                }
            }
        }
    }

    private func networkRateStatus(style: StatusStyle) -> some View {
        let source = NetworkMenuSource.resolved(layout.networkActivitySource, routes: connections.defaultRoutes)
        let activity = monitor.sample?.menuNetworkActivity(source: source)
        return StackedMetricStatus(symbol: style == .iconAndValue ? statusSymbol(.network) : nil,
                                     name: networkActivityLabel(source),
                                     top: .init(name: "Download", marker: "↓", value: layout.networkRateLabel(activity?.receive),
                                                color: networkTextColor(.download)),
                                     bottom: .init(name: "Upload", marker: "↑", value: layout.networkRateLabel(activity?.send),
                                                   color: networkTextColor(.upload)),
                                     showMarkers: layout.networkRateArrows)
    }

    private func networkTextColor(_ role: NetworkMenuTextRole) -> Color {
        layout.networkTextColors.color(role, scheme: colorScheme)
    }

    private var networkLabel: some View {
        Text("Network").menuBarText(weight: .semibold).foregroundStyle(networkTextColor(.label))
    }

    private func networkRateText(style: StatusStyle, display: NetworkDisplay? = nil) -> some View {
        let display = display ?? layout.networkDisplay
        let title = networkTitle(display)
        return HStack(spacing: style == .iconAndValue ? 4 : 0) {
            if style == .iconAndValue {
                Image(systemName: statusSymbol(.network)).accessibilityHidden(true)
            }
            if display == .both, let sample = monitor.sample {
                let source = NetworkMenuSource.resolved(layout.networkActivitySource, routes: connections.defaultRoutes)
                let activity = sample.menuNetworkActivity(source: source)
                let arrows = layout.networkRateArrows
                let download = layout.networkRateLabel(activity?.receive) + (arrows ? " ↓" : "")
                let upload = layout.networkRateLabel(activity?.send) + (arrows ? " ↑" : "")
                Text(verbatim: download).menuBarText().foregroundStyle(networkTextColor(.download))
                Text(verbatim: arrows ? " " : "  ").menuBarText()
                Text(verbatim: upload).menuBarText().foregroundStyle(networkTextColor(.upload))
            } else {
                let role: NetworkMenuTextRole = display == .upload ? .upload : .download
                Text(verbatim: title).menuBarText().foregroundStyle(networkTextColor(role))
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Network · " + title)
    }

    @ViewBuilder private var memoryStatus: some View {
        let display = layout.memoryDisplay
        switch display {
        case .icon:
            StatusLabel(title: display.value(monitor.sample), name: MenuMetric.memory.rawValue,
                        symbol: MenuMetric.memory.symbol, style: .icon,
                        accessibleTitle: MemoryMenuUsage(monitor.sample)?.spokenValue)
        case .labeledUsage, .labeledUsageBar, .labeledPressure, .labeledPressureBar:
            let usage = MemoryMenuUsage(monitor.sample)
            let pressure = display == .labeledPressure || display == .labeledPressureBar
            let bar = display == .labeledUsageBar || display == .labeledPressureBar
            let value = display.value(monitor.sample)
            let fraction = pressure ? monitor.sample?.memoryPressureFraction : usage?.fraction
            let color = appearance.menuBarGraphs.colors(for: layout.palette).memory
            LabeledMetricStatus(label: pressure ? String(localized: "Pressure") : String(localized: "Memory"),
                                symbol: MenuMetric.memory.symbol, style: .value,
                                reading: bar ? .bar(fraction, color: color) : .value(value),
                                accessibilityValue: pressure ? value : usage?.spokenValue ?? value,
                                accessibilityName: pressure ? String(localized: "Memory pressure") : nil)
        case .usedAndFree:
            let usage = MemoryMenuUsage(monitor.sample)
            StackedMetricStatus(symbol: nil, name: "Memory",
                                top: .init(name: "Used", marker: "U", value: bytes(usage?.used ?? monitor.sample?.memory)),
                                bottom: .init(name: "Available", marker: "A", value: bytes(usage?.remaining)),
                                showMarkers: layout.memoryUsedFreeLabels)
        case .usageHistory, .pressureHistory:
            let pressure = display == .pressureHistory
            MemoryMenuHistoryGraph(samples: monitor.memoryMenuHistory(pressure: pressure),
                                   pressure: pressure, width: layout.memoryHistoryWidth, palette: layout.palette,
                                   theme: appearance.menuBarGraphs, currentReading: display.value(monitor.sample))
        case .pagingHistory:
            TransferMenuGraph(samples: monitor.pagingMenuHistory(), style: .opposed,
                              palette: layout.palette, label: "Paging activity, last minute",
                              value: display.pagingAccessibilityValue(monitor.sample), theme: appearance.menuBarGraphs,
                              showsBackground: layout.graphBackgrounds[.memoryPaging], width: 48)
        case .pagingDots:
            MemoryPagingDots(sample: monitor.sample, palette: layout.palette, theme: appearance.menuBarGraphs,
                             colors: layout.memoryPagingColors,
                             showsBackground: layout.graphBackgrounds[.memoryPagingDots])
        case .paging:
            StatusLabel(title: display.value(monitor.sample), name: "Memory paging",
                        symbol: MenuMetric.memory.symbol, style: .value,
                        accessibleTitle: display.pagingAccessibilityValue(monitor.sample))
        default:
            MemoryMenuGraph(usage: MemoryMenuUsage(monitor.sample), display: display, palette: layout.palette,
                            theme: appearance.menuBarGraphs)
        }
    }

    @ViewBuilder private func pingStatus(style: StatusStyle, display: NetworkDisplay? = nil) -> some View {
        let display = display ?? layout.networkDisplay
        let title = networkTitle(display)
        if display == .pingAndStatus {
            HStack(spacing: 4) {
                internetStatusDot
                if style != .icon {
                    Text(title).menuBarText().foregroundStyle(networkTextColor(.statusPing))
                        .accessibilityLabel("Ping · " + title)
                }
            }
        } else {
            StatusLabel(title: title, name: "Ping", symbol: "timer", style: style,
                        valueColor: networkTextColor(.ping))
        }
    }

    private func batteryStatus(_ battery: BatteryMenuEntry) -> some View {
        let color = appearance.menuBarGraphs.colors(for: layout.palette).memory
        return HStack(spacing: 5) {
            if layout.showMacBattery || !layout.accessoryBatteries.hasMenuItems {
                BatteryMenuStatus(entry: battery, symbol: statusSymbol(.battery), palette: layout.palette,
                                  theme: appearance.menuBarGraphs,
                                  showsGraphBackground: battery.format.graphBackground.map { layout.graphBackgrounds[$0] } ?? true,
                                  lowGraphColor: layout.batteryMenuColors.selection(for: .horizontalLow, fallback: .red))
            }
            AccessoryBatteriesStatus(readings: connections.accessories, selection: layout.accessoryBatteries,
                                    color: color, backgrounds: layout.graphBackgrounds)
        }
    }

    private func combinedText(_ entries: [CombinedMenuBarEntry]) -> some View {
        HStack(spacing: 0) {
            if layout.statusStyle == .iconAndValue {
                Image(systemName: AppBrand.symbol).padding(.trailing, 4)
            }
            if !entries.contains(where: { $0.metric != nil }) {
                Text(AppBrand.displayName).menuBarText()
            }
            ForEach(Array(entries.enumerated()), id: \.element.id) { index, entry in
                switch entry {
                case .metric(let metric):
                    if index > 0 && entries[index - 1].metric != nil { Text(verbatim: "  ·  ").menuBarText() }
                    Group {
                        if metric == .network && layout.networkDisplay == .ping {
                            pingStatus(style: .value)
                        } else if metric == .network && layout.networkDisplay.showsRate {
                            networkRateText(style: .value)
                        } else {
                            Text(metricTitle(metric)).menuBarText()
                        }
                    }
                    .environment(\.menuBarTypography, typography(for: metric))
                case .spacer(_, let width):
                    menuBarSpacer(width)
                }
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("PulseDeck · " + title)
    }

    private func combinedItems(_ entries: [CombinedMenuBarEntry], battery: BatteryMenuEntry?,
                               cpuBars: [CPUMenuBar]?, showMemoryStatus: Bool) -> some View {
        let showNetworkIcon = layout.networkDisplay.usesIndicator
        let metrics = entries.compactMap(\.metric)
        return HStack(spacing: 5) {
            if layout.statusStyle != .value && (metrics.isEmpty || metrics.contains(where: {
                ($0 != .battery || battery == nil)
                    && ($0 != .network || (layout.networkReadouts.items.isEmpty
                        && !layout.networkDisplay.usesInternetStatus && !showNetworkIcon && layout.networkDisplay != .label))
                    && ($0 != .astronomy || !layout.astronomyMoonPhase) && ($0 != .clock || !layout.clockMoonPhase)
                    && ($0 != .gpu || layout.gpuDisplay != .icon)
                    && ($0 != .memory || layout.memoryDisplay != .icon)
                    && ($0 != .cpu || (layout.cpuReadouts.items.isEmpty
                        ? layout.cpuDisplay != .icon
                        : !layout.cpuReadouts.items.contains { $0.display == .icon }))
                    && ($0 != .temperature || layout.temperatureDisplay != .icon)
            })) {
                Image(systemName: "waveform.path").accessibilityHidden(true)
            }
            ForEach(entries) { entry in
                switch entry {
                case .metric(let item):
                    combinedItem(item, battery: battery, cpuBars: cpuBars, showMemoryStatus: showMemoryStatus,
                                 showNetworkIcon: showNetworkIcon)
                        .environment(\.menuBarTypography, typography(for: item))
                case .spacer(_, let width):
                    menuBarSpacer(width)
                }
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel(AppBrand.displayName)
    }

    private func menuBarSpacer(_ width: Int) -> some View {
        Color.clear.frame(width: CGFloat(width), height: 1).accessibilityHidden(true)
    }

    @ViewBuilder private func combinedItem(_ item: MenuMetric, battery: BatteryMenuEntry?, cpuBars: [CPUMenuBar]?,
                                           showMemoryStatus: Bool, showNetworkIcon: Bool) -> some View {
        if item == .battery, let battery {
            batteryStatus(battery)
        } else if item == .network && !layout.networkReadouts.items.isEmpty {
            networkReadoutList(style: layout.statusStyle == .icon ? .icon : .value)
        } else if item == .network && showNetworkIcon {
            networkIndicator()
        } else if item == .network && layout.networkDisplay == .label {
            networkLabel
        } else if item == .network && layout.networkDisplay == .pingAndStatus {
            pingStatus(style: layout.statusStyle)
        } else if item == .astronomy && layout.astronomyMoonPhase {
            MoonMenuStatus(locationProvider: monitor.weatherLocation,
                           style: layout.statusStyle == .value ? .value : .icon)
        } else if item == .weather && weather.hasAttribution {
            weatherStatus(style: layout.statusStyle == .icon ? .icon : .value)
        } else if item == .clock && layout.clockMoonPhase {
            clockStatus(style: layout.statusStyle == .icon ? .icon : .value)
        } else if item == .gpu && layout.gpuDisplay == .icon {
            gpuStatus(style: .icon)
        } else if item == .memory && layout.memoryDisplay == .icon {
            memoryStatus
        } else if item == .cpu && !layout.cpuReadouts.items.isEmpty {
            if layout.statusStyle != .icon {
                cpuReadoutList(style: .value)
            } else if layout.cpuReadouts.items.contains(where: { $0.display == .icon }) {
                cpuReadoutList(style: .icon)
            }
        } else if item == .cpu && layout.cpuDisplay == .icon {
            cpuLabeledStatus(style: .icon)
        } else if item == .temperature && layout.temperatureDisplay == .icon {
            temperatureIcon
        } else if layout.statusStyle != .icon {
            if item == .clock {
                clockStatus(style: .value)
            } else if item == .cpu, let cpuBars {
                cpuStatus(cpuBars)
            } else if item == .cpu && layout.cpuDisplay.usesLabel {
                cpuLabeledStatus(style: .value)
            } else if item == .gpu && layout.gpuDisplay != .utilization {
                gpuStatus(style: .value)
            } else if item == .gpuMemory && layout.graphicsMemoryDisplay != .amount {
                graphicsMemoryStatus(style: .value)
            } else if item == .disk && (layout.diskDisplay == .activity || layout.diskDisplay.activityIndicator != nil) {
                diskStatus
            } else if item == .disk && layout.diskDisplay == .stackedRates {
                diskRateStatus(style: .value)
            } else if item == .disk && layout.diskDisplay.usesCustomCapacityStatus {
                diskCapacityStatus(style: .value)
            } else if item == .network && (layout.networkDisplay == .activity || layout.networkDisplay.activityIndicator != nil) {
                networkStatus()
            } else if item == .network && layout.networkDisplay.usesWiFi {
                wifiStatus(style: .value)
            } else if item == .network && layout.networkDisplay == .stackedRates {
                networkRateStatus(style: .value)
            } else if item == .network && layout.networkDisplay == .ping {
                pingStatus(style: .value)
            } else if item == .network && layout.networkDisplay.showsRate {
                networkRateText(style: .value)
            } else if item == .memory && showMemoryStatus {
                memoryStatus
            } else {
                Text(metricTitle(item)).menuBarText()
            }
        }
    }

    private var internetStatusDot: some View {
        InternetStatusDot(status: internetStatus, appearance: layout.internetStatusAppearance)
    }

    private func wifiStatus(style: StatusStyle, display: NetworkDisplay? = nil) -> some View {
        let display = display ?? layout.networkDisplay
        return HStack(spacing: 4) {
            if style == .iconAndValue {
                Image(systemName: statusSymbol(.network)).accessibilityHidden(true)
            }
            WiFiMenuReadout(display: display, name: networkChecks.identity.wifi,
                            colors: layout.wifiMenuColors)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(networkTitle(display))
    }

    private func networkTitle(_ display: NetworkDisplay) -> String {
        layout.value(.network, sample: monitor.sample, weather: nil,
                     ping: networkChecks.pingReading(for: layout.networkPingTarget),
                     wifiName: networkChecks.identity.wifi, networkRoutes: connections.defaultRoutes,
                     networkReadout: display)
    }

    private func networkReadoutList(style: StatusStyle) -> some View {
        let items = layout.networkReadouts.items.filter { showsNetworkReadout($0.display) }
        let hasSymbol = items.contains { $0.display.usesIndicator || $0.display == .pingAndStatus }
        return HStack(spacing: 5) {
            if items.isEmpty || (style == .icon || style == .iconAndValue) && !hasSymbol {
                Image(systemName: statusSymbol(.network)).accessibilityHidden(true)
            }
            ForEach(items) { item in
                networkReadout(item.display, style: style)
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Network")
    }

    @ViewBuilder private func networkReadout(_ display: NetworkDisplay, style: StatusStyle) -> some View {
        if display.usesIndicator {
            networkIndicator(for: display)
        } else if display == .pingAndStatus || display == .ping && style != .icon {
            pingStatus(style: style == .icon ? .icon : .value, display: display)
        } else if style != .icon {
            switch display {
            case .activity, .activityArrows, .activityDots:
                networkStatus(for: display)
            case .stackedRates:
                networkRateStatus(style: .value)
            case .wifiName, .wifiLabelAndName:
                wifiStatus(style: .value, display: display)
            case .label:
                networkLabel
            default:
                networkRateText(style: .value, display: display)
            }
        }
    }

    private var internetStatus: InternetStatus {
        networkChecks.internetStatus(connections, source: layout.networkActivitySource, interfaces: monitor.sample?.interfaces)
    }

    private var showsNetworkIndicator: Bool {
        layout.showsNetworkIndicator(networkChecks.identity.vpnStatus, internetStatus: internetStatus)
    }

    private func showsNetworkReadout(_ display: NetworkDisplay) -> Bool {
        layout.showsNetworkIndicator(networkChecks.identity.vpnStatus, internetStatus: internetStatus, display: display)
    }

    @ViewBuilder private func networkIndicator(for display: NetworkDisplay? = nil) -> some View {
        let display = display ?? layout.networkDisplay
        if display == .internetStatusDot {
            internetStatusDot
        } else if display == .vpnStatus {
            VPNStatusIcon(status: networkChecks.identity.vpnStatus)
        } else if display == .publicIPCountry {
            if let country = networkChecks.publicIPCountry(for: publicIPDisplay) {
                Text(verbatim: country.flag).menuBarText()
                    .accessibilityLabel(country.name)
                    .help(country.name)
            } else {
                Image(systemName: "globe")
                    .accessibilityLabel("Public IP country unavailable")
                    .help("Public IP country unavailable")
            }
        } else {
            NetworkInterfaceStatusIcon(status: connections.networkInterface)
        }
    }

    private var combinedEntries: [CombinedMenuBarEntry] {
        CombinedMenuBarEntry.ordered(layout.combined).filter {
            $0.metric != .network || showsNetworkIndicator
        }
    }

    private func statusSymbol(_ metric: MenuMetric) -> String {
        if metric == .weather, let conditions = weather.current {
            return conditions.label.symbol
        }
        if metric == .network, connections.connected == false || networkChecks.internetAvailable == false {
            return "exclamationmark.circle"
        }
        guard metric == .battery, let battery = monitor.sample?.menuBattery else { return metric.symbol }
        if battery.charging { return "battery.100percent.bolt" }
        if battery.isChargingOnHold { return "pause.circle" }
        switch battery.percent {
        case ..<0.12: return "battery.0percent"
        case ..<0.37: return "battery.25percent"
        case ..<0.62: return "battery.50percent"
        case ..<0.87: return "battery.75percent"
        default: return "battery.100percent"
        }
    }

    private var title: String {
        if let metric { return metricTitle(metric) }
        guard layout.isCombined else { return metricTitle(layout.primaryMetric) }
        let items = combinedEntries.compactMap(\.metric)
        guard !items.isEmpty else { return AppBrand.displayName }
        return items.map(metricTitle).joined(separator: "  ·  ")
    }

    private func metricTitle(_ metric: MenuMetric) -> String {
        layout.title(metric, sample: monitor.sample, weather: weather.current, today: weather.today,
                     astronomy: astronomy.summary,
                     ping: networkChecks.pingReading(for: layout.networkPingTarget), wifiName: networkChecks.identity.wifi,
                     networkRoutes: connections.defaultRoutes)
    }
}

struct Dashboard: View {
    private var appearance = AppearancePreferences()
    @AppStorage(InternetCheckEndpoint.defaultsKey) private var internetCheckAddress = ""
    private let opensCombined: Bool
    private let onNetworkAddressCopied: () -> Void
    private let onClosePanel: (() -> Void)?
    @ObservedObject var monitor: Monitor
    @ObservedObject var connections: Connections
    @ObservedObject private var weather: WeatherStatus
    @ObservedObject private var astronomy: AstronomyStatus
    @State private var page: Page
    @State private var placesSection: PlacesView.Section
    @State private var sort: ProcessSort = .cpu
    @State private var activityChart = ActivityChart.utilization
    @State private var selectedCore = CPUHistorySelection.core(0)
    @State private var hardwareView = HardwareView.components
    @State private var graphicsMemoryRange = HistoryRange.fifteenMinutes
    @State private var graphicsMemoryDevice = ""
    @AppStorage("PulseDeck.Activity.processGrouping") private var grouping = ProcessGrouping.applications
    @AppStorage("PulseDeck.Activity.processCPUScale") private var cpuScale = ProcessCPUScale.perCore
    @AppStorage(ProcessMemoryDisplay.preferenceKey) private var processMemoryDisplay = ProcessMemoryDisplay.capacity
    @AppStorage(ProcessRankingLimit.cpuKey) private var cpuRankingLimit = ProcessRankingLimit.five
    @AppStorage(ProcessRankingLimit.gpuKey) private var gpuRankingLimit = ProcessRankingLimit.three
    @AppStorage(ProcessRankingLimit.memoryKey) private var memoryRankingLimit = ProcessRankingLimit.five
    @AppStorage(ProcessRankingLimit.diskKey) private var diskRankingLimit = ProcessRankingLimit.five
    @AppStorage(ProcessRankingLimit.networkKey) private var networkRankingLimit = ProcessRankingLimit.five
    @AppStorage(ProcessPowerRankingLimit.preferenceKey) private var cpuPowerRankingLimit = ProcessPowerRankingLimit.five
    @AppStorage(WeatherRefreshInterval.defaultsKey) private var weatherRefreshInterval = WeatherRefreshInterval.standard
    @AppStorage(WeatherProvider.defaultsKey) private var weatherProvider = WeatherProvider.automatic
    @AppStorage(NetworkSamplingMethod.defaultsKey) private var networkSamplingMethod = NetworkSamplingMethod.defaultMethod
    @State private var expandedApplications: Set<String> = []
    @State private var query = ""
    @State private var inspectedProcess: ProcessRow?
    @ObservedObject private var networkChecks: NetworkChecks
    @AppStorage("PulseDeck.History.activityRange") private var activityRange = HistoryRange.fifteenMinutes
    @AppStorage("PulseDeck.History.transferRange") private var transferRange = HistoryRange.fifteenMinutes
    @AppStorage("PulseDeck.History.diskRange") private var diskRange = HistoryRange.fifteenMinutes
    @AppStorage("PulseDeck.History.volumeRange") private var volumeRange = HistoryRange.day
    @AppStorage("PulseDeck.Storage.section") private var storageSection = StorageSection.activity
    @AppStorage("PulseDeck.Storage.volume") private var selectedVolume = ""
    @AppStorage("PulseDeck.Storage.disk") private var selectedDisk = ""
    @AppStorage("PulseDeck.Storage.chart") private var diskChart = DiskChart.throughput
    @AppStorage(DiskActivityPresentation.defaultsKey) private var storedDiskActivityPresentation: String?
    @AppStorage(DiskActivityGraphVisibility.defaultsKey) private var diskActivityGraphVisibility = DiskActivityGraphVisibility()
    @AppStorage("PulseDeck.History.networkRange") private var networkRange = HistoryRange.fifteenMinutes
    @AppStorage(NetworkHistoryChart.defaultsKey) private var networkHistoryChart = NetworkHistoryChart.throughput
    @AppStorage(NetworkBandwidthLayout.defaultsKey) private var networkBandwidthLayout = NetworkBandwidthLayout.centered
    @AppStorage(NetworkPanelRateFormat.defaultsKey) private var networkPanelRateFormat = NetworkPanelRateFormat.adaptiveBytes
    @State private var networkOptionHeld = false
    @State private var networkModifierMonitor: Any?
    @AppStorage(NetworkPanelColors.defaultsKey) private var networkPanelColors = NetworkPanelColors()
    @AppStorage(NetworkInterfaceVisibility.selectionKey) private var selectedInterface = ""
    @AppStorage(NetworkInterfaceVisibility.defaultsKey) private var interfaceVisibility = NetworkInterfaceVisibility()
    @AppStorage(LocalAddressVisibility.defaultsKey) private var localAddressVisibility = LocalAddressVisibility()
    @AppStorage(PublicIPDisplay.defaultsKey) private var publicIPDisplay = PublicIPDisplay.both
    @AppStorage("PulseDeck.History.sensorRange") private var sensorRange = HistoryRange.hour
    @AppStorage("PulseDeck.History.sensorShowsPeaks") private var sensorShowsPeaks = false
    @AppStorage(SensorDetailLevel.defaultsKey) private var sensorDetailLevel = SensorDetailLevel.detailed
    @AppStorage("PulseDeck.History.batteryRange") private var batteryRange = HistoryRange.hour
    @AppStorage("PulseDeck.Power.battery") private var selectedBattery = ""
    @AppStorage("PulseDeck.Power.chart") private var batteryChart = BatteryChart.level
    @State private var selectedSensor = ""
    @State private var sensorCategory: SensorKind?
    @State private var isEditingSensors = false
    @State private var isEditingSensorPins = false
    @State private var isEditingCombined = false
    @State private var isEditingCombinedMenu = false
    @State private var isEditingCombinedAppearance = false
    @State private var isEditingOverview = false
    @State private var isEditingAdditionalReadouts = false
    @State private var isEditingAppearance = false
    @State private var isEditingPanels = false
    @State private var editingPanel = ConfigurablePanel.activity
    @State private var showsWiFiDetails = false
    @State private var isEditingPanelPingHosts = false
    @AppStorage(PanelLayout.defaultsKey) private var panelLayout = PanelLayout()
    @AppStorage(NetworkPanelPingHosts.defaultsKey) private var panelPingHosts = NetworkPanelPingHosts()
    @AppStorage(CombinedDropdownSelection.volumesKey) private var combinedVolumes = CombinedDropdownSelection()
    @AppStorage(CombinedDropdownSelection.sensorsKey) private var combinedSensors = CombinedDropdownSelection()
    @AppStorage(CombinedDropdownSelection.fansKey) private var combinedFans = CombinedDropdownSelection()
    @AppStorage(CombinedDropdownSelection.clocksKey) private var combinedClocks = CombinedDropdownSelection()
    @AppStorage(PlacesPreferences.placesKey) private var storedPlaces = Data()
    @AppStorage(ClockFormat.worldKey) private var worldClockPattern = ""
    @AppStorage(PlacesWeekNumberFormat.preferenceKey) private var weekNumberFormat = PlacesWeekNumberFormat.iso8601
    @AppStorage(WorldClockOrder.defaultsKey) private var worldClockOrder = WorldClockOrder()
    @AppStorage(PanelAppLaunchers.defaultsKey) private var launchers = PanelAppLaunchers()
    @AppStorage(PanelSettingsLaunchers.defaultsKey) private var settingsLaunchers = PanelSettingsLaunchers()
    private var layout = MenuLayout()
    private var combinedLayout = MenuLayout(combinedAppearance: true)

    init(monitor: Monitor, connections: Connections, initialMetric: MenuMetric?, initialSensor: SensorPin.ID? = nil,
         opensCombined: Bool = false, onNetworkAddressCopied: @escaping () -> Void = {},
         onClosePanel: (() -> Void)? = nil) {
        self.monitor = monitor
        self.connections = connections
        self.weather = monitor.weather
        self.astronomy = monitor.astronomy
        self.networkChecks = monitor.networkChecks
        self.opensCombined = opensCombined
        self.onNetworkAddressCopied = onNetworkAddressCopied
        self.onClosePanel = onClosePanel
        _page = State(initialValue: opensCombined ? .combined : initialMetric.map(Page.init(metric:)) ?? .summary)
        _placesSection = State(initialValue: PlacesView.Section(metric: initialMetric))
        _activityChart = State(initialValue: ActivityChart(metric: initialMetric, cpuDisplay: layout.cpuPanelMenuDisplay))
        _hardwareView = State(initialValue: HardwareView(metric: initialMetric))
        if initialMetric == .gpuMemory {
            _graphicsMemoryDevice = State(initialValue: layout.graphicsMemorySource)
        }
        _sensorCategory = State(initialValue: initialSensor == nil ? initialMetric?.sensorKind : nil)
        _selectedSensor = State(initialValue: initialSensor?.name ?? "")
        _sort = State(initialValue: initialMetric == .memory ? .memory : .cpu)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Image(systemName: AppBrand.symbol).foregroundStyle(.mint)
                if opensCombined && page != .combined {
                    Button {
                        page = .combined
                    } label: {
                        Label("Combined", systemImage: "chevron.left").font(.headline)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Back to Combined")
                } else {
                    Text(page == .combined ? LocalizedStringKey("Combined") : LocalizedStringKey(AppBrand.displayName)).font(.headline)
                }
                Spacer()
                if monitor.isPaused {
                    Text("Monitoring paused").foregroundStyle(.secondary)
                } else if let date = monitor.sample?.date {
                    Text(date.formatted(date: .omitted, time: .standard)).monospacedDigit().foregroundStyle(.secondary)
                }
                let action: LocalizedStringKey = monitor.isPaused ? "Resume monitoring" : "Pause monitoring"
                Button {
                    monitor.setPaused(!monitor.isPaused)
                } label: {
                    Label(action, systemImage: monitor.isPaused ? "play.fill" : "pause.fill")
                        .labelStyle(.iconOnly)
                }
                .help(action)
                Button {
                    ImageTextWindow.shared.show()
                } label: {
                    Label("Screenshot and Translation", systemImage: "text.viewfinder").labelStyle(.iconOnly)
                }
                .help("Screenshot and Translation")
                if let onClosePanel {
                    Button(action: onClosePanel) {
                        Label("Close panel", systemImage: "xmark").labelStyle(.iconOnly)
                    }
                    .help("Close panel")
                    .keyboardShortcut("w", modifiers: .command)
                }
            }
            moduleTabs
            if page == .places {
                PlacesView(showsCalendarEvents: true, initialSection: placesSection,
                           weatherLocation: monitor.weatherLocation,
                           keepWeatherLocation: { !monitor.isPaused && monitor.usesCurrentWeatherRule },
                           launchers: launchers, settingsLaunchers: settingsLaunchers)
            } else {
                ScrollView {
                    dashboardContent
                }
                .id(inspectedProcess?.id)
                .frame(maxHeight: .infinity, alignment: .top)
            }
        }
        .padding(16)
        .frame(width: 460, height: 510, alignment: .topLeading)
        .onAppear { updateNetworkModifierMonitor() }
        .onChange(of: page) { newPage in
            if newPage != .activity { inspectedProcess = nil }
            updateNetworkModifierMonitor()
        }
        .onDisappear { stopNetworkModifierMonitor() }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didResignActiveNotification)) { _ in
            networkOptionHeld = false
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            if networkModifierMonitor != nil { networkOptionHeld = NSEvent.modifierFlags.contains(.option) }
        }
    }

    private func updateNetworkModifierMonitor() {
        guard page == .network || page == .combined else {
            stopNetworkModifierMonitor()
            return
        }
        guard networkModifierMonitor == nil else { return }
        networkOptionHeld = NSEvent.modifierFlags.contains(.option)
        networkModifierMonitor = NSEvent.addLocalMonitorForEvents(matching: .flagsChanged) { event in
            networkOptionHeld = event.modifierFlags.contains(.option)
            return event
        }
    }

    private func stopNetworkModifierMonitor() {
        if let networkModifierMonitor {
            NSEvent.removeMonitor(networkModifierMonitor)
            self.networkModifierMonitor = nil
        }
        networkOptionHeld = false
    }

    private var moduleTabs: some View {
        ViewThatFits(in: .horizontal) {
            moduleTabRow(equalWidths: false)
            moduleTabRow(equalWidths: true)
        }
        .frame(maxWidth: .infinity)
        .padding(2)
        .modifier(MenuNavigationSurface())
    }

    private func moduleTabRow(equalWidths: Bool) -> some View {
        HStack(spacing: 2) {
            ForEach(Page.allCases.filter { $0 != .combined }, id: \.self) { option in
                Button {
                    placesSection = .clocks
                    page = option
                } label: {
                    Text(LocalizedStringKey(option.rawValue))
                        .font(.system(size: 12, weight: page == option ? .semibold : .medium))
                        .lineLimit(1)
                        .minimumScaleFactor(0.8)
                        .padding(.horizontal, 3)
                        .fixedSize(horizontal: !equalWidths, vertical: false)
                        .frame(maxWidth: equalWidths ? .infinity : nil)
                        .padding(.vertical, 5)
                        .background(page == option ? Color.primary.opacity(0.12) : Color.clear,
                                    in: RoundedRectangle(cornerRadius: 5))
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help(LocalizedStringKey(option.rawValue))
                .accessibilityAddTraits(page == option ? .isSelected : [])
            }
        }
    }

    private var dashboardContent: some View {
        VStack(alignment: .leading, spacing: 14) {
            if let section = launcherSection {
                if let application = launchers[section] { PanelAppLauncherRow(application: application) }
                if let destination = settingsLaunchers[section] { PanelSettingsLauncherRow(destination: destination) }
            }
            if page == .settings { settings }
            else if page == .tools {
                WorkbenchToolsView(monitor: monitor, openSettings: { page = .settings })
            }
            else if let sample = monitor.sample {
                switch page {
                case .combined: combinedMenu(sample)
                case .summary: overview(sample)
                case .activity:
                    if let inspectedProcess { processDetails(inspectedProcess, in: sample) }
                    else { activity(sample) }
                case .hardware: hardware(sample)
                case .network: network(sample)
                case .power: power(sample)
                case .places, .tools, .settings: EmptyView()
                }
            } else { ProgressView("Sampling this Mac…") }
        }
        .frame(maxWidth: .infinity, alignment: .topLeading)
    }

    private var launcherSection: LauncherSection? {
        switch page {
        case .combined: return .combined
        case .activity: return activityChart == .memory ? .memory : .cpu
        case .hardware:
            switch hardwareView {
            case .components: return nil
            case .storage: return .disks
            case .sensors: return .sensors
            }
        case .network: return .network
        case .power: return .battery
        case .summary, .places, .tools, .settings: return nil
        }
    }

    private func overview(_ sample: Snapshot) -> some View {
        let metrics = MenuMetric.ordered(layout.summary)
        let networkDisplay = layout.networkReadouts.items.first?.display ?? layout.networkDisplay
        return VStack(alignment: .leading, spacing: 6) {
            WorkbenchQuickBar(
                monitor: monitor,
                openPlaces: { page = .places },
                openTools: { page = .tools }
            )
            .padding(.bottom, 4)
            if metrics.isEmpty {
                Text("No overview metrics are selected.").foregroundStyle(.secondary)
                Button("Choose metrics") { page = .settings }
            }
            ForEach(metrics) { metric in
                if metric == .disk {
                    VStack(alignment: .leading, spacing: 4) {
                        HStack {
                            Button { storageSection = .activity; openMetric(.disk) } label: {
                                HStack {
                                    Image(systemName: metric.symbol).frame(width: 22)
                                    Text(LocalizedStringKey(metric.rawValue))
                                    Spacer()
                                    if let volume = sample.volumes.first(where: { $0.id == "/" }) {
                                        let formatted = ByteCountFormatter.string(fromByteCount: volume.free, countStyle: .file)
                                        Text(String(format: String(localized: "%@ free"), formatted)).monospacedDigit()
                                    }
                                    Image(systemName: "chevron.right").font(.caption2)
                                }
                            }.buttonStyle(.plain).help("View disk activity")
                            Divider().frame(height: 16)
                            Button("Manage Space") { SpaceWindow.show(monitor) }.buttonStyle(.borderless)
                        }
                        if let warning = monitor.space.warnings.first { Label(warning, systemImage: "exclamationmark.triangle").font(.caption).foregroundStyle(.orange) }
                    }.padding(.horizontal, 12).padding(.vertical, 9).background(.quaternary, in: RoundedRectangle(cornerRadius: 8))
                } else {
                    Button { openMetric(metric) } label: {
                        HStack {
                            Image(systemName: metric.symbol).frame(width: 22).foregroundStyle(.secondary).accessibilityHidden(true)
                            Text(LocalizedStringKey(metric.rawValue))
                            Spacer()
                            if metric == .network && networkDisplay == .interfaceIcon {
                                Text(connections.networkInterface.label)
                            } else if metric == .network && networkDisplay == .vpnStatus {
                                Text(networkChecks.identity.vpnStatus.rawValue)
                            } else if metric == .network && networkDisplay == .publicIPCountry {
                                let country = layout.showsNetworkIndicator(networkChecks.identity.vpnStatus, display: .publicIPCountry)
                                    ? networkChecks.publicIPCountry(for: publicIPDisplay) : nil
                                Text(country?.name ?? "—")
                            } else {
                                Text(layout.value(metric, sample: sample, weather: weather.current, today: weather.today,
                                                  astronomy: astronomy.summary, ping: networkChecks.pingReading,
                                                  wifiName: networkChecks.identity.wifi,
                                                  networkRoutes: connections.defaultRoutes)).monospacedDigit()
                            }
                            Image(systemName: "chevron.right").font(.caption.weight(.semibold)).foregroundStyle(.tertiary)
                        }
                        .monospacedDigit()
                    }
                    .buttonStyle(OverviewMetricStyle())
                }
            }
            if metrics.contains(.weather) {
                if weather.usesAccuWeather { AccuWeatherAttribution() }
                if weather.usesWillyWeather { WillyWeatherAttribution() }
            }
        }
    }

    private func openMetric(_ metric: MenuMetric) {
        if metric == .gpuMemory {
            graphicsMemoryDevice = layout.graphicsMemorySource
        }
        placesSection = PlacesView.Section(metric: metric)
        page = Page(metric: metric)
        if page == .activity {
            activityChart = ActivityChart(metric: metric, cpuDisplay: layout.cpuPanelMenuDisplay)
            sort = metric == .memory ? .memory : .cpu
        }
        if page == .hardware {
            hardwareView = HardwareView(metric: metric)
            sensorCategory = metric.sensorKind
            selectedSensor = ""
        }
    }

    private func combinedMenu(_ sample: Snapshot) -> some View {
        let sections = CombinedSection.ordered(layout.combinedMenu)
        return LazyVStack(alignment: .leading, spacing: 12) {
            if sections.isEmpty {
                Text("No combined dropdown sections are selected.").foregroundStyle(.secondary)
                Button("Choose sections") {
                    isEditingCombinedMenu = true
                    page = .settings
                }
            }
            ForEach(sections) { section in
                VStack(alignment: .leading, spacing: 8) {
                    let label = Label(LocalizedStringKey(section.title), systemImage: section.symbol).font(.headline)
                    if section == .cpuCores && !panelLayout.isVisible(.activityHistory, in: .activity) {
                        label.accessibilityAddTraits(.isHeader)
                    } else {
                        Button {
                            switch section {
                            case .metric(let metric):
                                openMetric(metric)
                                if metric == .temperature { sensorCategory = nil }
                            case .cpuCores:
                                openCPUCoreHistory()
                            }
                        } label: {
                            HStack {
                                label
                                Spacer()
                                Image(systemName: "chevron.right").foregroundStyle(.secondary)
                            }
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityHint(section == .cpuCores ? "Open CPU core history" : "Open the full \(section.title) panel")
                        .accessibilityAddTraits(.isHeader)
                    }
                    switch section {
                    case .metric(let metric): combinedMetric(metric, sample: sample)
                    case .cpuCores: cpuCoreReadings(sample)
                    }
                }
                .padding(10)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(.quaternary, in: RoundedRectangle(cornerRadius: 8))
            }
        }
    }

    private func openCPUCoreHistory() {
        activityChart = .cores
        sort = .cpu
        page = .activity
    }

    private var worldClocks: [CombinedWorldClock] {
        CombinedWorldClock.clocks(for: PlacesPreferences.places(from: storedPlaces))
    }

    private func combinedSensorChoices(_ metric: MenuMetric, _ readings: [Sensor]) -> [Sensor] {
        var seen: Set<String> = []
        return readings.filter {
            ($0.category == .fan) == (metric == .fan)
                && seen.insert(CombinedDropdownSelection.sensorID($0)).inserted
        }
    }

    private func automaticSensors(_ metric: MenuMetric, _ readings: [Sensor]) -> [Sensor] {
        let visible = layout.sensorVisibility.visible(readings)
        return layout.sensorReading(metric, in: visible).map { [$0] } ?? []
    }

    @ViewBuilder private func combinedMetric(_ metric: MenuMetric, sample: Snapshot) -> some View {
        switch metric {
        case .cpu:
            detail("CPU usage", percent(sample.cpu))
            if let usage = sample.cpuExecution {
                detail("CPU user time", percent(usage.user))
                detail("CPU system time", percent(usage.system))
            }
            detail("Load average", sample.load.map { $0.formatted(.number.precision(.fractionLength(2))) }.joined(separator: "  "))
            if panelLayout.isVisible(.activityHistory, in: .activity) {
                Button("Show load average history", action: openLoadAverageHistory)
            }
            cpuUsageHistory
        case .gpu:
            detail("GPU usage", percent(sample.gpu))
            if let name = monitor.displayGraphics?.name { detail("Active display GPU", name) }
            let displays = sample.graphics.count > 1 && sample.graphics.contains { $0.isPowered == false }
                ? DisplayGraphics.activeRegistryIDs() : nil
            let graphics = Graphics.combinedReadings(sample.graphics, displayDevices: displays)
            if sample.graphics.count > 1 {
                ForEach(Array(graphics.enumerated()), id: \.offset) { _, gpu in
                    detail(verbatim: gpu.sensorDeviceName, percent(gpu.utilization))
                }
            }
            if let frameRate = monitor.windowServerFrameRate {
                detail("WindowServer frame rate", WindowServerFrameRate.text(frameRate) + " FPS")
            }
            utilizationHistory(.gpu, history: .gpu, color: layout.palette.colors.gpu)
        case .gpuMemory:
            let reading = GraphicsMemoryMenu.reading(in: sample.graphics, source: layout.graphicsMemorySource)
            detail(verbatim: reading.graphics?.name ?? "GPU memory", reading.value)
        case .memory:
            memoryDetails(sample)
            utilizationHistory(.memory, history: .memory, color: layout.palette.colors.memory)
        case .disk:
            detail("Read / write", rateLabel(sample.read) + " / " + rateLabel(sample.write))
            let volumes = combinedVolumes.rows(sample.volumes, automatic: layout.volumeVisibility.visible(sample.volumes),
                                               id: \.visibilityID)
            ForEach(volumes) { volume in
                MountedVolumeReading(volume: volume, includeReclaimableSpace: layout.includeReclaimableSpace) {
                    openVolumeHistory(volume)
                }
            }
            if volumes.isEmpty { Text("No selected volumes mounted").foregroundStyle(.secondary) }
            UnmountedVolumeList()
            storageChart(disk: "", chart: .throughput)
        case .network:
            networkRateDetail(receive: sample.download, send: sample.upload)
            if let ping = networkChecks.pingReading, layout.networkDisplays.contains(where: \.usesPing),
               ping.target == NetworkPingTarget(layout.networkPingTarget) {
                detail(verbatim: "Ping " + ping.target.host, ping.label)
            }
            if panelLayout.isVisible(.networkPing, in: .network), !panelPingHosts.hosts.isEmpty {
                NetworkPanelPingRows(hosts: panelPingHosts, checks: networkChecks)
            }
            if networkHistoryChart == .peaks {
                Text("Peak throughput").font(.subheadline.weight(.semibold))
            }
            networkTransferChart(interface: "")
        case .battery:
            EnergyModeRow(control: monitor.energyMode, source: sample.powerSource,
                          lowPower: sample.lowPowerMode, paused: monitor.isPaused)
            if let battery = sample.menuBattery {
                detail(verbatim: battery.displayName, percent(battery.percent))
                detail(LocalizedStringKey(battery.status), battery.minutesRemaining.map { "\($0) min" } ?? "")
            } else {
                Text("No battery or UPS detected").foregroundStyle(.secondary)
            }
        case .temperature, .fan:
            let selection = metric == .fan ? combinedFans : combinedSensors
            let readings = selection.rows(combinedSensorChoices(metric, sample.sensors),
                                          automatic: automaticSensors(metric, sample.sensors),
                                          id: CombinedDropdownSelection.sensorID)
            ForEach(readings.map { ($0, CombinedDropdownSelection.sensorID($0)) }, id: \.1) { reading, _ in
                detail(verbatim: reading.name, reading.category.readingText(reading.value,
                                                                temperatureUnit: layout.sensorTemperatureUnit, decimals: 1))
            }
            if readings.count == 1, let reading = readings.first {
                let fanID = sample.fans?.first { $0.name == reading.name }?.id
                sensorChart(reading.name, kind: reading.category, fanID: fanID)
            }
            if readings.isEmpty {
                Text("No readings available").foregroundStyle(.secondary)
            }
        case .clock:
            let savedClocks = PlacesPreferences.places(from: storedPlaces)
            ClockTimeline(showsSeconds: ClockFormat.showsSeconds(worldClockPattern)) { date in
                let places = worldClockOrder.sorted(savedClocks, at: date)
                let available = CombinedWorldClock.clocks(for: places)
                let clocks = combinedClocks.rows(available, automatic: available, id: \.id)
                if clocks.isEmpty {
                    Text("No world clocks selected").foregroundStyle(.secondary)
                } else {
                    VStack(alignment: .leading, spacing: 6) {
                        ForEach(clocks) { clock in
                            detail(verbatim: clock.name, ClockFormat.text(date, zone: clock.zone, pattern: worldClockPattern,
                                                                         weekNumberFormat: weekNumberFormat),
                                   flag: clock.countryFlag)
                        }
                    }
                }
            }
        case .weather:
            if let current = weather.current {
                let conditions = current.label
                detail(verbatim: conditions.localizedName, layout.weatherTemperatureUnit.text(current.temperature))
                detail("Feels like", layout.weatherTemperatureUnit.text(current.feelsLike))
                if weather.usesAccuWeather { AccuWeatherAttribution() }
                if weather.usesWillyWeather { WillyWeatherAttribution() }
            } else {
                let message: LocalizedStringKey = weatherRefreshInterval == .off
                    ? "Automatic weather updates are off" : "Current weather unavailable"
                Text(message)
                    .foregroundStyle(.secondary)
            }
        case .astronomy:
            detail("Night sky", astronomy.summary ?? "Unavailable")
        }
    }

    @ViewBuilder private func utilizationHistory(_ metric: MenuMetric, history: UtilizationHistoryMetric,
                                                   color: Color) -> some View {
        let series = monitor.utilizationSeries(range: activityRange, metric: history)
        if series.isEmpty {
            Text("No utilization history for this range").foregroundStyle(.secondary)
        } else {
            Chart { averageHistoryMarks(series, name: metric.rawValue, unit: "Used") }
                .historyHover([HistoryHoverSeries(metric.rawValue, series)], format: percent)
                .chartXScale(domain: activityRange.window(endingAt: monitor.historyEnd))
                .chartYScale(domain: 0.0...1.0)
                .chartForegroundStyleScale([metric.rawValue: color])
                .chartLegend(.hidden)
                .chartYAxis { AxisMarks(format: FloatingPointFormatStyle<Double>.Percent.percent) }
                .frame(height: 100)
            legacyPeakLegend(visible: !series.legacyPeaks.isEmpty)
        }
    }

    private func activity(_ s: Snapshot) -> some View {
        let panel: ConfigurablePanel = activityChart == .memory ? .memory : .activity
        let showsHistory = panel == .memory
            ? panelLayout.visible(panel).contains { $0 != .processes }
            : panelLayout.isVisible(.activityHistory, in: panel) || panelLayout.isVisible(.graphics, in: panel)
        return VStack(alignment: .leading, spacing: 14) {
            HStack {
                Picker("Activity chart", selection: $activityChart) {
                    ForEach(ActivityChart.allCases, id: \.self) { Text(LocalizedStringKey($0.rawValue)).tag($0) }
                }
                .pickerStyle(.menu)
                .labelsHidden()
                Spacer()
                if showsHistory { historyPicker($activityRange, helpText: activityHistoryHelp) }
            }
            arrangedSections(panel) { section in
                if panel == .memory { memorySection(section, sample: s) }
                else { activitySection(section, sample: s) }
            }
        }
        .onChange(of: activityChart) { [activityChart] newValue in
            if newValue == .memory { sort = .memory }
            else if activityChart == .memory && sort == .memory { sort = .cpu }
        }
    }

    @ViewBuilder private func activitySection(_ section: PanelSection, sample s: Snapshot) -> some View {
        switch section {
        case .utilization:
            HStack(spacing: 8) {
                tile("CPU", percent(s.cpu))
                tile("Memory", bytes(s.memory))
                tile("GPU", percent(s.gpu))
            }
            if let usage = s.cpuExecution {
                detail("CPU user time", percent(usage.user))
                detail("CPU system time", percent(usage.system))
            }
        case .activityHistory:
            switch activityChart {
            case .utilization:
                historyChart
            case .cpuUsage:
                cpuUsageHistory
            case .cores:
                cpuCoreHistory(s)
            case .loadAverage:
                loadAverageHistory(s)
            case .memory: EmptyView()
            }
        case .processes:
            processRanking(s)
        case .cores:
            cpuCoreDetails(s)
        case .cpuSystemDetails:
            Text("CPU frequency and uptime").font(.headline)
            cpuSystemDetails(s)
        case .graphics:
            graphicsDetails(s, showsProcesses: false)
            utilizationHistory(.gpu, history: .gpu, color: layout.palette.colors.gpu)
        case .gpuProcesses:
            Text("GPU processes").font(.headline)
            let available = s.graphics.filter { $0.processActivity != nil }
            if available.isEmpty {
                Text("Unavailable").foregroundStyle(.secondary)
            }
            ForEach(Array(available.enumerated()), id: \.offset) { _, gpu in
                if available.count > 1 { Text(verbatim: gpu.name).foregroundStyle(.secondary) }
                gpuProcessReadings(gpu, showsHeading: false)
            }
        default: EmptyView()
        }
    }

    @ViewBuilder private func cpuCoreDetails(_ s: Snapshot) -> some View {
        Text(displayedPhysicalCoreCount == nil ? "Logical CPU cores" : "Physical CPU cores").font(.headline)
        cpuCoreReadings(s)
    }

    @ViewBuilder private func cpuSystemDetails(_ s: Snapshot) -> some View {
        if let frequency = s.efficiencyMHz {
            detail("Efficiency cores · active average", frequency.formatted(.number.precision(.fractionLength(0))) + " MHz")
        }
        if let frequency = s.performanceMHz {
            // The PCPU IOReport channel is the Super tier when it exists.
            let type: CPUCoreType = s.coreTypes?.contains(.superCore) == true ? .superCore : .performance
            detail(verbatim: type.label + " · active average", frequency.formatted(.number.precision(.fractionLength(0))) + " MHz")
        }
        ForEach([ThermalDomain.cpuEfficiency, .cpuPerformance, .cpuSuper], id: \.self) { domain in
            if let temperature = s.chipTemperature(domain) {
                detail(verbatim: domain.temperatureName + " · hottest sensor",
                       layout.sensorTemperatureUnit.text(temperature, decimals: 1))
            }
        }
        if let power = chipPowerReading("CPU power", in: s) {
            detail("CPU Power", power)
        }
        detail("Load average", s.load.map { $0.formatted(.number.precision(.fractionLength(2))) }.joined(separator: "  "))
        if let poweredOn = s.poweredOnTime, let sleeping = s.sleepingTime {
            detail("Powered On", uptimeDuration(poweredOn))
            detail("Awake", uptimeDuration(s.uptime))
            detail("Sleeping", uptimeDuration(sleeping))
        } else {
            detail("Uptime", uptimeDuration(s.uptime))
        }
    }

    private func uptimeDuration(_ seconds: TimeInterval) -> String {
        Duration.seconds(seconds.rounded(.down))
            .formatted(.units(allowed: [.days, .hours, .minutes, .seconds], width: .abbreviated, maximumUnitCount: 3))
    }

    private func chipPowerReading(_ sensorName: String, in snapshot: Snapshot) -> String? {
        snapshot.sensors.first { $0.name == sensorName && $0.category == .power }.map {
            SensorKind.power.readingText($0.value, temperatureUnit: layout.sensorTemperatureUnit, decimals: 2)
        }
    }

    @ViewBuilder private func graphicsDetails(_ s: Snapshot, showsProcesses: Bool) -> some View {
        Text("Graphics").font(.headline)
        detail("Active display GPU", monitor.displayGraphics?.name ?? "Unavailable")
        if let frameRate = monitor.windowServerFrameRate {
            detail("WindowServer frame rate", WindowServerFrameRate.text(frameRate) + " FPS")
        }
        let chipPower = chipPowerReading("GPU power", in: s)
        if !s.graphics.isEmpty || s.graphicsMHz != nil || s.chipTemperature(.gpu) != nil || chipPower != nil {
            if let frequency = s.graphicsMHz {
                detail("GPU · active average", frequency.formatted(.number.precision(.fractionLength(0))) + " MHz")
            }
            detail("GPU temperature · hottest sensor",
                   s.chipTemperature(.gpu).map { layout.sensorTemperatureUnit.text($0, decimals: 1) } ?? "Unavailable")
            if let chipPower {
                detail("GPU chip power", chipPower)
            }
            ForEach(Array(s.graphics.enumerated()), id: \.offset) { _, gpu in
                detail(verbatim: gpu.board == nil ? gpu.name : gpu.sensorDeviceName, percent(gpu.utilization))
                detail("Renderer / tiler", percent(gpu.renderer) + " / " + percent(gpu.tiler))
                if let clock = gpu.clocks?.coreMHz {
                    detail("GPU core clock", SensorKind.frequency.readingText(
                        clock, temperatureUnit: layout.sensorTemperatureUnit, decimals: 0))
                }
                if let clock = gpu.clocks?.memoryMHz {
                    detail("GPU memory clock", SensorKind.frequency.readingText(
                        clock, temperatureUnit: layout.sensorTemperatureUnit, decimals: 0))
                }
                if let temperature = gpu.board?.temperature {
                    detail("GPU board temperature", layout.sensorTemperatureUnit.text(temperature, decimals: 1))
                }
                if let power = gpu.board?.power {
                    detail("GPU board power", SensorKind.power.readingText(
                        power, temperatureUnit: layout.sensorTemperatureUnit, decimals: 1))
                }
                if let rpm = gpu.board?.fanRPM {
                    detail("GPU fan speed", SensorKind.fan.readingText(
                        rpm, temperatureUnit: layout.sensorTemperatureUnit, decimals: 0))
                }
                if let fanPercent = gpu.board?.fanPercent {
                    detail("GPU fan duty", percent(fanPercent / 100))
                }
                if gpu.memoryInUse != nil || gpu.memoryAllocated != nil {
                    detail("Memory in use / allocated", bytes(gpu.memoryInUse) + " / " + bytes(gpu.memoryAllocated))
                }
                if let vram = gpu.dedicatedMemory {
                    detail("VRAM used / capacity", bytes(vram.used) + " / " + bytes(vram.capacity))
                    if let free = vram.free { detail("VRAM free", bytes(free)) }
                }
                if showsProcesses { gpuProcessReadings(gpu) }
            }
        } else {
            Text("No graphics readings available").foregroundStyle(.secondary)
        }
        if !monitor.recordedGraphicsNames.isEmpty {
            graphicsMemoryHistory
        }
        let temperatureName = ThermalDomain.gpu.temperatureName
        if (s.chipTemperature(.gpu) != nil || monitor.recordedTemperatureNames.contains(temperatureName)) &&
            !layout.sensorVisibility.hidden.contains(temperatureName) {
            Button("Show GPU temperature history") {
                selectedSensor = temperatureName
                sensorCategory = .temperature
                hardwareView = .sensors
                page = .hardware
            }
        }
    }

    @ViewBuilder private func gpuProcessReadings(_ gpu: Graphics, showsHeading: Bool = true) -> some View {
        if let processes = gpu.processActivity {
            if showsHeading { Text("GPU processes").font(.subheadline.weight(.semibold)) }
            if processes.isEmpty {
                Text("No active GPU processes").foregroundStyle(.secondary)
            }
            ForEach(processes.prefix(gpuRankingLimit.rawValue)) { process in
                detail(verbatim: process.displayName,
                       process.utilization.formatted(.percent.precision(.fractionLength(1))))
                    .help("\(process.displayName) · PID \(process.id)")
            }
        }
    }

    @ViewBuilder private func memorySection(_ section: PanelSection, sample s: Snapshot) -> some View {
        switch section {
        case .memoryUsage:
            Text("Memory usage").font(.subheadline.weight(.semibold))
            detail("Physical capacity", bytes(s.totalMemory))
            detail("Used", bytes(s.memory))
            let usage = MemoryMenuUsage(s)
            detail("Available", bytes(usage?.remaining))
            detail("App memory", bytes(usage?.app))
            detail("Wired", bytes(s.wired))
            detail("Compressed", bytes(s.compressed))
            utilizationHistory(.memory, history: .memory, color: layout.palette.colors.memory)
            memoryHistoryChart([memoryHistorySeries("Compressed", \.compressedMemory)],
                               emptyMessage: "No memory history for this range")
        case .memoryPressure:
            detail("Pressure", s.memoryPressureLabel ?? "Unavailable")
            memoryPressureHistory
        case .memorySwap:
            Text("Swap").font(.subheadline.weight(.semibold))
            detail("Swap used", bytes(s.swap))
            memoryHistoryChart([memoryHistorySeries("Swap used", \.swap)],
                               emptyMessage: "No swap history for this range")
        case .memoryPaging:
            Text("Paging").font(.subheadline.weight(.semibold))
            detail("Page in", rateLabel(s.pageIn))
            detail("Page out", rateLabel(s.pageOut))
            memoryHistoryChart([memoryHistorySeries("Page in", \.pageIn), memoryHistorySeries("Page out", \.pageOut)],
                               paging: true, emptyMessage: "No paging history for this range")
        case .processes:
            processRanking(s)
        default: EmptyView()
        }
    }

    private func processRanking(_ sample: Snapshot) -> some View {
        let search = query.trimmingCharacters(in: .whitespacesAndNewlines)
        let limit = ProcessRankingLimit.activity(sort, searching: !search.isEmpty,
                                                 cpu: cpuRankingLimit, memory: memoryRankingLimit,
                                                 disk: diskRankingLimit)
        let sleepPIDs = Set(sample.sleepAssertionOwners?.flatMap(\.relatedPIDs) ?? [])
        let ranked = RankedProcess.rows(sample.processes, groupApplications: grouping == .applications)
            .filter { $0.matches(search) }.sorted { sort.precedes($0.total, $1.total) }
        let visibleRows = ranked.prefix(limit)
        return VStack(alignment: .leading, spacing: 8) {
            HStack {
                Picker("Group by", selection: $grouping) {
                    ForEach(ProcessGrouping.allCases, id: \.self) { Text(LocalizedStringKey($0.rawValue)).tag($0) }
                }.pickerStyle(.segmented)
                if sort == .cpu {
                    Picker("CPU scale", selection: $cpuScale) {
                        ForEach(ProcessCPUScale.allCases, id: \.self) { Text(LocalizedStringKey($0.rawValue)).tag($0) }
                    }
                    .labelsHidden()
                    .fixedSize()
                    .help("Choose whether 100% represents one logical core or all logical cores.")
                }
            }
            if sort == .memory {
                Picker("Memory display", selection: $processMemoryDisplay) {
                    ForEach(ProcessMemoryDisplay.allCases, id: \.self) { Text(LocalizedStringKey($0.rawValue)).tag($0) }
                }.fixedSize()
            }
            HStack {
                TextField("Find an app, process, or PID", text: $query)
                Picker("Rank by", selection: $sort) {
                    ForEach(ProcessSort.allCases, id: \.self) { Text(LocalizedStringKey($0.rawValue)).tag($0) }
                }.fixedSize()
            }
            if ranked.isEmpty { Text("No matching processes").foregroundStyle(.secondary) }
            ForEach(visibleRows) { row in
                if let application = row.application {
                    DisclosureGroup(isExpanded: Binding(
                        get: { expandedApplications.contains(row.id) },
                        set: { expanded in
                            if expanded { expandedApplications.insert(row.id) }
                            else { expandedApplications.remove(row.id) }
                        }
                    )) {
                        ForEach(row.members.sorted(by: sort.precedes)) { member in
                            processLine(member, sample: sample, showsPID: true,
                                        application: member.application ?? application,
                                        hasSleepAssertion: sleepPIDs.contains(member.id))
                        }
                        .padding(.top, 4)
                    } label: {
                        processLine(row.total, sample: sample, showsPID: false,
                                    application: application,
                                    help: application.path, pausedCount: row.pausedCount,
                                    unresponsiveCount: row.unresponsiveCount,
                                    memberCount: row.members.count,
                                    hasSleepAssertion: row.members.contains { sleepPIDs.contains($0.id) },
                                    partialDiskTotal: DiskProcessActivity.isPartial(row, sort: sort))
                    }
                } else {
                    processLine(row.total, sample: sample, showsPID: true,
                                hasSleepAssertion: sleepPIDs.contains(row.total.id))
                }
                Divider()
            }
            if visibleRows.contains(where: { DiskProcessActivity.isPartial($0, sort: sort) }) {
                Text("* Some processes in this app did not report a rate.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            switch sort {
            case .disk, .diskAutomatic, .diskRead, .diskWrite: systemProcessDiskOptions
            default: EmptyView()
            }
        }
    }

    private var systemProcessDiskOptions: some View {
        DisclosureGroup("System process disk activity") {
            ProcessDiskSettings(client: monitor.processDisk).padding(.top, 6)
        }
    }

    private func processDetails(_ target: ProcessRow, in sample: Snapshot) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Button {
                inspectedProcess = nil
            } label: {
                Label("Back", systemImage: "chevron.left")
            }
            .buttonStyle(.link)
            Text(verbatim: "\(target.name) · PID \(target.id)").font(.headline).textSelection(.enabled)
            if let process = sample.processes.first(where: { $0.isSameProcess(as: target) }) {
                ProcessInspectionFields(process: process, openDirectory: { revealWorkingDirectory(process) })
                if sample.sleepAssertionOwners?.contains(where: { $0.relatedPIDs.contains(process.id) }) == true {
                    Label("Associated with a sleep assertion", systemImage: "moon.zzz").foregroundStyle(.secondary)
                }
                ForEach(ProcessSort.allCases.filter { $0 != .disk && $0 != .diskAutomatic }, id: \.self) { metric in
                    detail(LocalizedStringKey(metric.rawValue), processValue(process, sample: sample, metric: metric))
                }
                if process.read == nil && process.write == nil {
                    systemProcessDiskOptions
                }
            } else {
                Text("No matching processes").foregroundStyle(.secondary)
            }
        }
    }

    private func processLine(_ row: ProcessRow, sample: Snapshot, showsPID: Bool,
                             application: ProcessApplication? = nil,
                             help: String? = nil, pausedCount: Int? = nil, unresponsiveCount: Int? = nil,
                             memberCount: Int = 1,
                             hasSleepAssertion: Bool, partialDiskTotal: Bool = false) -> some View {
        HStack {
            ProcessRankingIcon(application: application ?? row.application)
            ProcessRankingName(name: row.name, help: help ?? "\(row.name) · PID \(row.id)",
                               pausedCount: pausedCount ?? (row.isStopped == true ? 1 : 0),
                               memberCount: memberCount, isGrouped: pausedCount != nil,
                               unresponsiveCount: unresponsiveCount ?? (row.unresponsive ? 1 : 0))
            if showsPID {
                Text(String(row.id)).font(.caption).foregroundStyle(.secondary).monospacedDigit()
                    .accessibilityLabel("PID \(row.id)")
            }
            if hasSleepAssertion {
                Image(systemName: "moon.zzz").font(.caption).foregroundStyle(.secondary)
                    .help("Associated with a sleep assertion")
                    .accessibilityLabel("Associated with a sleep assertion")
            }
            Spacer()
            let value = processValue(row, sample: sample, metric: sort)
            Text((partialDiskTotal ? "* " : "") + value)
                .monospacedDigit()
                .accessibilityLabel(partialDiskTotal ? Text("\(value), partial total") : Text(value))
                .fixedSize(horizontal: sort == .memory && processMemoryDisplay == .capacityAndPercent, vertical: false)
        }
        .contentShape(Rectangle())
        .contextMenu {
            if showsPID {
                Button("Inspect Process") { inspectedProcess = row }
                Button("Open Working Directory") { revealWorkingDirectory(row) }
                Divider()
                Button("Terminate Process…") { confirmTermination(row, force: false) }
                    .disabled(!ProcessInspection.canSignal(row))
                Button("Force Quit Process…") { confirmTermination(row, force: true) }
                    .disabled(!ProcessInspection.canSignal(row))
            }
        }
    }

    private func revealWorkingDirectory(_ process: ProcessRow) {
        guard let directory = ProcessInspection.workingDirectory(process),
              (try? directory.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true,
              NSWorkspace.shared.open(directory) else {
            let alert = NSAlert()
            alert.messageText = String(localized: "The process working directory could not be opened.")
            alert.runModal()
            return
        }
    }

    private func confirmTermination(_ process: ProcessRow, force: Bool) {
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = force ? String(localized: "Force Quit Process?") : String(localized: "Terminate Process?")
        alert.informativeText = "\(process.name) · PID \(process.id)"
        alert.addButton(withTitle: String(localized: "Cancel"))
        let confirm = alert.addButton(withTitle: force ? String(localized: "Force Quit") : String(localized: "Terminate"))
        confirm.hasDestructiveAction = true
        guard alert.runModal() == .alertSecondButtonReturn else { return }
        do {
            try ProcessInspection.terminate(process, force: force)
        } catch {
            NSAlert(error: error).runModal()
        }
    }

    private var activityHistoryHelp: LocalizedStringKey {
        switch activityChart {
        case .utilization, .cpuUsage, .cores: return "Utilization shows sample averages for each interval."
        case .memory: return "Memory pressure uses sample averages. Compressed memory and swap use peaks."
        case .loadAverage: return "Each curve tracks the system load average for its labeled window. Each chart interval shows the average of its recorded samples."
        }
    }

    private func openLoadAverageHistory() {
        activityChart = .loadAverage
        sort = .cpu
        page = .activity
    }

    @ViewBuilder private func loadAverageHistory(_ sample: Snapshot) -> some View {
        let windows = LoadAverageWindow.allCases
        let readings = windows.map { monitor.loadAverageSeries(range: activityRange, window: $0) }
        let palette = layout.palette.colors
        let colors = [palette.cpu, palette.memory, palette.gpu]
        HStack(spacing: 8) {
            ForEach(windows, id: \.self) { window in
                tile(LocalizedStringKey(window.label), window.reading(sample.load).map { LoadAverageWindow.text($0) } ?? "—")
            }
        }
        if readings.allSatisfy(\.isEmpty) {
            Text("No load average history for this range").foregroundStyle(.secondary)
        } else {
            Chart {
                ForEach(windows.indices, id: \.self) { index in
                    averageHistoryMarks(readings[index], name: windows[index].label, unit: "Load average",
                                        peakColor: colors[index])
                }
            }
            .historyHover(windows.indices.map { HistoryHoverSeries(windows[$0].label, readings[$0]) }) {
                LoadAverageWindow.text($0)
            }
            .chartXScale(domain: activityRange.window(endingAt: monitor.historyEnd), range: .plotDimension(padding: 4))
            .chartYScale(domain: .automatic(includesZero: true))
            .chartForegroundStyleScale(domain: windows.map(\.label), range: colors)
            .accessibilityLabel("Load average history")
            .frame(height: 112)
            legacyPeakLegend(visible: readings.contains { !$0.legacyPeaks.isEmpty })
        }
    }

    @ViewBuilder private var historyChart: some View {
        let palette = layout.palette.colors
        let cpu = monitor.utilizationSeries(range: activityRange, metric: .cpu)
        let memory = monitor.utilizationSeries(range: activityRange, metric: .memory)
        let gpu = monitor.utilizationSeries(range: activityRange, metric: .gpu)
        Chart {
            averageHistoryMarks(cpu, name: "CPU", unit: "Used", peakColor: palette.cpu)
            averageHistoryMarks(memory, name: "Memory", unit: "Used", peakColor: palette.memory)
            averageHistoryMarks(gpu, name: "GPU", unit: "Used", peakColor: palette.gpu)
        }
        .historyHover([HistoryHoverSeries("CPU", cpu), HistoryHoverSeries("Memory", memory),
                       HistoryHoverSeries("GPU", gpu)], format: percent)
        .chartXScale(domain: activityRange.window(endingAt: monitor.historyEnd))
        .chartForegroundStyleScale(["CPU": palette.cpu, "Memory": palette.memory, "GPU": palette.gpu])
        .chartYScale(domain: 0...1)
        .chartYAxis { AxisMarks(format: FloatingPointFormatStyle<Double>.Percent.percent) }
        .frame(height: 112)
        legacyPeakLegend(visible: [cpu, memory, gpu].contains { !$0.legacyPeaks.isEmpty })
    }

    @ViewBuilder private var cpuUsageHistory: some View {
        let user = monitor.utilizationSeries(range: activityRange, metric: .cpuUser)
        let system = monitor.utilizationSeries(range: activityRange, metric: .cpuSystem)
        let palette = layout.palette.colors
        if user.isEmpty || system.isEmpty {
            utilizationHistory(.cpu, history: .cpu, color: palette.cpu)
        } else {
            CPUExecutionHistoryChart(user: user, system: system,
                                     userColor: layout.cpuPanelColors.selection(for: .user, fallback: palette.cpu),
                                     systemColor: layout.cpuPanelColors.selection(for: .system, fallback: palette.memory),
                                     window: activityRange.window(endingAt: monitor.historyEnd))
            legacyPeakLegend(visible: !user.legacyPeaks.isEmpty || !system.legacyPeaks.isEmpty)
        }
    }

    @ViewBuilder
    private func cpuCoreHistory(_ sample: Snapshot) -> some View {
        let count = max(sample.cores.count, monitor.recordedCoreCount)
        let groups = CPUCoreType.allCases.filter { sample.coreTypes?.contains($0) == true }
        let cores = displayedPhysicalCoreCount.map { (0..<$0).map(CPUHistorySelection.physicalCore) }
            ?? (0..<count).map(CPUHistorySelection.core)
        let selections = groups.map(CPUHistorySelection.group) + cores
        if let first = selections.first {
            let selection = selections.contains(selectedCore) ? selectedCore : first
            let name = selection.label(in: sample)
            let series = monitor.coreSeries(range: activityRange, selection: selection)
            let color = layout.cpuPanelColors.coreColor(for: selection.coreType(in: sample),
                                                      coreColors: layout.cpuPanelCoreColors)
            Picker("CPU cores", selection: Binding(get: { selection }, set: { selectedCore = $0 })) {
                ForEach(selections, id: \.self) { option in
                    Text(option.label(in: sample)).tag(option)
                }
            }
            detail(verbatim: name + " · Current usage", percent(selection.currentUsage(in: sample)))
            if series.isEmpty {
                Text("No readings in the selected range").foregroundStyle(.secondary)
            } else {
                Chart { averageHistoryMarks(series, name: name, unit: "Utilization", peakColor: color ?? .secondary) }
                    .historyHover([HistoryHoverSeries(name, series)], format: percent)
                    .chartXScale(domain: activityRange.window(endingAt: monitor.historyEnd))
                    .chartForegroundStyleScale([name: color ?? layout.palette.colors.cpu])
                    .chartYScale(domain: 0.0...1.0)
                    .chartYAxis { AxisMarks(format: FloatingPointFormatStyle<Double>.Percent.percent) }
                    .chartLegend(.hidden)
                    .frame(height: 112)
                legacyPeakLegend(visible: !series.legacyPeaks.isEmpty)
            }
        } else {
            Text("No logical core readings available").foregroundStyle(.secondary)
        }
    }

    @ViewBuilder
    private func memoryDetails(_ s: Snapshot) -> some View {
        detail("Physical capacity", bytes(s.totalMemory))
        detail("Wired", bytes(s.wired))
        detail("Compressed", bytes(s.compressed))
        detail("Swap used", bytes(s.swap))
        detail("Pressure", s.memoryPressureLabel ?? "Unavailable")
    }

    @ViewBuilder
    private var memoryPressureHistory: some View {
        let series = monitor.memoryPressureSeries(range: activityRange)
        Text("Memory pressure history").font(.subheadline.weight(.semibold))
        if series.isEmpty {
            Text("No memory pressure history for this range").foregroundStyle(.secondary)
        } else {
            Chart { averageHistoryMarks(series, name: "Memory pressure", unit: "Pressure") }
                .historyHover([HistoryHoverSeries("Memory pressure", series)], format: percent)
                .chartXScale(domain: activityRange.window(endingAt: monitor.historyEnd), range: .plotDimension(padding: 6))
                .chartYScale(domain: 0.0...1.0)
                .chartYAxis { AxisMarks(format: FloatingPointFormatStyle<Double>.Percent.percent, values: [0.0, 0.5, 1.0]) }
                .chartForegroundStyleScale(["Memory pressure": layout.palette.colors.memory])
                .chartLegend(.hidden)
                .frame(height: 112)
            legacyPeakLegend(visible: !series.legacyPeaks.isEmpty)
        }
    }

    @ChartContentBuilder
    private func averageHistoryMarks(_ series: AveragedHistorySeries, name: String, unit: String,
                                     peakColor: Color = .secondary,
                                     peakValue: @escaping (Double?) -> String = percent) -> some ChartContent {
        historyLine(series.averages, name: name, unit: unit)
        archivedHistoryMarks(series.legacyPeaks, name: name, unit: unit, color: peakColor, format: peakValue)
    }

    @ChartContentBuilder
    private func archivedHistoryMarks(_ peaks: [HistoryMark], name: String, unit: String, color: Color,
                                      format: @escaping (Double?) -> String,
                                      position: @escaping (Double) -> Double = { $0 }) -> some ChartContent {
        ForEach(peaks) { peak in
            PointMark(x: .value("Time", peak.date), y: .value(unit, position(peak.value)))
                .foregroundStyle(color)
                .symbol(.diamond)
                .accessibilityLabel("\(name) archived peak")
                .accessibilityValue(format(peak.value))
        }
    }

    @ViewBuilder private func legacyPeakLegend(visible: Bool) -> some View {
        if visible {
            Label("Diamonds mark peaks from earlier versions", systemImage: "diamond.fill")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }

    private func memoryHistorySeries(_ name: String, _ field: KeyPath<HistoryPoint, Double?>) -> HistoryHoverSeries {
        HistoryHoverSeries(name, monitor.historicalSeries(range: activityRange, value: field))
    }

    @ViewBuilder
    private func memoryHistoryChart(_ series: [HistoryHoverSeries], paging: Bool = false,
                                    emptyMessage: LocalizedStringKey) -> some View {
        let unit = paging ? "Bytes per second" : "Bytes"
        let palette = layout.palette.colors
        let colors = Array([palette.memory, palette.gpu].prefix(series.count))
        if series.allSatisfy({ $0.marks.isEmpty }) {
            Text(emptyMessage).foregroundStyle(.secondary)
        } else {
            let peak = series.compactMap { $0.marks.lazy.map(\.value).max() }.max() ?? 0
            Chart {
                ForEach(series, id: \.name) { item in
                    historyLine(item.marks, name: item.name, unit: unit)
                }
            }
            .historyHover(series) { value in
                paging ? rateLabel(value) : historyCapacity(value)
            }
            .chartXScale(domain: activityRange.window(endingAt: monitor.historyEnd), range: .plotDimension(padding: 6))
            .chartYScale(domain: 0.0...max(2, peak * 1.1))
            .chartForegroundStyleScale(domain: series.map(\.name), range: colors)
            .chartYAxis {
                AxisMarks { axis in
                    AxisGridLine()
                    if let value = axis.as(Double.self), value >= 0 {
                        AxisValueLabel { Text(paging ? rateLabel(value) : historyCapacity(value)) }
                    }
                }
            }
            .frame(height: 112)
        }
    }

    private func historyPicker(_ range: Binding<HistoryRange>, showsPeaks: Bool = true, helpText: LocalizedStringKey? = nil) -> some View {
        Picker("History range", selection: range) {
            ForEach(HistoryRange.allCases) { Text($0.title).tag($0) }
        }
        .labelsHidden()
        .fixedSize()
        .help(helpText ?? (showsPeaks ? "Longer ranges show peak values over each plotted interval." :
              "Longer ranges show the most recent value in each plotted interval."))
    }

    @ChartContentBuilder
    private func historyLine(_ marks: [HistoryMark], name: String, unit: String,
                             stroke: StrokeStyle = StrokeStyle(lineWidth: 2),
                             position: @escaping (Double) -> Double = { $0 },
                             valueLabel: @escaping (Double) -> String = { $0.formatted() }) -> some ChartContent {
        ForEach(marks.indices, id: \.self) { index in
            let mark = marks[index]
            let startsSegment = index == 0 || marks[index - 1].segment != mark.segment
            let endsSegment = index == marks.count - 1 || marks[index + 1].segment != mark.segment
            if startsSegment && endsSegment {
                PointMark(x: .value("Time", mark.date), y: .value(unit, position(mark.value)))
                    .foregroundStyle(by: .value("Metric", name))
                    .accessibilityValue(valueLabel(mark.value))
            } else {
                LineMark(x: .value("Time", mark.date), y: .value(unit, position(mark.value)),
                         series: .value("Segment", "\(name)-\(mark.segment)"))
                    .foregroundStyle(by: .value("Metric", name))
                    .accessibilityValue(valueLabel(mark.value))
                    .lineStyle(stroke)
            }
        }
    }

    private func hardware(_ s: Snapshot) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            Picker("Hardware view", selection: $hardwareView) {
                ForEach(HardwareView.allCases, id: \.self) { Text(LocalizedStringKey($0.rawValue)).tag($0) }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            switch hardwareView {
            case .components: hardwareComponents(s)
            case .storage: storage(s)
            case .sensors: sensors(s.sensors, fans: s.fans)
            }
        }
    }

    private var displayedPhysicalCoreCount: Int? {
        layout.combineHyperThreads ? IntelSMT.current?.physicalCount : nil
    }

    @ViewBuilder private func cpuCoreReadings(_ sample: Snapshot) -> some View {
        let cores = displayedPhysicalCoreCount.map { (0..<$0).map(CPUHistorySelection.physicalCore) }
            ?? sample.cores.indices.map(CPUHistorySelection.core)
        if cores.isEmpty {
            Text("CPU core readings unavailable").foregroundStyle(.secondary)
        } else {
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 92))]) {
                ForEach(cores, id: \.self) { core in
                    let name = core.label(in: sample)
                    let value = core.currentUsage(in: sample)
                    let color = layout.cpuPanelColors.coreColor(for: core.coreType(in: sample),
                                                              coreColors: layout.cpuPanelCoreColors)
                    VStack(alignment: .leading) {
                        Text(name + " · " + percent(value)).font(.caption).monospacedDigit()
                        if let value {
                            if let color {
                                ProgressView(value: value)
                                    .progressViewStyle(CPUCoreUsageProgressStyle(color: color))
                                    .accessibilityLabel(name)
                                    .accessibilityValue(percent(value))
                            } else {
                                ProgressView(value: value).tint(.mint).accessibilityLabel(name)
                            }
                        }
                    }
                }
            }
        }
        ForEach(CPUCoreType.allCases, id: \.self) { type in
            if let usage = sample.coreGroupUsage?[type.rawValue] {
                detail(verbatim: type.label + " · Usage", percent(usage))
            }
        }
    }

    private func hardwareComponents(_ s: Snapshot) -> some View {
        arrangedSections(.components) { section in
            switch section {
            case .cores:
                cpuCoreDetails(s)
                if panelLayout.isVisible(.activityHistory, in: .activity) {
                    Button("Show CPU core history", action: openCPUCoreHistory)
                }
                cpuSystemDetails(s)
            case .graphics:
                graphicsDetails(s, showsProcesses: true)
            case .memory:
                Text("Memory").font(.headline)
                memoryDetails(s)
            case .throughput:
                HStack {
                    Text("Throughput history").font(.subheadline.weight(.semibold))
                    Spacer()
                    historyPicker($transferRange, helpText: "Each interval shows the average transfer rate.")
                }
                transferChart
            default: EmptyView()
            }
        }
    }

    private func storage(_ sample: Snapshot) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            SpaceLink(model: monitor.space) { SpaceWindow.show(monitor) }
            Picker("Storage view", selection: $storageSection) {
                ForEach(StorageSection.allCases, id: \.self) { Text(LocalizedStringKey($0.rawValue)).tag($0) }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            switch storageSection {
            case .activity: storageActivity(sample)
            case .capacity: storageCapacity(sample)
            }
        }
    }

    private func openVolumeHistory(_ volume: Volume) {
        selectedVolume = volume.visibilityID
        storageSection = .capacity
        hardwareView = .storage
        page = .hardware
    }

    private func storageActivity(_ sample: Snapshot) -> some View {
        let firstVolumeSection = panelLayout.visible(.storage).first { $0.volumeCategory != nil }
        return arrangedSections(.storage) { section in
            switch section {
            case .diskActivity:
                physicalDiskActivity(sample)
            case .diskProcesses:
                VStack(alignment: .leading, spacing: 8) {
                    DiskProcessActivity(processes: sample.processes, limit: diskRankingLimit.rawValue,
                                        openRanking: panelLayout.isVisible(.processes, in: .activity)
                                            ? openDiskProcessRanking : nil)
                    systemProcessDiskOptions
                }
            case .mountedVolumes, .removableVolumes, .networkVolumes:
                MountedVolumeList(volumes: sample.volumes, visibility: layout.$volumeVisibility,
                                  includeReclaimableSpace: layout.$includeReclaimableSpace, onHistory: openVolumeHistory,
                                  category: section.volumeCategory, showsOptions: section == firstVolumeSection)
            case .driveHealth:
                DriveHealthView(enabled: monitor.smartMonitoringEnabled, drives: connections.drives,
                                temperatureUnit: layout.sensorTemperatureUnit)
            default:
                EmptyView()
            }
        }
    }

    private func physicalDiskActivity(_ sample: Snapshot) -> some View {
        let disks = sample.disks ?? []
        let presentation = Binding(
            get: {
                storedDiskActivityPresentation.flatMap(DiskActivityPresentation.init(rawValue:))
                    ?? (selectedDisk.isEmpty ? .combined : .separate)
            },
            set: { storedDiskActivityPresentation = $0.rawValue }
        )
        return VStack(alignment: .leading, spacing: 10) {
            HStack {
                Picker("Disk activity view", selection: presentation) {
                    Text("Combined activity").tag(DiskActivityPresentation.combined)
                    Text("Separate disks").tag(DiskActivityPresentation.separate)
                }
                historyPicker($diskRange, helpText: diskChart == .peaks
                    ? "Each interval shows the highest sampled read and write rates."
                    : "Each interval shows the average transfer rate.")
            }
            Picker("Disk chart", selection: $diskChart) {
                ForEach(DiskChart.allCases, id: \.self) { Text(LocalizedStringKey($0.rawValue)).tag($0) }
            }
            .pickerStyle(.segmented)
            .labelsHidden()

            if presentation.wrappedValue == .combined {
                if disks.isEmpty {
                    Text("No physical disk counters available").foregroundStyle(.secondary)
                }
                diskActivityDetails(sample.diskActivity, source: "")
            } else {
                diskSourcePicker("Physical disk", selection: $selectedDisk)
                if selectedDisk.isEmpty {
                    if disks.isEmpty {
                        Text("No physical disk counters available").foregroundStyle(.secondary)
                    }
                    ForEach(disks) { disk in
                        VStack(alignment: .leading, spacing: 6) {
                            Text(disk.label).font(.subheadline.weight(.semibold))
                            diskActivityDetails(disk.activity, source: disk.id)
                        }
                    }
                } else {
                    let disk = disks.first { $0.id == selectedDisk }
                    if disk == nil {
                        Text("Disk disconnected").foregroundStyle(.secondary)
                    }
                    diskActivityDetails(disk?.activity, source: selectedDisk)
                }
            }
        }
    }

    @ViewBuilder
    private func diskActivityDetails(_ activity: DiskActivity?, source: String) -> some View {
        detail("Read / write", rateLabel(activity?.read) + " / " + rateLabel(activity?.write))
        detail("Read / write operations", operationRate(activity?.readOperations) + " / " +
               operationRate(activity?.writeOperations))
        let showsGraph = diskActivityGraphVisibility.showsGraph(for: source)
        if !source.isEmpty {
            Button(showsGraph ? LocalizedStringKey("Hide disk activity graph") : LocalizedStringKey("Show disk activity graph")) {
                diskActivityGraphVisibility.toggleGraph(for: source)
            }
            .controlSize(.small)
        }
        if showsGraph {
            storageChart(disk: source, chart: diskChart)
        }
    }

    private func openDiskProcessRanking(_ diskGrouping: ProcessGrouping, _ diskSort: ProcessSort) {
        activityChart = .utilization
        grouping = diskGrouping
        sort = diskSort
        query = ""
        page = .activity
    }

    @ViewBuilder
    private func storageCapacity(_ sample: Snapshot) -> some View {
        let mounted = layout.volumeVisibility.visible(sample.volumes)
        let currentVolumes = Dictionary(mounted.map { ($0.visibilityID, $0) }, uniquingKeysWith: { first, _ in first })
        let names = monitor.recordedVolumeNames
            .merging(currentVolumes.mapValues(\.name), uniquingKeysWith: { _, current in current })
            .filter { !layout.volumeVisibility.hidden.contains($0.key) }
        let options = names.keys.sorted {
            let comparison = names[$0, default: $0].localizedStandardCompare(names[$1, default: $1])
            return comparison == .orderedSame ? $0 < $1 : comparison == .orderedAscending
        }
        if options.isEmpty {
            Text("No visible volumes with capacity readings").foregroundStyle(.secondary)
        } else {
            let id = names[selectedVolume] != nil ? selectedVolume
                : options.first { currentVolumes[$0] != nil } ?? options[0]
            let includesReclaimable = layout.includeReclaimableSpace
            HStack {
                Picker("Volume", selection: Binding(get: { id }, set: { selectedVolume = $0 })) {
                    ForEach(options, id: \.self) { option in
                        let name = names[option, default: option]
                        let disambiguator = currentVolumes[option]?.id ?? String(option.suffix(12))
                        Text(names.values.filter { $0 == name }.count > 1 ? "\(name) · \(disambiguator)" : name)
                            .tag(option)
                    }
                }
                historyPicker($volumeRange, helpText: "Each interval shows the average recorded capacity.")
            }
            if let volume = currentVolumes[id] {
                VolumeCapacityBreakdown(volume: volume, includeReclaimableSpace: includesReclaimable) {
                    layout.volumeVisibility.hidden.insert(volume.visibilityID)
                }
                .id(volume.visibilityID)
            } else {
                Text("Volume not mounted").foregroundStyle(.secondary)
            }
            Toggle("Include reclaimable space in available capacity", isOn: layout.$includeReclaimableSpace)
                .help("Use the volume’s available capacity estimate for important files when macOS provides it.")
            volumeCapacityChart(id: id, includesReclaimable: includesReclaimable)
        }
    }

    @ViewBuilder
    private func volumeCapacityChart(id: String, includesReclaimable: Bool) -> some View {
        let used = monitor.volumeCapacitySeries(range: volumeRange, volumeID: id,
                                                metric: includesReclaimable ? .usedWithReclaimable : .used)
        let free = monitor.volumeCapacitySeries(range: volumeRange, volumeID: id,
                                                metric: includesReclaimable ? .freeWithReclaimable : .free)
        if used.isEmpty && free.isEmpty {
            Text("No volume capacity history for this range").foregroundStyle(.secondary)
        } else {
            Chart {
                historyLine(used, name: "Used", unit: "Bytes")
                historyLine(free, name: "Available", unit: "Bytes")
            }
            .historyHover([HistoryHoverSeries("Used", used), HistoryHoverSeries("Available", free)], format: historyCapacity)
            .chartXScale(domain: volumeRange.window(endingAt: monitor.historyEnd), range: .plotDimension(padding: 18))
            .chartForegroundStyleScale(["Used": layout.palette.colors.gpu, "Available": layout.palette.colors.memory])
            .chartXAxis {
                AxisMarks(values: .automatic(desiredCount: 4)) {
                    AxisGridLine()
                    AxisValueLabel(anchor: .top, collisionResolution: .greedy)
                }
            }
            .chartYAxis {
                AxisMarks { axis in
                    AxisGridLine()
                    if let value = axis.as(Double.self), value >= 0, value < Double(UInt64.max) {
                        AxisValueLabel { Text(historyCapacity(value)) }
                    }
                }
            }
            .frame(height: 110)
        }
    }

    @ViewBuilder
    private var graphicsMemoryHistory: some View {
        let names = monitor.recordedGraphicsNames
        let devices = GraphicsMemoryMenu.orderedDevices(names)
        let device = names[graphicsMemoryDevice] != nil ? graphicsMemoryDevice : devices.first ?? ""
        let inUse = monitor.graphicsMemorySeries(range: graphicsMemoryRange, device: device, value: \.inUse)
        let allocated = monitor.graphicsMemorySeries(range: graphicsMemoryRange, device: device, value: \.allocated)
        let dedicatedUsed = monitor.graphicsMemorySeries(range: graphicsMemoryRange, device: device, value: \.dedicatedUsed)
        let dedicatedCapacity = monitor.graphicsMemorySeries(range: graphicsMemoryRange, device: device,
                                                             value: \.dedicatedCapacity)
        let palette = layout.palette.colors
        let metrics: [(name: String, marks: [HistoryMark], color: Color, dashed: Bool)] = [
            ("In use", inUse, palette.gpu, false),
            ("Allocated", allocated, palette.memory, true),
            ("VRAM used", dedicatedUsed, palette.cpu, false),
            ("VRAM capacity", dedicatedCapacity, Color.indigo, true)
        ].filter { !$0.1.isEmpty }
        Divider()
        HStack {
            Text("GPU memory history").font(.subheadline.weight(.semibold))
            Spacer()
            historyPicker($graphicsMemoryRange)
        }
        if devices.count > 1 {
            let choice = Binding(get: { device }, set: { graphicsMemoryDevice = $0 })
            Picker("Graphics device", selection: choice) {
                ForEach(Array(devices.enumerated()), id: \.element) { index, id in
                    let name = names[id, default: id]
                    let duplicate = names.values.filter { $0 == name }.count > 1
                    Text(duplicate ? "\(name) · \(index + 1)" : name).tag(id)
                }
            }
        }
        if metrics.isEmpty {
            Text("No GPU memory history for this range").foregroundStyle(.secondary)
        } else {
            Chart(metrics, id: \.name) { metric in
                historyLine(metric.marks, name: metric.name, unit: "Bytes",
                            stroke: StrokeStyle(lineWidth: 2, dash: metric.dashed ? [4, 2] : []))
            }
            .historyHover(metrics.map { HistoryHoverSeries($0.name, $0.marks) }, format: historyCapacity)
            .chartXScale(domain: graphicsMemoryRange.window(endingAt: monitor.historyEnd),
                         range: .plotDimension(startPadding: 24, endPadding: 24))
            .chartForegroundStyleScale(domain: metrics.map(\.name), range: metrics.map(\.color))
            .chartXAxis {
                AxisMarks(values: .automatic(desiredCount: 4)) {
                    AxisGridLine()
                    AxisValueLabel(anchor: .top, collisionResolution: .greedy)
                }
            }
            .chartYAxis {
                AxisMarks { axis in
                    AxisGridLine()
                    if let value = axis.as(Double.self), value >= 0, value < Double(UInt64.max) {
                        AxisValueLabel { Text(historyCapacity(value)) }
                    }
                }
            }
            .frame(height: 110)
        }
    }

    @ViewBuilder
    private func storageChart(disk: String, chart: DiskChart) -> some View {
        let reads = storageHistory("Read", disk: disk, chart: chart, direction: chart == .operations ? .readOperations : .read)
        let writes = storageHistory("Write", disk: disk, chart: chart, direction: chart == .operations ? .writeOperations : .write)
        let unit = chart == .operations ? "Operations per second" : "Bytes per second"
        let format = chart == .operations ? operationRate : rateLabel
        let palette = layout.palette.colors
        if [reads, writes].allSatisfy({ $0.marks.isEmpty && $0.archivedPeaks.isEmpty }) {
            Text("No disk activity history for this range").foregroundStyle(.secondary)
        } else {
            Chart {
                historyLine(reads.marks, name: reads.name, unit: unit)
                historyLine(writes.marks, name: writes.name, unit: unit)
                archivedHistoryMarks(reads.archivedPeaks, name: reads.name, unit: unit, color: palette.memory, format: format)
                archivedHistoryMarks(writes.archivedPeaks, name: writes.name, unit: unit, color: palette.gpu, format: format)
            }
            .historyHover([reads, writes], format: format)
            .chartXScale(domain: diskRange.window(endingAt: monitor.historyEnd))
            .chartForegroundStyleScale(["Read": palette.memory, "Write": palette.gpu])
            .chartYAxis {
                AxisMarks { axis in
                    AxisGridLine()
                    if let value = axis.as(Double.self), value >= 0 {
                        AxisValueLabel { Text(format(value)) }
                    }
                }
            }
            .frame(height: 110)
            legacyPeakLegend(visible: !reads.archivedPeaks.isEmpty || !writes.archivedPeaks.isEmpty)
        }
    }

    private func storageHistory(_ name: String, disk: String, chart: DiskChart,
                                direction: TransferHistoryMetric.Disk) -> HistoryHoverSeries {
        if chart == .peaks {
            return HistoryHoverSeries(name, monitor.diskPeakSeries(range: diskRange, source: disk, direction: direction))
        }
        return HistoryHoverSeries(name, monitor.transferSeries(range: diskRange, metric: .disk(disk, direction)))
    }

    private func sensors(_ readings: [Sensor], fans: [FanReading]?) -> some View {
        let visible = layout.sensorVisibility.visible(readings)
        let includedNames = Set(layout.sensorPins.items.map(\.id.name) + [
            selectedSensor, layout.temperatureSensor, layout.fanSensor
        ])
        let filtered = sensorDetailLevel.readings(visible, including: includedNames)
            .filter { sensorCategory == nil || $0.category == sensorCategory }
        let listed = sensorCategory == .fan
            ? filtered.filter { GraphicsBoardReadings.sensorKind(named: $0.name) == .fan }
            : filtered
        let grouped = Dictionary(grouping: listed, by: \.category)
        let historicalTemperatures = sensorCategory == nil || sensorCategory == .temperature
            ? sensorDetailLevel.historicalTemperatures(monitor.recordedTemperatureNames, visible: visible,
                                                       including: includedNames, hidden: layout.sensorVisibility.hidden)
            : []
        let historicalFrequencies = sensorCategory == nil || sensorCategory == .frequency
            ? monitor.recordedFrequencyNames.subtracting(visible.filter { $0.category == .frequency }.map(\.name))
                .subtracting(layout.sensorVisibility.hidden)
            : []
        let ambientLightMissing = !visible.contains { $0.category == .light }
        let showAmbientLightHistory = (sensorCategory == nil || sensorCategory == .light) &&
            monitor.hasAmbientLightHistory && ambientLightMissing &&
            !layout.sensorVisibility.hidden.contains(Sensor.ambientLightName)
        var historical = historicalTemperatures.union(historicalFrequencies)
        var kinds = Dictionary(filtered.map { ($0.name, $0.category) }, uniquingKeysWith: { first, _ in first })
        for name in historicalTemperatures { kinds[name] = .temperature }
        for name in historicalFrequencies { kinds[name] = .frequency }
        let offlineBoardSensors = monitor.recordedBoardSensorNames.subtracting(visible.map(\.name))
            .subtracting(layout.sensorVisibility.hidden)
        for name in offlineBoardSensors {
            guard let kind = GraphicsBoardReadings.sensorKind(named: name),
                  sensorCategory == nil || sensorCategory == kind else { continue }
            historical.insert(name)
            kinds[name] = kind
        }
        if showAmbientLightHistory {
            historical.insert(Sensor.ambientLightName)
            kinds[Sensor.ambientLightName] = .light
        }
        let names = kinds.keys.sorted()
        let preferredMetric = MenuMetric.allCases.first { $0.sensorKind != nil && $0.sensorKind == sensorCategory }
        let preferredReading = preferredMetric.flatMap { layout.sensorReading($0, in: filtered) }
        let defaultName = preferredReading?.name ?? filtered.first?.name ?? names.first
        let selectedName = kinds[selectedSensor] == nil ? defaultName : selectedSensor
        return VStack(alignment: .leading, spacing: 8) {
            Picker("Sensor detail", selection: $sensorDetailLevel) {
                ForEach(SensorDetailLevel.allCases) { Text($0.rawValue).tag($0) }
            }
            .pickerStyle(.segmented)
            Picker("Category", selection: $sensorCategory) {
                Text("All sensors").tag(nil as SensorKind?)
                ForEach(SensorKind.allCases.filter { $0 != .multiplier || sensorCategory == .multiplier ||
                    readings.contains { $0.category == .multiplier }
                }, id: \.self) { category in
                    Text(category.title).tag(Optional(category))
                }
            }
            if sensorCategory == nil || sensorCategory == .temperature {
                sensorTemperatureUnitPicker
            }
            if sensorCategory == nil || sensorCategory == .frequency {
                Toggle("Frequency monitoring",
                       isOn: Binding(get: { monitor.frequencyMonitoringEnabled },
                                     set: monitor.setFrequencyMonitoringEnabled))
                    .help("Records processor and graphics frequencies when available.")
            }
            arrangedSections(.sensors, including: { section in
                switch section {
                case .fanHardware, .fanControls: sensorCategory == .fan
                case .sensorHistory: selectedName != nil || sensorCategory != .fan || fans?.isEmpty == false
                case .sensorPins: true
                default:
                    section.sensorKind.flatMap { grouped[$0] } != nil
                }
            }) { section in
                switch section {
                case .fanHardware: fanHardware(fans)
                case .fanControls:
                    sensorFanControls(readings.filter {
                        !DriveStatus.isTemperatureSensor($0.name) && !GraphicsBoardReadings.isTemperatureSensor($0.name)
                    }, fans: fans)
                case .sensorHistory:
                    if let name = selectedName, let kind = kinds[name] {
                        sensorHistory(name, kind: kind, names: names, offline: historical.contains(name),
                                      fanID: fans?.first { $0.name == name }?.id)
                    } else {
                        Text("No visible readings in this category").foregroundStyle(.secondary)
                    }
                case .sensorPins: sensorPinControls(readings)
                default:
                    if let category = section.sensorKind, let entries = grouped[category] {
                        Text(category.title).font(.subheadline.weight(.semibold))
                        ForEach(Array(entries.enumerated()), id: \.offset) { _, sensor in
                            detail(verbatim: sensor.name, category.readingText(sensor.value,
                                                                    temperatureUnit: layout.sensorTemperatureUnit,
                                                                    decimals: category.decimals))
                        }
                    }
                }
            }
            sensorVisibilityControls(Set(readings.map(\.name))
                .union(monitor.recordedTemperatureNames).union(monitor.recordedFrequencyNames)
                .union(monitor.recordedBoardSensorNames)
                .union(monitor.hasAmbientLightHistory ? [Sensor.ambientLightName] : []))
        }
    }

    @ViewBuilder private func sensorFanControls(_ readings: [Sensor], fans: [FanReading]?) -> some View {
        if FanService.supportsFanControl, let fans, !fans.isEmpty {
            DisclosureGroup("Fan control") {
                if FanService.usesExperimentalTargetControl {
                    Text("Experimental target-speed control. Control returns to macOS when monitoring stops or thermal pressure rises.")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
                FanControlSettings(client: monitor.fanService, sensors: readings, fans: fans,
                                   isPaused: monitor.isPaused).padding(.top, 6)
            }
        } else {
            DisclosureGroup("Fan curve preview") {
                if FanService.hasTargetSpeedKeys {
                    Text("This Mac exposes target fan-speed keys. Target-speed control is unavailable in this version.")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
                FanCurveSettings(sensors: readings, fans: fans).padding(.top, 6)
            }
        }
    }

    @ViewBuilder private func sensorHistory(
        _ name: String, kind: SensorKind, names: [String], offline: Bool, fanID: Int?
    ) -> some View {
        HStack {
            Picker("Sensor history", selection: Binding(get: { name }, set: { selectedSensor = $0 })) {
                ForEach(names, id: \.self) { Text($0).tag($0) }
            }
            historyPicker($sensorRange)
        }
        if offline { detail(verbatim: name, "Unavailable") }
        Toggle("Show sensor peaks", isOn: $sensorShowsPeaks)
        sensorChart(name, kind: kind, fanID: fanID)
        let sensorID = SensorPin.ID(name: name, kind: kind)
        let isPinned = layout.sensorPins.items.contains { $0.id == sensorID }
        Button(isPinned ? "Unpin \(name)" : "Pin \(name) to menu bar",
               systemImage: isPinned ? "pin.slash" : "pin") {
            if isPinned {
                removeSensorPin(sensorID)
            } else {
                var pins = layout.sensorPins
                pins.items.append(SensorPin(id: sensorID))
                layout.sensorPins = pins
                layout.showSensorPins = true
                isEditingSensorPins = true
            }
        }
    }

    private func fanHardware(_ fans: [FanReading]?) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            if let fans, !fans.isEmpty {
                ForEach(fans) { fan in
                    Text(fan.name).font(.subheadline.weight(.semibold))
                    detail("Current speed", fanRPM(fan.actualRPM))
                    if fan.targetRPM != nil { detail("Firmware target", fanRPM(fan.targetRPM)) }
                    if fan.minimumRPM != nil { detail("Firmware minimum", fanRPM(fan.minimumRPM)) }
                    if fan.maximumRPM != nil { detail("Firmware maximum", fanRPM(fan.maximumRPM)) }
                    if let mode = fan.firmwareMode { detail("Firmware mode", mode.title) }
                }
            } else {
                Text(fans == nil ? "Fan hardware readings unavailable" : "This Mac has no active cooling fans")
                    .foregroundStyle(.secondary)
            }
        }
    }

    private func fanRPM(_ value: Double?) -> String {
        value.map { $0.formatted(.number.precision(.fractionLength(0))) + " rpm" } ?? "—"
    }

    private func sensorPinControls(_ readings: [Sensor]) -> some View {
        DisclosureGroup("Pinned menu bar sensors", isExpanded: $isEditingSensorPins) {
            VStack(alignment: .leading, spacing: 10) {
                if layout.sensorPins.items.isEmpty {
                    Text("Choose a sensor above to pin it.").font(.caption).foregroundStyle(.secondary)
                } else {
                    Toggle("Show pinned sensor readings", isOn: layout.$showSensorPins)
                    Picker("Pinned sensor layout", selection: layout.$sensorPinLayout) {
                        ForEach(SensorPinLayout.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                    }
                }
                ForEach(layout.$sensorPins.items) { $pin in
                    let available = readings.contains(where: pin.id.matches)
                    VStack(alignment: .leading, spacing: 5) {
                        HStack {
                            Text(available ? pin.id.name : pin.id.name + " (unavailable)")
                                .font(.subheadline.weight(.semibold))
                            Spacer()
                            Button("Remove \(pin.id.name)", systemImage: "trash") {
                                removeSensorPin(pin.id)
                            }
                            .labelStyle(.iconOnly)
                        }
                        TextField("Short label", text: $pin.label)
                        HStack {
                            Picker("Decimals", selection: $pin.decimals) {
                                ForEach(0...3, id: \.self) { Text(String($0)).tag($0) }
                            }
                            Picker("Unit", selection: $pin.unit) {
                                ForEach(SensorPin.Unit.allCases.filter {
                                    $0.temperatureUnit == nil || pin.id.kind == .temperature
                                }, id: \.self) { Text(LocalizedStringKey($0.rawValue)).tag($0) }
                            }
                        }
                    }
                }
            }
            .padding(.top, 6)
        }
    }

    private func removeSensorPin(_ id: SensorPin.ID) {
        var pins = layout.sensorPins
        pins.items.removeAll { $0.id == id }
        layout.sensorPins = pins
        if pins.items.isEmpty { layout.showSensorPins = false }
    }

    private func sensorVisibilityControls(_ readings: Set<String>) -> some View {
        let visibility = layout.sensorVisibility
        let names = readings.union(visibility.hidden).sorted()
        return DisclosureGroup("Manage sensors", isExpanded: $isEditingSensors) {
            VStack(alignment: .leading, spacing: 6) {
                if !visibility.hidden.isEmpty {
                    Button("Show all sensors") { layout.sensorVisibility = SensorVisibility() }
                }
                ForEach(names, id: \.self) { name in
                    Toggle(name, isOn: Binding(
                        get: { !layout.sensorVisibility.hidden.contains(name) },
                        set: { show in
                            var updated = layout.sensorVisibility
                            if show { updated.hidden.remove(name) }
                            else { updated.hidden.insert(name) }
                            layout.sensorVisibility = updated
                        }
                    ))
                }
            }
            .padding(.top, 6)
        }
    }

    private func sensorChart(_ name: String, kind: SensorKind, fanID: Int?) -> some View {
        let temperature = kind == .temperature ? layout.sensorTemperatureUnit : nil
        let unit = temperature?.symbol ?? kind.unit
        func displayValue(_ value: Double) -> Double? {
            guard let temperature else { return value }
            return temperature.value(value)
        }
        func displayed(_ readings: [HistoryMark]) -> [HistoryMark] {
            return readings.compactMap { mark in
                displayValue(mark.value).map { HistoryMark(date: mark.date, value: $0, segment: mark.segment) }
            }
        }
        let series: AveragedHistorySeries
        if sensorShowsPeaks {
            series = AveragedHistorySeries(averages: monitor.sensorSeries(range: sensorRange, name: name), legacyPeaks: [])
        } else {
            series = monitor.sensorAverageSeries(range: sensorRange, name: name)
        }
        let actual = AveragedHistorySeries(averages: displayed(series.averages), legacyPeaks: displayed(series.legacyPeaks))
        let bounds = monitor.sensorHistoryBounds(range: sensorRange, name: name)
        let lower = bounds.flatMap { displayValue($0.lowerBound) }
        let targets = kind == .fan ? fanID.map { monitor.fanTargetSeries(range: sensorRange, fanID: $0) } ?? [] : []
        let fanMaximum = fanID.flatMap { id in monitor.sample?.fans?.first { $0.id == id }?.maximumRPM }
        let upper = [bounds.flatMap { displayValue($0.upperBound) }, fanMaximum].compactMap { $0 }.max()
        let actualLabel = targets.isEmpty ? name : "Actual RPM"
        let colors: KeyValuePairs<String, Color> = targets.isEmpty ? [name: .mint] : ["Actual RPM": .mint, "Target RPM": .orange]
        let format: (Double) -> String = { value in
            value.formatted(.number.precision(.fractionLength(0...kind.decimals))) + " " + unit
        }
        return VStack(alignment: .leading, spacing: 4) {
            Chart {
                averageHistoryMarks(actual, name: actualLabel, unit: unit, peakColor: .mint) { $0.map(format) ?? "—" }
                historyLine(targets, name: "Target RPM", unit: unit, stroke: StrokeStyle(lineWidth: 2, dash: [4, 3]))
                // Expand the automatic scale without adding a visible mark or a hover reading.
                if let lower {
                    RuleMark(y: .value(unit, lower)).foregroundStyle(.clear).accessibilityHidden(true)
                }
                if let upper, upper != lower {
                    RuleMark(y: .value(unit, upper)).foregroundStyle(.clear).accessibilityHidden(true)
                }
            }
            .historyHover([HistoryHoverSeries(actualLabel, actual), HistoryHoverSeries("Target RPM", targets)], format: format)
            .chartXScale(domain: sensorRange.window(endingAt: monitor.historyEnd))
            .chartForegroundStyleScale(colors)
            .chartLegend(targets.isEmpty ? .hidden : .visible)
            .chartYAxis {
                AxisMarks { axis in
                    AxisGridLine()
                    if let value = axis.as(Double.self) { AxisValueLabel { Text(format(value)) } }
                }
            }
            .frame(height: 100)
            legacyPeakLegend(visible: !actual.legacyPeaks.isEmpty)
        }
    }

    private func network(_ s: Snapshot) -> some View {
        let interfaces = s.interfaces ?? []
        let connected = Set(interfaces.filter(\.isUp).map(\.name))
        var choices = monitor.recordedInterfaceNames.union(connected)
        choices.formUnion(monitor.networkUsage.interfaceNames)
        choices.formUnion(connections.addresses.map(\.interface))
        choices.formUnion(connections.defaultRoutes.map(\.interface))
        choices.formUnion(connections.dnsServers.byInterface.keys)
        if !selectedInterface.isEmpty { choices.insert(selectedInterface) }
        let selection = interfaceVisibility.displaySelection(selectedInterface)
        let selected = interfaces.first { $0.name == selection }
        let addresses = connections.addresses.filter { interfaceVisibility.includes($0.interface, in: selection) }
        let routes = connections.defaultRoutes.filter { interfaceVisibility.includes($0.interface, in: selection) }
        return VStack(alignment: .leading, spacing: 12) {
            let visible = panelLayout.visible(.network)
            if !visible.contains(.networkActivity) && (visible.contains(.wifi) || visible.contains(.localAddresses)) {
                networkInterfacePicker(choices: choices, connected: connected)
            }
            arrangedSections(.network) { section in
                switch section {
                case .networkActivity:
                    Text("Network activity").font(.headline)
                    HStack {
                        NetworkInterfaceStatusIcon(status: connections.networkInterface)
                            .foregroundStyle(networkPanelColors.color(for: .interfaceIcon))
                        detail("Network path", connections.connected.map { $0 ? "Available" : "Offline" } ?? "—")
                    }
                    if let available = networkChecks.internetAvailable {
                        detail("Internet access", available ? "Available" : "Unreachable")
                    }
                    if layout.networkDisplays.contains(where: \.usesPing), let target = NetworkPingTarget(layout.networkPingTarget) {
                        detail("Ping target", target.host)
                        if let reading = networkChecks.pingReading, reading.target == target {
                            detail("Ping", reading.label)
                            detail("Last checked", reading.checkedAt.formatted(date: .omitted, time: .standard))
                        }
                    }
                    networkInterfacePicker(choices: choices, connected: connected)
                    if selection.isEmpty {
                        networkRateDetail(receive: s.download, send: s.upload)
                    } else if let selected, selected.isUp {
                        networkRateDetail(receive: selected.throughput.receive, send: selected.throughput.send)
                    } else {
                        Text("Interface disconnected").foregroundStyle(.secondary)
                    }
                    if let total = monitor.networkUsage[selection] {
                        detail("Total received / sent", bytes(total.bytes.receive) + " / " + bytes(total.bytes.send))
                        HStack {
                            Text("Since \(total.since, format: .dateTime.month().day().hour().minute())")
                                .foregroundStyle(.secondary)
                            Spacer()
                            Button("Reset Totals") { monitor.resetNetworkUsage(interface: selection) }
                                .help("Reset the received and sent totals for the selected scope")
                        }
                        .font(.caption)
                    }
                    HStack {
                        Text("Throughput history").font(.subheadline.weight(.semibold))
                        Spacer()
                        historyPicker($networkRange, helpText: networkHistoryChart.intervalHelp)
                    }
                    Picker("Throughput history", selection: $networkHistoryChart) {
                        ForEach(NetworkHistoryChart.allCases, id: \.self) {
                            Text(LocalizedStringKey($0.rawValue)).tag($0)
                        }
                    }
                    .labelsHidden()
                    .pickerStyle(.segmented)
                    networkTransferChart(interface: selection)
                case .networkPing:
                    HStack {
                        Text("Ping hosts").font(.headline)
                        Spacer()
                        Button("Configure Ping hosts") {
                            isEditingPanelPingHosts = true
                            page = .settings
                        }
                    }
                    NetworkPanelPingRows(hosts: panelPingHosts, checks: networkChecks)
                case .networkLocation:
                    NetworkLocationControls()
                case .wifi:
                    DisclosureGroup("Wi-Fi details", isExpanded: $showsWiFiDetails) {
                        if monitor.isPaused {
                            Text("Monitoring paused").foregroundStyle(.secondary).padding(.top, 6)
                        } else if showsWiFiDetails {
                            WiFiDetails(selectedInterface: selection, interfaceVisibility: interfaceVisibility).padding(.top, 6)
                        }
                    }
                case .bandwidth:
                    NetworkProcessRanking(traffic: connections.processTraffic, processes: s.processes,
                                          limit: networkRankingLimit.rawValue, rateFormat: effectiveNetworkPanelRateFormat)
                case .localAddresses:
                    Text("Local addresses").font(.headline)
                    ForEach(routes) { route in
                        detail("Primary \(route.family.rawValue) interface", route.interface)
                        if let router = route.router {
                            detail("\(route.family.rawValue) router", router).textSelection(.enabled)
                        }
                    }
                    NetworkDNSServerList(servers: selection.isEmpty ? connections.dnsServers.global
                                         : connections.dnsServers.byInterface[selection] ?? [])
                    let activeIPv4 = addresses.filter { $0.family == .ipv4 && $0.canObserveChanges }.map(\.interface)
                    DHCPLeaseControls(selection: selection, connected: connected.intersection(activeIPv4),
                                      paused: monitor.isPaused)
                        .id(selection)
                    LocalAddressList(addresses: addresses, visibility: $localAddressVisibility,
                                     onAddressCopied: onNetworkAddressCopied)
                    EthernetLinkDetails(selection: selection, visibility: interfaceVisibility, paused: monitor.isPaused)
                case .publicIP:
                    let families = publicIPDisplay.families
                    let checking = families.contains { networkChecks.publicIPReadings[$0]?.isChecking == true }
                    HStack {
                        Text("Public IP").font(.headline)
                        Spacer()
                        Button(checking ? "Checking…" : "Check with ipify") {
                            networkChecks.lookupAddresses(families)
                        }
                        .disabled(monitor.isPaused || checking)
                    }
                    publicIPFamilyPicker
                    ForEach(families, id: \.self) { family in
                        let reading = networkChecks.publicIPReadings[family]
                        HStack(spacing: 5) {
                            Text("Public \(family.rawValue)")
                            Spacer()
                            if let country = reading?.country, reading?.isChecking == false {
                                Text(verbatim: country.flag).accessibilityLabel(country.name).help(country.name)
                            }
                            Text(reading?.display ?? "—").monospacedDigit().foregroundStyle(.secondary)
                                .textSelection(.enabled)
                            if let reading, !reading.isChecking, let address = reading.lastAddress {
                                NetworkAddressCopyButton(address: address, onCopied: onNetworkAddressCopied)
                            }
                        }
                    }
                    if families.contains(where: { networkChecks.publicIPReadings[$0]?.country != nil }) {
                        Link("IP Geolocation by DB-IP", destination: URL(string: "https://db-ip.com/")!)
                            .font(.caption)
                    }
                default: EmptyView()
                }
            }
        }
    }

    private var publicIPFamilyPicker: some View {
        Picker("Show public IP", selection: $publicIPDisplay) {
            ForEach(PublicIPDisplay.allCases, id: \.self) { display in
                Text(LocalizedStringKey(display.rawValue)).tag(display)
            }
        }
    }

    private func networkInterfacePicker(choices: Set<String>, connected: Set<String>) -> some View {
        NetworkInterfaceControls(choices: choices, connected: connected, storedSelection: $selectedInterface,
                                 visibility: $interfaceVisibility, iconColor: networkPanelColors.color(for: .interfaceIcon))
    }

    private var effectiveNetworkPanelRateFormat: NetworkPanelRateFormat {
        networkOptionHeld ? networkPanelRateFormat.withOptionHeld : networkPanelRateFormat
    }

    private func networkRateDetail(receive: Double?, send: Double?) -> some View {
        let format = effectiveNetworkPanelRateFormat
        return detail("Receive / send", format.label(receive) + " / " + format.label(send))
    }

    @ViewBuilder
    private func networkTransferChart(interface: String) -> some View {
        let receive = networkTransferHistory("Receive", interface: interface, direction: .receive)
        let send = networkTransferHistory("Send", interface: interface, direction: .send)
        let receiveScale = NetworkBandwidthLayout.scale(for: receive)
        let sendScale = NetworkBandwidthLayout.scale(for: send)
        if receiveScale == nil && sendScale == nil {
            Text("No throughput history for this range").foregroundStyle(.secondary)
        } else {
            let receiveColor = networkPanelColors.color(for: .receive)
            let sendColor = networkPanelColors.color(for: .send)
            Chart {
                networkBandwidthMarks(receive, direction: .receive, maximum: receiveScale, color: receiveColor)
                networkBandwidthMarks(send, direction: .send, maximum: sendScale, color: sendColor)
            }
            .historyHover([receive, send], format: effectiveNetworkPanelRateFormat.label)
            .chartXScale(domain: networkRange.window(endingAt: monitor.historyEnd))
            .chartYScale(domain: 0.0...2.0, range: .plotDimension(padding: 4))
            .chartForegroundStyleScale([receive.name: receiveColor, send.name: sendColor])
            .chartYAxis {
                AxisMarks(values: [0.0, 1.0, 2.0]) { _ in AxisGridLine() }
            }
            .chartLegend(.hidden)
            .frame(height: 110)
            HStack {
                networkBandwidthScale("Download", maximum: receiveScale, color: receiveColor)
                Spacer()
                networkBandwidthScale("Upload", maximum: sendScale, color: sendColor)
            }
            .font(.caption)
            .foregroundStyle(.secondary)
            legacyPeakLegend(visible: !receive.archivedPeaks.isEmpty || !send.archivedPeaks.isEmpty)
        }
    }

    @ChartContentBuilder
    private func networkBandwidthMarks(_ series: HistoryHoverSeries, direction: TransferHistoryMetric.Network,
                                       maximum: Double?, color: Color) -> some ChartContent {
        if let maximum {
            let band = networkBandwidthLayout.band(for: direction)
            let position = { (rate: Double) in band.position(rate: rate, maximum: maximum) }
            historyLine(series.marks, name: series.name, unit: "Bandwidth", position: position,
                        valueLabel: { effectiveNetworkPanelRateFormat.label($0) })
            archivedHistoryMarks(series.archivedPeaks, name: series.name, unit: "Bandwidth",
                                 color: color, format: effectiveNetworkPanelRateFormat.label, position: position)
        }
    }

    private func networkBandwidthScale(_ title: LocalizedStringKey, maximum: Double?, color: Color) -> some View {
        HStack(spacing: 4) {
            Circle().fill(color).frame(width: 6, height: 6).accessibilityHidden(true)
            Text(title)
            Text(effectiveNetworkPanelRateFormat.label(maximum)).monospacedDigit()
        }
        .accessibilityElement(children: .combine)
        .help("Scale maximum")
    }

    private func networkTransferHistory(_ name: String, interface: String,
                                        direction: TransferHistoryMetric.Network) -> HistoryHoverSeries {
        let metric = TransferHistoryMetric.network(interface, direction)
        if networkHistoryChart == .peaks {
            return HistoryHoverSeries(name, monitor.transferPeakSeries(range: networkRange, metric: metric))
        }
        return HistoryHoverSeries(name, monitor.transferSeries(range: networkRange, metric: metric))
    }

    @ViewBuilder private var transferChart: some View {
        let disk = monitor.transferSeries(range: transferRange, metric: .totalDisk)
        let network = monitor.transferSeries(range: transferRange, metric: .totalNetwork)
        let palette = layout.palette.colors
        Chart {
            averageHistoryMarks(disk, name: "Disk", unit: "Bytes per second", peakColor: palette.gpu, peakValue: rateLabel)
            averageHistoryMarks(network, name: "Network", unit: "Bytes per second", peakColor: palette.memory, peakValue: rateLabel)
        }
        .historyHover([HistoryHoverSeries("Disk", disk), HistoryHoverSeries("Network", network)], format: rateLabel)
        .chartXScale(domain: transferRange.window(endingAt: monitor.historyEnd))
        .chartForegroundStyleScale(["Disk": palette.gpu, "Network": palette.memory])
        .chartYAxis {
            AxisMarks { axis in
                AxisGridLine()
                if let value = axis.as(Double.self) { AxisValueLabel { Text(rateLabel(value)) } }
            }
        }
        .frame(height: 110)
        legacyPeakLegend(visible: !disk.legacyPeaks.isEmpty || !network.legacyPeaks.isEmpty)
    }

    private func power(_ s: Snapshot) -> some View {
        let rankingsVisible = panelLayout.isVisible(.processEnergyImpact, in: .power)
            || panelLayout.isVisible(.processPower, in: .power)
        let apps = rankingsVisible ? RankedProcess.rows(s.processes, groupApplications: true) : []
        return arrangedSections(.power) { section in
            switch section {
            case .powerSources:
                Text("Power sources").font(.headline)
                detail("Current supply", s.powerSource?.rawValue ?? "Unavailable")
                if let connected = s.batteryHealth?.adapterConnected {
                    detail("Power adapter", connected ? "Connected" : "Disconnected")
                }
                if s.batteries.isEmpty {
                    Text("No batteries or UPS devices detected").foregroundStyle(.secondary)
                }
                ForEach(Array(s.batteries.enumerated()), id: \.offset) { _, battery in
                    detail(verbatim: battery.displayName, battery.isOnline ? percent(battery.percent) : "—")
                    detail(LocalizedStringKey(battery.status),
                           battery.minutesRemaining.map { "\($0) min" } ?? "")
                }
            case .energyMode:
                EnergyModeRow(control: monitor.energyMode, source: s.powerSource,
                              lowPower: s.lowPowerMode, paused: monitor.isPaused)
            case .batteryHistory:
                powerHistory(s)
            case .processEnergyImpact:
                ProcessPowerSection(apps: apps, metric: .energyImpact)
            case .processPower:
                ProcessPowerSection(apps: apps, metric: .watts, wattsLimit: cpuPowerRankingLimit)
            case .batteryHealth:
                Text("Battery health").font(.headline)
                if let health = s.batteryHealth {
                    if let condition = health.conditionLabel { detail("Battery condition", condition) }
                    detail("Cycle count", health.cycles.map { String($0) } ?? "—")
                    detail("Maximum capacity", percent(health.capacity))
                    if let designCharge = health.designCharge {
                        detail("Design charge capacity", designCharge.formatted(.number.precision(.fractionLength(0))) + " mAh")
                    }
                    if let fullCharge = health.fullCharge {
                        detail("Full charge capacity", fullCharge.formatted(.number.precision(.fractionLength(0))) + " mAh")
                    }
                    detail("Voltage", measurement(health.voltage, "V"))
                    detail("Current", measurement(health.current, "A"))
                    detail("Battery power", measurement(health.power, "W"))
                    detail("Temperature", layout.sensorTemperatureUnit.text(health.temperature, decimals: 1))
                    if let cells = health.cellVoltages {
                        ForEach(cells.indices, id: \.self) { index in
                            if let voltage = cells[index] {
                                detail("Cell \(index + 1) voltage",
                                       voltage.formatted(.number.precision(.fractionLength(3))) + " V")
                            }
                        }
                    }
                } else {
                    Text("No battery health readings available").foregroundStyle(.secondary)
                }
            case .bluetooth:
                Text("Bluetooth batteries").font(.headline)
                if !monitor.accessoryMonitoringEnabled {
                    Text("Bluetooth battery monitoring is off.").foregroundStyle(.secondary)
                } else if connections.accessories.isEmpty {
                    Text("No battery readings from connected Bluetooth devices").foregroundStyle(.secondary)
                }
                ForEach(connections.accessories) { item in
                    detail(verbatim: item.displayName, percent(item.percent))
                }
            case .sleep:
                sleepAssertions(s)
            default: EmptyView()
            }
        }
    }

    @ViewBuilder private func sleepAssertions(_ sample: Snapshot) -> some View {
        Text("Processes preventing sleep").font(.headline)
        if let owners = sample.sleepAssertionOwners {
            if owners.isEmpty {
                Text("No sleep assertions reported").foregroundStyle(.secondary)
            }
            ForEach(owners) { owner in
                VStack(alignment: .leading, spacing: 4) {
                    sleepProcessLink(owner.name, pid: owner.id, sample: sample)
                    ForEach(owner.assertions, id: \.self) { assertion in
                        Text([assertion.kind.label, assertion.reason].compactMap { $0 }.joined(separator: " · "))
                            .font(.callout).foregroundStyle(.secondary).textSelection(.enabled)
                        if let pid = assertion.onBehalfOf {
                            sleepProcessLink(NSLocalizedString("On behalf of", comment: "Sleep assertion beneficiary"),
                                             pid: pid, sample: sample)
                                .font(.caption)
                        }
                    }
                }
            }
        } else if sample.assertions.isEmpty {
            Text("Sleep assertions unavailable").foregroundStyle(.secondary)
        } else {
            ForEach(Array(sample.assertions.enumerated()), id: \.offset) { _, assertion in
                Text(assertion).font(.callout).textSelection(.enabled)
            }
        }
    }

    @ViewBuilder private func sleepProcessLink(_ title: String, pid: Int32, sample: Snapshot) -> some View {
        let label = "\(title) · PID \(pid)"
        if let process = sample.processes.first(where: { $0.id == pid && $0.hasStartTime }) {
            Button(label) {
                inspectedProcess = process
                page = .activity
            }.buttonStyle(.link)
            .help("Show PID \(pid) in Activity")
        } else {
            Text(label)
        }
    }

    @ViewBuilder
    private func powerHistory(_ snapshot: Snapshot) -> some View {
        let choices = monitor.recordedBatteryNames
        let ids = choices.keys.sorted {
            let comparison = choices[$0, default: ""].localizedStandardCompare(choices[$1, default: ""])
            return comparison == .orderedSame ? $0 < $1 : comparison == .orderedAscending
        }
        if let fallback = snapshot.menuBattery?.historyID.flatMap({ choices[$0] == nil ? nil : $0 }) ?? ids.first {
            let id = choices[selectedBattery] == nil ? fallback : selectedBattery
            let isAccessory = id.hasPrefix(AccessoryBattery.historyPrefix)
            Text("Battery history").font(.headline)
            HStack {
                Picker("Power source", selection: Binding(get: { id }, set: { selectedBattery = $0 })) {
                    ForEach(ids, id: \.self) { source in
                        Text(choices[source, default: source]).tag(source)
                    }
                }
                historyPicker($batteryRange, showsPeaks: false)
            }
            if !isAccessory {
                Picker("Battery chart", selection: $batteryChart) {
                    ForEach(BatteryChart.allCases, id: \.self) { Text(LocalizedStringKey($0.rawValue)).tag($0) }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
            }
            batteryHistoryChart(id, isAccessory: isAccessory)
        }
    }

    @ViewBuilder
    private func batteryHistoryChart(_ id: String, isAccessory: Bool) -> some View {
        let timeline = batteryRange.window(endingAt: monitor.historyEnd)
        let colors = layout.palette.colors
        if isAccessory || batteryChart == .level {
            let level = isAccessory ? monitor.accessoryBatterySeries(range: batteryRange, battery: id)
                : monitor.batterySeries(range: batteryRange, battery: id) { $0.level }
            if level.isEmpty {
                Text("No charge readings for this range").foregroundStyle(.secondary)
            } else {
                Chart { historyLine(level, name: "Charge level", unit: "State of charge") }
                    .historyHover([HistoryHoverSeries("Charge level", level)], format: percent)
                    .chartForegroundStyleScale(["Charge level": colors.cpu])
                    .chartLegend(.hidden)
                    .chartXScale(domain: timeline)
                    .chartYScale(domain: 0.0...1.0)
                    .chartYAxis {
                        AxisMarks(values: [0.0, 0.25, 0.5, 0.75, 1.0]) { axis in
                            AxisGridLine()
                            if let value = axis.as(Double.self) { AxisValueLabel { Text(percent(value)) } }
                        }
                    }
                    .frame(height: 112)
            }
        } else {
            let empty = monitor.batterySeries(range: batteryRange, battery: id) { $0.minutesToEmpty }
            let full = monitor.batterySeries(range: batteryRange, battery: id) { $0.minutesToFull }
            if empty.isEmpty && full.isEmpty {
                Text("No time estimates for this range").foregroundStyle(.secondary)
            } else {
                Chart {
                    historyLine(empty, name: "Until empty", unit: "Minutes")
                    historyLine(full, name: "Until charged", unit: "Minutes")
                }
                .historyHover([HistoryHoverSeries("Until empty", empty), HistoryHoverSeries("Until charged", full)]) {
                    $0.formatted(.number.precision(.fractionLength(0))) + " min"
                }
                .chartForegroundStyleScale(["Until empty": colors.cpu, "Until charged": colors.memory])
                .chartXScale(domain: timeline)
                .chartYAxis {
                    AxisMarks { axis in
                        AxisGridLine()
                        if let value = axis.as(Double.self) {
                            AxisValueLabel { Text(value.formatted() + " min") }
                        }
                    }
                }
                .frame(height: 112)
            }
        }
    }

    private func arrangedSections<Content: View>(
        _ panel: ConfigurablePanel, including: (PanelSection) -> Bool = { _ in true },
        @ViewBuilder content: @escaping (PanelSection) -> Content
    ) -> some View {
        let sections = panelLayout.visible(panel).filter(including)
        return VStack(alignment: .leading, spacing: 14) {
            if sections.isEmpty {
                Button("Choose Panel Sections") {
                    editingPanel = panel
                    isEditingPanels = true
                    page = .settings
                }
            }
            ForEach(sections) { section in
                VStack(alignment: .leading, spacing: 8) { content(section) }
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
    }

    @ViewBuilder private func combinedDropdownOptions(_ metric: MenuMetric) -> some View {
        switch metric {
        case .disk:
            let volumes = monitor.sample?.volumes ?? []
            var seen: Set<String> = []
            let choices = volumes.filter { seen.insert($0.visibilityID).inserted }.map {
                CombinedDropdownOptions.Choice(id: $0.visibilityID, name: $0.name, description: $0.id)
            }
            CombinedDropdownOptions(title: "Volumes in Combined", available: choices,
                                    automatic: Set(layout.volumeVisibility.visible(volumes).map(\.visibilityID)),
                                    selection: $combinedVolumes)
        case .temperature, .fan:
            let readings = monitor.sample?.sensors ?? []
            let choices = combinedSensorChoices(metric, readings).map {
                CombinedDropdownOptions.Choice(id: CombinedDropdownSelection.sensorID($0), name: $0.name,
                                               description: $0.category.title)
            }
            let automatic = automaticSensors(metric, readings).map(CombinedDropdownSelection.sensorID)
            CombinedDropdownOptions(title: (metric == .fan ? "Fans" : "Sensors") + " in Combined",
                                    available: choices, automatic: Set(automatic),
                                    selection: metric == .fan ? $combinedFans : $combinedSensors)
        case .clock:
            let clocks = worldClocks
            CombinedDropdownOptions(title: "Clocks in Combined",
                                    available: clocks.map { .init(id: $0.id, name: $0.name, description: $0.zone.identifier) },
                                    automatic: Set(clocks.map(\.id)), selection: $combinedClocks)
        default:
            EmptyView()
        }
    }

    private var settings: some View {
        VStack(alignment: .leading, spacing: 14) {
            Button("Open PulseDeck Setup") { FirstRunSetup.shared.show(monitor: monitor) }
            Button("Install PulseDeck…") { ApplicationInstallationWindow.shared.show() }
            Button("Reinstall PulseDeck…") { ApplicationInstallationWindow.shared.show(reinstall: true) }
            Button("Uninstall PulseDeck…") {
                ApplicationRemovalWindow.shared.show(restoreFans: monitor.fanService.restoreForRemoval) {
                    monitor.setPaused(true)
                    NSApp.terminate(nil)
                }
            }
            LaunchAtLoginSetting()
            AppLanguageSetting()
                #if PULSEDECK_SPARKLE
                SparkleReleaseUpdateSetting()
                #else
                ReleaseUpdateSetting()
                #endif
            Picker("Telemetry refresh", selection: Binding(get: { monitor.interval }, set: { monitor.setInterval($0) })) {
                ForEach(TelemetryInterval.allCases) { Text($0.label).tag($0) }
            }
            .help("Updates the live system metrics and process CPU and disk rankings.")
            Picker("Automatic weather updates", selection: $weatherRefreshInterval) {
                ForEach(WeatherRefreshInterval.allCases) { Text(LocalizedStringKey($0.label)).tag($0) }
            }
            .help("Updates menu bar weather and the Weather panel. Manual forecasts and scheduled weather alerts remain available.")
            Picker("Weather provider", selection: $weatherProvider) {
                ForEach(WeatherProvider.allCases) { source in
                    Text(LocalizedStringKey(source.label)).tag(source)
                        .disabled(source == .willyWeather && !WillyWeatherAttribution.isAvailable)
                }
            }
            .help("Sets the source for Weather, menu bar conditions and scheduled forecasts.")
            if weatherProvider == .appleWeather && !AppleWeather.isEntitled {
                Text(AppleWeather.Failure.signingRequired.localizedDescription).foregroundStyle(.secondary)
            }
            if weatherProvider == .xweather {
                XweatherSettings()
            }
            AccuWeatherSettings()
            WillyWeatherSettings()
            systemProcessDiskOptions
            Picker("Network throughput source", selection: $networkSamplingMethod) {
                ForEach(NetworkSamplingMethod.allCases, id: \.self) {
                    Text(LocalizedStringKey($0.rawValue)).tag($0)
                }
            }
            .help("Switching sources establishes a new baseline before showing throughput. Packet monitoring requires macOS approval.")
            if networkSamplingMethod == .packets {
                PacketCounterSettings(client: monitor.packetCounters, paused: monitor.isPaused)
            }
            DisclosureGroup("Internet connectivity check") {
                InternetCheckEndpointField(address: $internetCheckAddress).padding(.top, 6)
            }
            DisclosureGroup("Ping hosts", isExpanded: $isEditingPanelPingHosts) {
                NetworkPanelPingSettings(hosts: $panelPingHosts).padding(.top, 6)
            }
            Picker("Network panel rate format", selection: $networkPanelRateFormat) {
                ForEach(NetworkPanelRateFormat.allCases, id: \.self) { Text(verbatim: $0.rawValue).tag($0) }
            }
            Picker("Network panel graph layout", selection: $networkBandwidthLayout) {
                ForEach(NetworkBandwidthLayout.allCases, id: \.self) {
                    Text(LocalizedStringKey($0.rawValue)).tag($0)
                }
            }
            DisclosureGroup("Network panel colors") {
                MenuColorPicker(title: "Download color", option: .receive,
                                fallback: NetworkPanelColor.receive.defaultColor, colors: $networkPanelColors)
                MenuColorPicker(title: "Upload color", option: .send,
                                fallback: NetworkPanelColor.send.defaultColor, colors: $networkPanelColors)
                MenuColorPicker(title: "Interface icon color", option: .interfaceIcon,
                                fallback: NetworkPanelColor.interfaceIcon.defaultColor, colors: $networkPanelColors)
                Button("Reset network panel colors") { networkPanelColors = NetworkPanelColors() }
                    .disabled(networkPanelColors.isEmpty)
            }
            Toggle("S.M.A.R.T. monitoring", isOn: Binding(get: { monitor.smartMonitoringEnabled },
                                                            set: monitor.setSMARTMonitoringEnabled))
                .help("Checks drive health and enables drive health notifications.")
            Toggle("Monitor Bluetooth battery levels", isOn: Binding(get: { monitor.accessoryMonitoringEnabled },
                                                                    set: monitor.setAccessoryMonitoringEnabled))
            Picker("Main menu bar item", selection: layout.$primary) {
                Text("Overview").tag(MenuLayout.overviewItem)
                Text("Overview with CPU Percentage").tag(MenuLayout.overviewCPUItem)
                ForEach(MenuMetric.allCases) { Text(LocalizedStringKey($0.rawValue)).tag($0.rawValue) }
                Text("Combined").tag("Combined")
            }
            if layout.isCombined {
                DisclosureGroup("Combined menu bar metrics", isExpanded: $isEditingCombined) {
                    MetricOrderEditor(stored: layout.$combined, addLabel: "Add menu bar item", allowsSpacers: true)
                        .padding(.top, 6)
                }
                DisclosureGroup("Combined menu bar appearance", isExpanded: $isEditingCombinedAppearance) {
                    let metrics = Set(MenuMetric.ordered(layout.combined))
                    VStack(alignment: .leading, spacing: 8) {
                        menuBarAppearance(combinedLayout, metrics: metrics)
                        if metrics.contains(.clock) {
                            ClockSettings(layout: combinedLayout.$clocks, automaticSeconds: combinedLayout.$clockSeconds,
                                          flashSeparators: combinedLayout.$flashClockSeparators,
                                          includesWorldClockFormat: false)
                        }
                    }
                    .padding(.top, 6)
                }
                DisclosureGroup("Combined dropdown sections", isExpanded: $isEditingCombinedMenu) {
                    VStack(alignment: .leading, spacing: 8) {
                        MetricOrderEditor(stored: layout.$combinedMenu, options: CombinedSection.options.map(\.rawValue),
                                          name: { CombinedSection(rawValue: $0)?.title ?? $0 },
                                          addLabel: "Add section")
                        ForEach(CombinedSection.ordered(layout.combinedMenu)) { section in
                            if case .metric(let metric) = section { combinedDropdownOptions(metric) }
                        }
                    }
                    .padding(.top, 6)
                }
            }
            DisclosureGroup("Overview metrics", isExpanded: $isEditingOverview) {
                MetricOrderEditor(stored: layout.$summary).padding(.top, 6)
            }
            DisclosureGroup("Panel sections", isExpanded: $isEditingPanels) {
                PanelLayoutEditor(layout: $panelLayout, panel: $editingPanel).padding(.top, 6)
            }
            DisclosureGroup("Process rankings") {
                VStack(alignment: .leading, spacing: 8) {
                    rankingLimitPicker("CPU processes", selection: $cpuRankingLimit)
                    rankingLimitPicker("GPU processes", selection: $gpuRankingLimit)
                    rankingLimitPicker("Memory processes", selection: $memoryRankingLimit)
                    rankingLimitPicker("Disk processes", selection: $diskRankingLimit)
                    rankingLimitPicker("Network processes", selection: $networkRankingLimit)
                    Picker("CPU power by app (rows)", selection: $cpuPowerRankingLimit) {
                        ForEach(ProcessPowerRankingLimit.allCases, id: \.self) { limit in
                            Text(limit.rawValue.formatted()).tag(limit)
                        }
                    }
                    DiskProcessOrderPicker(title: "Disk process order")
                    NetworkTrafficOrderPicker(title: "Network process order")
                }
                .padding(.top, 6)
            }
            DisclosureGroup("Additional menu bar readouts", isExpanded: $isEditingAdditionalReadouts) {
                LazyVGrid(columns: [GridItem(.flexible()), GridItem(.flexible())], alignment: .leading) {
                    ForEach(MenuMetric.allCases) { metric in
                        Toggle(metric.rawValue, isOn: layout.visibility(metric))
                            .disabled(layout.primaryShows(metric))
                    }
                }
                .padding(.top, 6)
            }
            DisclosureGroup("Appearance and values", isExpanded: $isEditingAppearance) {
                VStack(alignment: .leading, spacing: 8) {
                    MenuBarSpacingControls(spacing: layout.$spacing)
                    MenuBarTypographyControls(weight: layout.$fontWeight, size: layout.$fontSize,
                                              condensed: layout.$condensedFont)
                    Picker("Menu bar graphs in light mode", selection: appearance.$light) {
                        ForEach(MenuBarGraphTheme.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                    }
                    Picker("Menu bar graphs in dark mode", selection: appearance.$dark) {
                        ForEach(MenuBarGraphTheme.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                    }
                    Picker("Panel appearance", selection: appearance.$panels) {
                        ForEach(PanelAppearance.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                    }
                    menuBarAppearance(layout, metrics: Set(MenuMetric.allCases))
                    if IntelSMT.current != nil {
                        Toggle("Combine Intel Hyper-Threading cores", isOn: layout.$combineHyperThreads)
                    }
                    Picker("Utilization chart colors", selection: layout.$palette) {
                        ForEach(ChartPalette.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                    }
                    DisclosureGroup("CPU panel core colors") {
                        CPUCoreColorControls(colors: layout.$cpuPanelCoreColors, fallback: layout.palette.colors.cpu)
                    }
                    DisclosureGroup("CPU panel graph colors") {
                        let palette = layout.palette.colors
                        MenuColorPicker(title: "CPU user time", option: .user,
                                       fallback: palette.cpu, colors: layout.$cpuPanelColors)
                        MenuColorPicker(title: "CPU system time", option: .system,
                                       fallback: palette.memory, colors: layout.$cpuPanelColors)
                        MenuColorPicker(title: "Unclassified CPU cores", option: .unclassifiedCore,
                                       fallback: palette.cpu, colors: layout.$cpuPanelColors)
                        Button("Reset CPU panel graph colors") { layout.cpuPanelColors = CPUPanelColors() }
                            .disabled(layout.cpuPanelColors.isEmpty)
                    }
                }
                .padding(.top, 6)
            }
            Divider()
            ClockSettings(layout: layout.$clocks, automaticSeconds: layout.$clockSeconds,
                          flashSeparators: layout.$flashClockSeparators)
            Divider()
            PanelAppLauncherSettings()
            Divider()
            DisclosureGroup("Fan modes by power source") {
                FanPowerSettings().padding(.top, 6)
            }
            Divider()
            DisclosureGroup("Screenshot and Pinning") {
                ScreenshotSettingsView(shortcuts: monitor.shortcuts).padding(.top, 6)
            }
            Divider()
            AlertEditor(model: monitor.alerts, snapshot: monitor.sample, accessories: connections.accessories,
                        drives: connections.drives, localAddresses: connections.addresses,
                        smartMonitoringEnabled: monitor.smartMonitoringEnabled,
                        recordedTemperatureNames: monitor.recordedTemperatureNames,
                        weatherLocation: monitor.weatherLocation, shortcuts: monitor.shortcuts)
            Divider()
            MonitoringFilterResetControls(volumes: layout.$volumeVisibility.hidden,
                                          sensors: layout.$sensorVisibility.hidden,
                                          interfaces: $interfaceVisibility.hidden)
            SettingsBackupControls(onChange: monitor.reloadSettings)
            DiagnosticReportControl(monitor: monitor)
            Button("Clear Recorded History…", action: confirmClearHistory)
            Divider()
            Button("Open Activity Monitor") {
                let url = URL(fileURLWithPath: "/System/Applications/Utilities/Activity Monitor.app")
                NSWorkspace.shared.open(url)
            }
            Button("Quit PulseDeck") { NSApplication.shared.terminate(nil) }.keyboardShortcut("q")
        }
    }

    private func rankingLimitPicker(_ title: LocalizedStringKey, selection: Binding<ProcessRankingLimit>) -> some View {
        Picker(title, selection: selection) {
            ForEach(ProcessRankingLimit.allCases, id: \.self) { limit in
                Text(limit.rawValue.formatted()).tag(limit)
            }
        }
    }

    private func diskSourcePicker(_ title: String, selection: Binding<String>) -> some View {
        let labels = monitor.diskLabels
        let connected = Set((monitor.sample?.disks ?? []).map(\.id))
        let ids = labels.keys.sorted {
            let comparison = labels[$0, default: ""].localizedStandardCompare(labels[$1, default: ""])
            return comparison == .orderedSame ? $0 < $1 : comparison == .orderedAscending
        }
        return Picker(title, selection: selection) {
            Text("All physical disks").tag("")
            ForEach(ids, id: \.self) { id in
                let label = labels[id, default: id]
                Text(connected.contains(id) ? label : label + " (disconnected)").tag(id)
            }
            let source = selection.wrappedValue
            if !source.isEmpty && labels[source] == nil {
                Text("Previous disk (unavailable)").tag(source)
            }
        }
    }

    private func networkActivitySourcePicker(selection: Binding<String>, forInternetStatus: Bool = false) -> some View {
        let active = Set((monitor.sample?.interfaces ?? []).filter(\.isUp).map(\.name))
        var choices = active.union(monitor.recordedInterfaceNames)
        let source = selection.wrappedValue
        if !source.isEmpty && source != NetworkMenuSource.primary { choices.insert(source) }
        let ordered = choices.sorted { $0.localizedStandardCompare($1) == .orderedAscending }
        return Picker(forInternetStatus ? LocalizedStringKey("Internet status source") : LocalizedStringKey("Network activity source"),
                      selection: selection) {
            Text(forInternetStatus ? LocalizedStringKey("Automatic") : LocalizedStringKey("Mac total")).tag("")
            Text("Primary interface").tag(NetworkMenuSource.primary)
            ForEach(ordered, id: \.self) { interface in
                Text(active.contains(interface) ? interface : interface + " (unavailable)").tag(interface)
            }
        }
    }

    @ViewBuilder private func cpuReadoutFields(display: Binding<CPUMenuDisplay>, usageMode: Binding<CPUUsageMode>,
                                               scope: Binding<CPUMenuScope>, showsBackground: Binding<Bool>) -> some View {
        Picker("CPU value", selection: display) {
            ForEach(CPUMenuDisplay.allCases) { Text(LocalizedStringKey($0.label)).tag($0) }
        }
        if display.wrappedValue.usesUsageMode {
            Picker("CPU usage shown", selection: usageMode) {
                ForEach(CPUUsageMode.allCases) { Text($0.rawValue).tag($0) }
            }
        }
        if display.wrappedValue.supportsGraphBackground {
            Toggle("Show graph background in light mode", isOn: showsBackground)
        }
        let scopes = CPUMenuScope.options(for: monitor.sample, selection: scope.wrappedValue)
        if scopes.count > 1 && display.wrappedValue.usesScope {
            Picker("CPU cores shown", selection: scope) {
                ForEach(scopes) { Text($0.label).tag($0) }
            }
        }
    }

    private func cpuHistoryWidthControl(_ width: Binding<Int>) -> some View {
        Stepper(value: width, in: CPUMenuHistorySample.widths, step: 4) {
            Text("CPU history graph width: \(width.wrappedValue) pt")
        }
    }

    private func cpuReadoutActions(_ id: UUID, items: [CPUMenuReadout], readouts: Binding<CPUMenuReadouts>) -> some View {
        HStack {
            Button("Move up", systemImage: "chevron.up") {
                readouts.wrappedValue.move(id, by: -1)
            }
            .disabled(items.first?.id == id)
            Button("Move down", systemImage: "chevron.down") {
                readouts.wrappedValue.move(id, by: 1)
            }
            .disabled(items.last?.id == id)
            Button("Remove CPU readout", systemImage: "minus.circle") {
                readouts.wrappedValue.items.removeAll { $0.id == id }
            }
        }
        .buttonStyle(.borderless)
    }

    private func networkValuePicker(_ display: Binding<NetworkDisplay>) -> some View {
        Picker("Network value", selection: display) {
            ForEach(NetworkDisplay.allCases, id: \.self) { Text(LocalizedStringKey($0.rawValue)).tag($0) }
        }
    }

    @ViewBuilder private func networkReadoutControls(_ layout: MenuLayout) -> some View {
        let items = layout.networkReadouts.items
        if items.isEmpty {
            networkValuePicker(layout.$networkDisplay)
        } else {
            ForEach(layout.$networkReadouts.items) { readout in
                let id = readout.wrappedValue.id
                VStack(alignment: .leading, spacing: 6) {
                    networkValuePicker(readout.display)
                    HStack {
                        Button("Move up", systemImage: "chevron.up") {
                            layout.networkReadouts.move(id, by: -1)
                        }
                        .disabled(items.first?.id == id)
                        Button("Move down", systemImage: "chevron.down") {
                            layout.networkReadouts.move(id, by: 1)
                        }
                        .disabled(items.last?.id == id)
                        Button("Remove network readout", systemImage: "minus.circle") {
                            var updated = layout.networkReadouts
                            updated.items.removeAll { $0.id == id }
                            if updated.items.count == 1, let only = updated.items.first {
                                layout.networkDisplay = only.display
                                updated = NetworkMenuReadouts()
                            }
                            layout.networkReadouts = updated
                        }
                    }
                    .buttonStyle(.borderless)
                }
            }
        }
        Button("Add network readout", systemImage: "plus.circle") {
            layout.networkReadouts.add(beside: layout.networkDisplay)
        }
        .buttonStyle(.borderless)
    }

    private func menuBarAppearance(_ layout: MenuLayout, metrics: Set<MenuMetric>) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Picker("Menu bar display", selection: layout.$statusStyle) {
                ForEach(StatusStyle.allCases, id: \.self) { Text($0.rawValue).tag($0) }
            }
            DisclosureGroup("Font by menu bar item") {
                MenuBarMetricTypographyControls(metrics: MenuMetric.allCases.filter(metrics.contains),
                                                 shared: layout.menuBarTypography, overrides: layout.$metricTypography)
            }
            if metrics.contains(.clock) {
                Toggle("Show Moon phase with Clock", isOn: layout.$clockMoonPhase)
                    .help("The illuminated side is oriented for the location selected in Places.")
            }
            if metrics.contains(.astronomy) {
                Toggle("Show Moon phase for Astronomy", isOn: layout.$astronomyMoonPhase)
                    .help("Uses the selected Places location and shows illumination in value mode.")
            }
            if metrics.contains(.weather) {
                Picker("Weather value", selection: layout.$weatherMenuValue) {
                    ForEach(WeatherMenuValue.allCases) { Text(LocalizedStringKey($0.rawValue)).tag($0) }
                }
                Toggle("Show weather temperature decimals", isOn: layout.$showWeatherTemperatureDecimals)
            }
            if metrics.contains(.cpu) {
                let items = layout.cpuReadouts.items
                if items.isEmpty {
                    cpuReadoutFields(display: layout.$cpuDisplay, usageMode: layout.$cpuUsageMode,
                                     scope: layout.$cpuScope, showsBackground: layout.$cpuShowsBackground)
                    if layout.cpuDisplay == .history {
                        cpuHistoryWidthControl(Binding(get: { layout.cpuHistoryWidth }, set: { layout.cpuHistoryWidth = $0 }))
                    }
                } else {
                    ForEach(layout.$cpuReadouts.items) { readout in
                        VStack(alignment: .leading, spacing: 6) {
                            cpuReadoutFields(display: readout.display, usageMode: readout.usageMode,
                                             scope: readout.scope, showsBackground: readout.showsBackground)
                            if readout.wrappedValue.display == .history {
                                cpuHistoryWidthControl(readout.historyWidth)
                            }
                            cpuReadoutActions(readout.wrappedValue.id, items: items, readouts: layout.$cpuReadouts)
                        }
                    }
                }
                Button("Add CPU readout") {
                    layout.cpuReadouts.add(beside: layout.legacyCPUReadout)
                }
                if (items.isEmpty ? layout.cpuDisplay.colorsByCoreType(scope: layout.cpuScope)
                    : items.contains { $0.display.colorsByCoreType(scope: $0.scope) }) {
                    Toggle("Color CPU graphs by core type",
                           isOn: layout.$distinguishCoreTypes)
                    if layout.distinguishCoreTypes {
                        DisclosureGroup("CPU core colors") {
                            CPUCoreColorControls(colors: layout.$cpuCoreColors)
                        }
                    }
                }
            }
            if metrics.contains(.gpu) {
                Picker("GPU value", selection: layout.$gpuDisplay) {
                    ForEach(GPUMenuDisplay.allCases, id: \.self) { Text(LocalizedStringKey($0.rawValue)).tag($0) }
                }
                if layout.gpuDisplay == .history {
                    Toggle("Show GPU graph background in light mode", isOn: layout.graphBackground(.gpuHistory))
                }
            }
            if metrics.contains(.gpuMemory) {
                Picker("GPU memory value", selection: layout.$graphicsMemoryDisplay) {
                    ForEach(GraphicsMemoryMenuDisplay.allCases, id: \.self) { Text(LocalizedStringKey($0.rawValue)).tag($0) }
                }
                GraphicsMemorySourcePicker(names: monitor.recordedGraphicsNames, selection: layout.$graphicsMemorySource)
                if layout.graphicsMemoryDisplay == .history {
                    Toggle("Show GPU memory graph background in light mode",
                           isOn: layout.graphBackground(.gpuMemoryHistory))
                }
            }
            if (metrics.contains(.gpu) && layout.gpuDisplay == .history) ||
               (metrics.contains(.gpuMemory) && layout.graphicsMemoryDisplay == .history) {
                Stepper(value: Binding(get: { layout.graphicsHistoryWidth }, set: { layout.graphicsHistoryWidth = $0 }),
                        in: GraphicsMenuHistorySample.widths, step: 4) {
                    Text("GPU history graph width: \(layout.graphicsHistoryWidth) pt")
                }
            }
            if metrics.contains(.memory) {
                Picker("Memory value", selection: Binding(get: { layout.memoryDisplay },
                                                         set: { layout.memoryDisplay = $0 })) {
                    ForEach(MemoryMenuDisplay.allCases) { Text(LocalizedStringKey($0.rawValue)).tag($0) }
                }
                if layout.memoryDisplay == .usedAndFree {
                    Toggle("Show used and available labels", isOn: layout.$memoryUsedFreeLabels)
                } else if layout.memoryDisplay == .pagingHistory {
                    Toggle("Show paging graph background in light mode", isOn: layout.graphBackground(.memoryPaging))
                } else if layout.memoryDisplay == .pagingDots {
                    MemoryPagingColorControls(scheme: .light, theme: appearance.light, palette: layout.palette,
                                              colors: layout.$memoryPagingColors)
                    MemoryPagingColorControls(scheme: .dark, theme: appearance.dark, palette: layout.palette,
                                              colors: layout.$memoryPagingColors)
                    Button("Reset paging colors") { layout.memoryPagingColors = MemoryPagingColors() }
                        .disabled(layout.memoryPagingColors.isEmpty)
                    Toggle("Show paging dots background in light mode", isOn: layout.graphBackground(.memoryPagingDots))
                } else if layout.memoryDisplay.usesMemoryHistory {
                    Stepper(value: Binding(get: { layout.memoryHistoryWidth }, set: { layout.memoryHistoryWidth = $0 }),
                            in: MemoryMenuDisplay.historyWidths, step: 4) {
                        Text("Memory history graph width: \(layout.memoryHistoryWidth) pt")
                    }
                }
            }
            if metrics.contains(.disk) {
                Picker("Disk value", selection: layout.$diskDisplay) {
                    ForEach(DiskDisplay.allCases, id: \.self) { Text(LocalizedStringKey($0.label)).tag($0) }
                }
                if layout.diskDisplay.usesActivity {
                    diskSourcePicker("Disk activity source", selection: layout.$diskActivitySource)
                } else {
                    MenuVolumeOptions(volumes: monitor.sample?.volumes ?? [], selection: layout.$diskCapacityVolumes)
                    Toggle("Include reclaimable space in available capacity", isOn: layout.$includeReclaimableSpace)
                        .help("Use the volume’s available capacity estimate for important files when macOS provides it.")
                }
                if layout.diskDisplay == .activity {
                    Picker("Disk activity layout", selection: layout.$diskGraphStyle) {
                        ForEach(TransferMenuGraphStyle.allCases, id: \.self) { Text(LocalizedStringKey($0.rawValue)).tag($0) }
                    }
                    Toggle("Show disk activity graph background in light mode",
                           isOn: layout.graphBackground(.diskActivity))
                    TransferHistoryGraphSettings(widthOverride: layout.$diskHistoryWidthOverride,
                                                 colors: layout.$diskHistoryColors, palette: layout.palette,
                                                 incomingTitle: "Read color", outgoingTitle: "Write color")
                } else if let indicator = layout.diskDisplay.activityIndicator {
                    Toggle("Show activity indicator background in light mode",
                           isOn: layout.graphBackground(indicator.diskBackground))
                    TransferIndicatorSettings(threshold: layout.$diskActivityThreshold,
                                              colors: layout.diskIndicatorColors(indicator), palette: layout.palette,
                                              incomingTitle: "Read color", outgoingTitle: "Write color")
                } else if layout.diskDisplay.usesActivity {
                    Toggle("Show read and write labels", isOn: layout.$diskRateLabels)
                } else if layout.diskDisplay == .usedAndFree {
                    Toggle("Show used and available labels", isOn: layout.$diskCapacityLabels)
                }
            }
            if metrics.contains(.network) {
                let displays = layout.networkDisplays
                networkReadoutControls(layout)
                if displays.contains(.activity) {
                    Picker("Network activity layout", selection: layout.$networkGraphStyle) {
                        ForEach(TransferMenuGraphStyle.allCases, id: \.self) { Text(LocalizedStringKey($0.rawValue)).tag($0) }
                    }
                    Toggle("Show network activity graph background in light mode",
                           isOn: layout.graphBackground(.networkActivity))
                    TransferHistoryGraphSettings(widthOverride: layout.$networkHistoryWidthOverride,
                                                 colors: layout.$networkHistoryColors, palette: layout.palette,
                                                 incomingTitle: "Download color", outgoingTitle: "Upload color")
                }
                let indicators = [NetworkDisplay.activityArrows, .activityDots].filter(displays.contains)
                ForEach(indicators.compactMap(\.activityIndicator), id: \.self) { indicator in
                    Toggle("Show activity indicator background in light mode",
                           isOn: layout.graphBackground(indicator.networkBackground))
                    TransferIndicatorSettings(threshold: layout.$networkActivityThreshold,
                                              colors: layout.networkIndicatorColors(indicator), palette: layout.palette,
                                              incomingTitle: "Download color", outgoingTitle: "Upload color")
                }
                if displays.contains(where: \.showsRate) {
                    networkActivitySourcePicker(selection: layout.$networkActivitySource)
                    Picker("Network menu rate unit", selection: layout.$networkRateUnit) {
                        ForEach(NetworkRateUnit.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                    }
                    Picker("Megabit and megabyte decimal places", selection: layout.$networkRatePrecision) {
                        ForEach(NetworkRatePrecision.allCases) { Text($0.rawValue).tag($0) }
                    }
                }
                if displays.contains(where: { $0.showsRate && $0 != .activity && $0.activityIndicator == nil }) {
                    Picker("Network rate unit length", selection: layout.$networkRateUnitLength) {
                        ForEach(NetworkRateUnitLength.allCases) { Text(LocalizedStringKey($0.rawValue)).tag($0) }
                    }
                    Toggle("Show download and upload arrows", isOn: layout.$networkRateArrows)
                }
                if displays.contains(where: \.usesPing) {
                    NetworkPingTargetField(target: layout.$networkPingTarget)
                }
                let colorRoles = NetworkMenuTextRole.allCases.filter { role in
                    displays.contains { $0.textColorRoles.contains(role) }
                }
                if !colorRoles.isEmpty {
                    NetworkMenuTextColorSettings(roles: colorRoles, colors: layout.$networkTextColors)
                }
                if displays.contains(where: \.usesInternetStatus) {
                    networkActivitySourcePicker(selection: layout.$networkActivitySource, forInternetStatus: true)
                    InternetStatusDotSettings(appearance: layout.$internetStatusAppearance)
                }
                if displays.contains(where: \.usesWiFi) {
                    WiFiMenuPermission()
                    ForEach(NetworkDisplay.allCases.filter { $0.usesWiFi && displays.contains($0) }, id: \.self) { display in
                        if displays.contains(.wifiName) && displays.contains(.wifiLabelAndName) {
                            Text(LocalizedStringKey(display.rawValue)).font(.subheadline)
                        }
                        WiFiMenuColorSettings(display: display, colors: layout.$wifiMenuColors)
                    }
                }
                if displays.contains(.vpnStatus) {
                    VPNIndicatorSettings(visibility: layout.$vpnVisibility)
                }
                if displays.contains(.publicIPCountry) {
                    publicIPFamilyPicker
                    Toggle("Show flag only while VPN is connected", isOn: layout.$countryFlagVPNOnly)
                }
            }
            if metrics.contains(.temperature) {
                Picker("Temperature value", selection: layout.$temperatureDisplay) {
                    ForEach(TemperatureMenuDisplay.allCases, id: \.self) { Text(LocalizedStringKey($0.rawValue)).tag($0) }
                }
                sensorMenuPicker(.temperature, selection: layout.$temperatureSensor)
                sensorTemperatureUnitPicker
            }
            if metrics.contains(.fan) {
                sensorMenuPicker(.fan, selection: layout.$fanSensor)
            }
            if metrics.contains(.battery) {
                if layout.accessoryBatteries.hasMenuItems {
                    Toggle("Show Mac battery or power source", isOn: layout.$showMacBattery)
                }
                Picker("Battery display", selection: layout.$batteryDisplay) {
                    ForEach(BatteryMenuStyle.allCases, id: \.self) { Text(LocalizedStringKey($0.rawValue)).tag($0) }
                }
                Toggle("Show battery power source", isOn: layout.$batteryState)
                Toggle("Customize battery states", isOn: layout.$customizeBatteryStates)
                if layout.customizeBatteryStates {
                    batteryMenuControls(.discharging, style: layout.$dischargingStyle, value: layout.$dischargingValue)
                    batteryMenuControls(.charging, style: layout.$chargingStyle, value: layout.$chargingValue)
                    batteryMenuControls(.charged, style: layout.$chargedStyle)
                }
                let chargeDisplays = layout.customizeBatteryStates
                    ? [layout.batteryDisplay, layout.dischargingStyle, layout.chargingStyle, layout.chargedStyle]
                    : [layout.batteryDisplay]
                let drainingDisplay = layout.customizeBatteryStates && layout.dischargingStyle != .automatic
                    ? layout.dischargingStyle : layout.batteryDisplay
                if drainingDisplay == .horizontalGraph {
                    MenuColorPicker(title: "Low battery bar color", option: .horizontalLow, fallback: .red,
                                    colors: layout.$batteryMenuColors)
                }
                if chargeDisplays.contains(.verticalGraph) {
                    Toggle("Show vertical battery bar background in light mode", isOn: layout.graphBackground(.batteryVertical))
                }
                if chargeDisplays.contains(.ringGraph) {
                    Toggle("Show battery ring background in light mode", isOn: layout.graphBackground(.batteryRing))
                }
                if chargeDisplays.contains(.pieGraph) {
                    Toggle("Show battery pie background in light mode", isOn: layout.graphBackground(.batteryPie))
                }
                AccessoryBatteryMenuControls(readings: connections.accessories, selection: layout.$accessoryBatteries)
                if layout.accessoryBatteries.standaloneEntries(readings: connections.accessories)
                    .contains(where: { $0.source.display == .verticalGraph }) {
                    Toggle("Show Bluetooth charge bar background in light mode", isOn: layout.graphBackground(.bluetoothBatteryVertical))
                }
                if layout.accessoryBatteries.pairs.contains(where: { $0.showsVerticalBars == true }) {
                    Toggle("Show paired charge bars background in light mode", isOn: layout.graphBackground(.pairedBatteryVertical))
                }
            }
        }
    }

    private func confirmClearHistory() {
        NSApp.activate(ignoringOtherApps: true)
        let alert = NSAlert()
        alert.messageText = "Clear recorded history?"
        alert.informativeText = "This permanently removes saved charts and their readings. New readings will appear as PulseDeck samples your Mac."
        alert.alertStyle = .warning
        alert.addButton(withTitle: "Cancel")
        alert.addButton(withTitle: "Clear History").hasDestructiveAction = true
        guard alert.runModal() == .alertSecondButtonReturn else { return }
        do {
            if try !monitor.clearHistory() {
                let notice = NSAlert()
                notice.messageText = "History cleared. File cleanup is pending."
                notice.informativeText = "PulseDeck will retry deleting the old history files when it next saves or opens history."
                notice.runModal()
            }
        } catch {
            NSAlert(error: error).runModal()
        }
    }

    private func sensorMenuPicker(_ metric: MenuMetric, selection: Binding<String>) -> some View {
        let readings = monitor.sample?.sensors.filter { $0.category == metric.sensorKind } ?? []
        let available = Set(readings.map(\.name))
        let saved = selection.wrappedValue
        return Picker(metric.rawValue + " sensor", selection: selection) {
            Text("Highest reading").tag("")
            ForEach(available.sorted(), id: \.self) { Text($0).tag($0) }
            if !saved.isEmpty && !available.contains(saved) {
                Text(saved + " (unavailable)").tag(saved)
            }
        }
    }

    private func batteryMenuControls(_ phase: BatteryMenuPhase, style: Binding<BatteryMenuStyle>,
                                     value: Binding<BatteryMenuValue>? = nil) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            Picker(phase.rawValue + " display", selection: style) {
                ForEach(BatteryMenuStyle.allCases, id: \.self) {
                    Text(LocalizedStringKey($0 == .automatic ? "Use battery display" : $0.rawValue)).tag($0)
                }
            }
            let resolved = style.wrappedValue == .automatic ? layout.batteryDisplay : style.wrappedValue
            if let value, resolved != .icon, resolved != .horizontalGraph {
                Picker(phase.rawValue + " value", selection: value) {
                    ForEach(BatteryMenuValue.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                }
            }
        }
    }

    private var sensorTemperatureUnitPicker: some View {
        Picker("Hardware temperature unit", selection: layout.$sensorTemperatureUnit) {
            ForEach(TemperatureUnit.allCases) { Text(LocalizedStringKey($0.label)).tag($0) }
        }
    }

    private func measurement(_ value: Double?, _ unit: String) -> String {
        value.map { $0.formatted(.number.precision(.fractionLength(1))) + " " + unit } ?? "—"
    }

    private func processValue(_ row: ProcessRow, sample: Snapshot, metric: ProcessSort) -> String {
        switch metric {
        case .cpu: return percent(cpuScale.fraction(row.cpu, logicalCores: sample.cores.count))
        case .memory: return processMemoryDisplay.label(used: row.memory, total: sample.totalMemory)
        case .disk, .diskAutomatic: return rateLabel(row.read) + " R  " + rateLabel(row.write) + " W"
        case .diskRead: return rateLabel(row.read)
        case .diskWrite: return rateLabel(row.write)
        case .wakeups: return row.wakeups.map { $0.formatted(.number.precision(.fractionLength(1))) + "/s" } ?? "—"
        case .cpuPower: return processPowerLabel(row.cpuPowerWatts)
        case .energyImpact: return processEnergyImpactLabel(row.energyImpact)
        }
    }

    private func tile(_ title: LocalizedStringKey, _ value: String) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title).font(.caption).foregroundStyle(.secondary)
            Text(value).font(.title3.weight(.semibold)).monospacedDigit()
        }
        .padding(9)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.quaternary.opacity(0.55), in: RoundedRectangle(cornerRadius: 8))
    }

    private func detail(_ title: LocalizedStringKey, _ value: String) -> some View {
        detailRow(Text(title), value, flag: nil)
    }

    private func detail(verbatim title: String, _ value: String, flag: String? = nil) -> some View {
        detailRow(Text(verbatim: title), value, flag: flag)
    }

    private func detailRow(_ title: Text, _ value: String, flag: String?) -> some View {
        HStack {
            HStack(spacing: 5) {
                if let flag { Text(flag).accessibilityHidden(true) }
                title
            }
            Spacer()
            Text(value).monospacedDigit().foregroundStyle(.secondary)
        }
    }
}

func percent(_ value: Double?) -> String {
    value.map { $0.formatted(.percent.precision(.fractionLength(0))) } ?? "—"
}

private func historyCapacity(_ value: Double) -> String {
    guard value >= 0, value < Double(UInt64.max) else { return "—" }
    return value == 0 ? "0 B" : bytes(UInt64(value))
}

func bytes(_ value: UInt64?) -> String {
    value.map { ByteCountFormatter.string(fromByteCount: Int64(clamping: $0), countStyle: .memory) } ?? "—"
}

func rateLabel(_ value: Double?) -> String {
    guard let value, value.isFinite, value < Double(UInt64.max) else { return "—" }
    return bytes(UInt64(max(0, value))) + "/s"
}

private func operationRate(_ value: Double?) -> String {
    value.map { $0.formatted(.number.precision(.fractionLength(0...1))) + " ops/s" } ?? "—"
}
