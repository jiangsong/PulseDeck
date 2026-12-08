import SwiftUI

enum MenuMetric: String, CaseIterable, Identifiable {
    case cpu = "CPU", gpu = "GPU", gpuMemory = "GPU memory", memory = "Memory", disk = "Disk"
    case network = "Network", battery = "Battery", temperature = "Temperature", fan = "Fan speed"
    case clock = "Clock", weather = "Weather", astronomy = "Astronomy"

    var id: Self { self }

    var symbol: String {
        switch self {
        case .cpu: return "cpu"
        case .gpu: return "display"
        case .gpuMemory: return "memorychip.fill"
        case .memory: return "memorychip"
        case .disk: return "internaldrive"
        case .network: return "network"
        case .battery: return "battery.75percent"
        case .temperature: return "thermometer.medium"
        case .fan: return "fan"
        case .clock: return "clock"
        case .weather: return "cloud.sun"
        case .astronomy: return "moon.stars"
        }
    }

    var sensorKind: SensorKind? {
        switch self {
        case .temperature: return .temperature
        case .fan: return .fan
        default: return nil
        }
    }

    static func ordered(_ stored: String) -> [Self] {
        var seen: Set<Self> = []
        return stored.split(separator: ",").compactMap { part in
            guard let metric = Self(rawValue: String(part)), seen.insert(metric).inserted else { return nil }
            return metric
        }
    }
}

enum MenuGraph: String, CaseIterable {
    case gpuHistory, gpuMemoryHistory, memoryPaging, memoryPagingDots, diskActivity, networkActivity
    case diskActivityArrows, diskActivityDots, networkActivityArrows, networkActivityDots
    case batteryVertical, batteryRing, batteryPie, bluetoothBatteryVertical, pairedBatteryVertical
}

struct MenuGraphBackgrounds: RawRepresentable {
    static let defaultsKey = "PulseDeck.MenuBar.graphBackgrounds"

    private var hidden: Set<MenuGraph> = []

    init() {}

    init?(rawValue: String) {
        guard !rawValue.isEmpty else { return }
        let names = rawValue.split(separator: ",", omittingEmptySubsequences: false)
        let modes = names.compactMap { MenuGraph(rawValue: String($0)) }
        guard modes.count == names.count, Set(modes).count == modes.count else { return nil }
        hidden = Set(modes)
    }

    var rawValue: String { hidden.map(\.rawValue).sorted().joined(separator: ",") }

    subscript(mode: MenuGraph) -> Bool {
        get { !hidden.contains(mode) }
        set {
            if newValue { hidden.remove(mode) } else { hidden.insert(mode) }
        }
    }
}

struct SensorVisibility: RawRepresentable {
    var hidden: Set<String> = []

    init() {}

    init?(rawValue: String) {
        guard let names = try? JSONDecoder().decode([String].self, from: Data(rawValue.utf8)) else { return nil }
        hidden = Set(names)
    }

    var rawValue: String {
        guard let encoded = try? JSONEncoder().encode(hidden.sorted()) else { return "[]" }
        return String(decoding: encoded, as: UTF8.self)
    }

    func visible(_ readings: [Sensor]) -> [Sensor] {
        readings.filter { !hidden.contains($0.name) }
    }
}

enum SensorPreferences {
    static let temperatureUnitKey = "PulseDeck.Sensors.temperatureUnit"
    static let frequencyMonitoringKey = "PulseDeck.Sensors.frequencyMonitoring"

    static func frequencyMonitoringEnabled(in defaults: UserDefaults) -> Bool {
        defaults.object(forKey: frequencyMonitoringKey) as? Bool ?? true
    }
}

enum StatusStyle: String, CaseIterable {
    case iconAndValue = "Icon and value", value = "Value only", icon = "Icon only"
}

enum MenuBarSpacing: String, CaseIterable {
    static let defaultsKey = "PulseDeck.MenuBar.spacing"

    case standard = "Standard", compact = "Compact"

    var horizontalPadding: CGFloat { self == .compact ? 1 : 4 }
}

enum CombinedMenuBarEntry: Identifiable {
    case metric(MenuMetric)
    case spacer(UUID, Int)

    static let spacerWidths = 1...48
    static let defaultSpacerWidth = 8

    init?(token: String) {
        if let metric = MenuMetric(rawValue: token) {
            self = .metric(metric)
            return
        }
        let parts = token.split(separator: ":", omittingEmptySubsequences: false)
        guard parts.count == 3, parts[0] == "Spacer", let id = UUID(uuidString: String(parts[1])),
              let width = Int(parts[2]), Self.spacerWidths.contains(width) else { return nil }
        self = .spacer(id, width)
    }

    var id: String {
        switch self {
        case .metric(let metric): metric.rawValue
        case .spacer(let id, _): id.uuidString
        }
    }

    var token: String {
        switch self {
        case .metric(let metric): metric.rawValue
        case .spacer(let id, let width): "Spacer:\(id.uuidString):\(width)"
        }
    }

    var metric: MenuMetric? {
        if case .metric(let metric) = self { return metric }
        return nil
    }

    static func ordered(_ stored: String) -> [Self] {
        var seen = Set<String>()
        return stored.split(separator: ",").compactMap { part in
            guard let item = Self(token: String(part)), seen.insert(item.id).inserted else { return nil }
            return item
        }
    }
}

enum BatteryMenuStyle: String, CaseIterable {
    static let defaultsKey = "menuBatteryDisplay"

    case automatic = "Use menu bar setting"
    case iconAndValue = "Icon and value", value = "Value only", icon = "Icon only"
    case stackedValue = "Label and value", stackedBar = "Label and charge bar", gauge = "Charge gauge"
    case horizontalGraph = "Horizontal charge bar"
    case horizontalGraphWithValue = "Horizontal charge bar and value"
    case verticalGraph = "Vertical charge bar", ringGraph = "Charge ring", pieGraph = "Charge pie"

    var graph: BatteryChargeGraphStyle? {
        switch self {
        case .verticalGraph: return .vertical
        case .ringGraph: return .ring
        case .pieGraph: return .pie
        default: return nil
        }
    }

    var graphBackground: MenuGraph? {
        switch self {
        case .verticalGraph: return .batteryVertical
        case .ringGraph: return .batteryRing
        case .pieGraph: return .batteryPie
        default: return nil
        }
    }

    func resolved(fallback: StatusStyle) -> StatusStyle {
        switch self {
        case .automatic: return fallback
        case .iconAndValue: return .iconAndValue
        case .icon: return .icon
        case .value, .stackedValue, .stackedBar, .gauge, .horizontalGraph, .horizontalGraphWithValue,
             .verticalGraph, .ringGraph, .pieGraph: return .value
        }
    }
}

enum BatteryMenuValue: String, CaseIterable {
    case percentage = "Percentage", time = "Time estimate", both = "Percentage and time"

    func text(for battery: Battery, percentage: String) -> String {
        guard self != .percentage, let minutes = battery.minutesRemaining, minutes >= 0 else { return percentage }
        let hours = minutes / 60
        let rest = minutes % 60
        let time = hours > 0 ? "\(hours)h \(rest)m" : "\(rest)m"
        return self == .time ? time : "\(percentage) · \(time)"
    }
}

enum BatteryMenuPhase: String, CaseIterable {
    case discharging = "Discharging", charging = "Charging", charged = "Charged"

    init?(_ battery: Battery) {
        guard battery.isOnline, !battery.isChargingOnHold else { return nil }
        if battery.charging { self = .charging }
        else if battery.isDraining { self = .discharging }
        else if battery.isCharged == true { self = .charged }
        else { return nil }
    }
}

enum DiskDisplay: String, CaseIterable {
    static let activitySourceKey = "menuDiskActivitySource"
    static let rateLabelsKey = "PulseDeck.MenuBar.Disk.rateLabels"
    static let capacityLabelsKey = "PulseDeck.MenuBar.Disk.capacityLabels"

    case read = "Read rate", write = "Write rate", both = "Read and write rates"
    case stackedRates = "Stacked read and write rates"
    case free = "Startup disk free", used = "Startup disk used"
    case usedAndFree = "Used and available capacity", usedPercentage = "Used capacity percentage"
    case capacityBar = "Volume name and capacity bar"
    case activity = "Activity graph"
    case activityArrows = "Activity arrows", activityDots = "Activity dots"

    var activityIndicator: TransferActivityIndicatorStyle? {
        switch self {
        case .activityArrows: return .arrows
        case .activityDots: return .dots
        default: return nil
        }
    }

    var usesCustomCapacityStatus: Bool { self == .usedAndFree || self == .capacityBar }

    var usesActivity: Bool {
        switch self {
        case .read, .write, .both, .stackedRates, .activity, .activityArrows, .activityDots: return true
        case .free, .used, .usedAndFree, .usedPercentage, .capacityBar: return false
        }
    }

    var label: String {
        switch self {
        case .free: return "Free capacity"
        case .used: return "Used capacity"
        default: return rawValue
        }
    }

    func activityText(_ activity: DiskActivity?, showLabels: Bool = true) -> String {
        let read = rateLabel(activity?.read) + (showLabels ? " R" : "")
        let write = rateLabel(activity?.write) + (showLabels ? " W" : "")
        switch self {
        case .read: return read
        case .write: return write
        default: return read + "  " + write
        }
    }
}

enum GPUMenuDisplay: String, CaseIterable {
    static let defaultsKey = "menuGPUDisplay"

    case utilization = "Utilization", active = "Active display GPU", both = "Utilization and active GPU"
    case frameRate = "Frame rate", labeledFrameRate = "Frame rate and label"
    case icon = "GPU icon"
    case labeledValue = "Label and value", labeledBar = "Label and bar"
    case history = "History graph"

    func title(utilization: Double?, display: DisplayGraphics?, frameRate: Double? = nil) -> String {
        let usage = percent(utilization)
        switch self {
        case .utilization, .icon, .labeledValue, .labeledBar, .history: return "GPU " + usage
        case .active: return "GPU " + (display?.abbreviation ?? "—")
        case .both:
            return "GPU " + usage + (display?.abbreviation.map { " · " + $0 } ?? "")
        case .frameRate, .labeledFrameRate:
            return WindowServerFrameRate.text(frameRate)
        }
    }

    func accessibilityTitle(utilization: Double?, display: DisplayGraphics?, frameRate: Double? = nil) -> String? {
        switch self {
        case .utilization, .icon, .labeledValue, .labeledBar, .history: return nil
        case .active: return display?.name ?? "Active display GPU unavailable"
        case .both:
            return percent(utilization) + ", " + (display?.name ?? "active display GPU unavailable")
        case .frameRate, .labeledFrameRate:
            let value = WindowServerFrameRate.text(frameRate)
            return value == "—" ? "WindowServer frame rate unavailable" : value + " frames per second"
        }
    }
}

enum TemperatureMenuDisplay: String, CaseIterable {
    static let defaultsKey = "PulseDeck.MenuBar.temperatureDisplay"

    case reading = "Temperature reading", icon = "Thermometer icon"
}

enum NetworkDisplay: String, CaseIterable, Codable {
    static let defaultsKey = "menuNetworkDisplay"
    static let arrowsKey = "PulseDeck.MenuBar.Network.rateArrows"
    static let countryFlagVPNOnlyKey = "PulseDeck.MenuBar.Network.countryFlagVPNOnly"

    case download = "Download", upload = "Upload", both = "Download and upload", activity = "Activity graph"
    case activityArrows = "Activity arrows", activityDots = "Activity dots"
    case stackedRates = "Stacked download and upload"
    case ping = "Ping", pingAndStatus = "Ping and Internet status", wifiName = "Wi-Fi network name"
    case wifiLabelAndName = "Wi-Fi label and network name"
    case internetStatusDot = "Internet status dot"
    case interfaceIcon = "Interface icon", vpnStatus = "VPN status", publicIPCountry = "Public IP country flag"
    case label = "Network label"

    var usesPing: Bool { self == .ping || self == .pingAndStatus }
    var usesWiFi: Bool { self == .wifiName || self == .wifiLabelAndName }
    var usesInternetStatus: Bool { self == .internetStatusDot || self == .pingAndStatus }
    var usesIndicator: Bool {
        self == .interfaceIcon || self == .vpnStatus || self == .publicIPCountry || self == .internetStatusDot
    }
    var showsRate: Bool { !usesPing && !usesWiFi && !usesIndicator && self != .label }

    var activityIndicator: TransferActivityIndicatorStyle? {
        switch self {
        case .activityArrows: return .arrows
        case .activityDots: return .dots
        default: return nil
        }
    }
}

struct NetworkMenuReadout: Codable, Equatable, Identifiable {
    var id = UUID()
    var display: NetworkDisplay
}

struct NetworkMenuReadouts: RawRepresentable, Equatable {
    static let defaultsKey = "PulseDeck.MenuBar.Network.readouts"
    var items: [NetworkMenuReadout] = []

    init() {}

    init?(rawValue: String) {
        guard let items = try? JSONDecoder().decode([NetworkMenuReadout].self, from: Data(rawValue.utf8)),
              Set(items.map(\.id)).count == items.count else { return nil }
        self.items = items
    }

    var rawValue: String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return (try? encoder.encode(items)).map { String(decoding: $0, as: UTF8.self) } ?? "[]"
    }

    mutating func add(beside legacy: NetworkDisplay) {
        if items.isEmpty { items.append(NetworkMenuReadout(display: legacy)) }
        let display = NetworkDisplay.allCases.first { candidate in !items.contains { $0.display == candidate } }
        items.append(NetworkMenuReadout(display: display ?? .download))
    }

    mutating func move(_ id: UUID, by offset: Int) {
        guard let index = items.firstIndex(where: { $0.id == id }),
              items.indices.contains(index + offset) else { return }
        items.swapAt(index, index + offset)
    }
}

enum NetworkRatePrecision: String, CaseIterable, Identifiable {
    static let defaultsKey = "menuNetworkRatePrecision"

    case automatic = "Automatic", zero = "0", one = "1", two = "2"

    var id: Self { self }
    var digits: Int? { Int(rawValue) }
}

enum NetworkRateUnitLength: String, CaseIterable, Identifiable {
    static let defaultsKey = "menuNetworkRateUnitLength"

    case full = "Full (MB/s)"
    case abbreviated = "Abbreviated (MB)"
    case scaleOnly = "Scale only (M)"

    var id: Self { self }

    func format(_ fullRate: String) -> String {
        guard self != .full, fullRate.hasSuffix("/s") else { return fullRate }
        let rate = fullRate.dropLast(2)
        guard self == .scaleOnly, let unit = rate.last, unit == "B" || unit == "b",
              let scale = rate.dropLast().last, "kKMGTPEZY".contains(scale) else { return String(rate) }
        return String(rate.dropLast())
    }
}

enum NetworkRateUnit: String, CaseIterable {
    static let defaultsKey = "menuNetworkRateUnit"

    case bytes = "Bytes per second", bits = "Bits per second"
    case megabytes = "Fixed MB/s", megabits = "Fixed Mb/s"

    func label(_ bytesPerSecond: Double?, precision: NetworkRatePrecision = .automatic) -> String {
        guard let bytesPerSecond, bytesPerSecond.isFinite,
              bytesPerSecond >= 0, bytesPerSecond < Double(UInt64.max) else { return "—" }
        switch self {
        case .bytes:
            if precision.digits != nil, (1e6..<1e9).contains(bytesPerSecond) {
                return formatMegas(bytesPerSecond / 1e6, suffix: "MB/s", precision: precision)
            }
            return rateLabel(bytesPerSecond)
        case .megabytes: return formatMegas(bytesPerSecond / 1e6, suffix: "MB/s", precision: precision)
        case .megabits: return formatMegas(bytesPerSecond * 8 / 1e6, suffix: "Mb/s", precision: precision)
        case .bits: break
        }
        let bits = bytesPerSecond * 8
        let scales: [(Double, String)] = [(1e12, "Tb/s"), (1e9, "Gb/s"), (1e6, "Mb/s"), (1e3, "kb/s")]
        let (factor, suffix) = scales.first { bits >= $0.0 } ?? (1, "b/s")
        if factor == 1e6, precision.digits != nil {
            return formatMegas(bits / factor, suffix: suffix, precision: precision)
        }
        return (bits / factor).formatted(.number.precision(.fractionLength(0...1))) + " " + suffix
    }

    private func formatMegas(_ rate: Double, suffix: String, precision: NetworkRatePrecision) -> String {
        let fraction = precision.digits.map { NumberFormatStyleConfiguration.Precision.fractionLength($0) }
            ?? .fractionLength(0...2)
        return rate.formatted(.number.precision(fraction)) + " " + suffix
    }
}

enum ChartPalette: String, CaseIterable {
    case standard = "Mint / blue / orange", vivid = "Pink / teal / purple", contrast = "Blue / orange / green"

    var colors: (cpu: Color, memory: Color, gpu: Color) {
        switch self {
        case .standard: return (.mint, .blue, .orange)
        case .vivid: return (.pink, .teal, .purple)
        case .contrast: return (.blue, .orange, .green)
        }
    }
}

struct MenuLayout: DynamicProperty {
    static let primaryKey = "menuMetric"
    static let overviewItem = "Overview"
    static let overviewCPUItem = "Overview with CPU Percentage"
    static let combinedKey = "combinedMetrics"
    static let combinedMenuKey = "combinedMenuMetrics"
    static let summaryKey = "summaryMetrics"
    static let weatherVisibilityKey = "showWeatherItem"
    static let weatherTemperatureDecimalsKey = "PulseDeck.Weather.menuTemperatureDecimals"
    static let astronomyVisibilityKey = "showAstronomyItem"
    static let networkVisibilityKey = "showNetworkItem"
    private static let defaultSummary = "CPU,Memory,GPU,Disk,Network,Battery,Temperature,Clock"

    @AppStorage(MenuBarSpacing.defaultsKey) var spacing = MenuBarSpacing.standard
    @AppStorage(MenuBarFontWeight.defaultsKey) var fontWeight = MenuBarFontWeight.automatic
    @AppStorage(MenuBarFontSize.defaultsKey) var fontSize = MenuBarFontSize.standard
    @AppStorage(MenuBarTypography.condensedKey) var condensedFont = false
    @AppStorage(IntelSMT.defaultsKey) var combineHyperThreads = false
    @AppStorage(Self.primaryKey) var primary = Self.overviewCPUItem
    @AppStorage(Self.combinedKey) var combined = "CPU,Memory"
    @AppStorage(Self.combinedMenuKey) var combinedMenu = Self.defaultSummary
    @AppStorage(Self.summaryKey) var summary = Self.defaultSummary
    @AppStorage(Self.weatherVisibilityKey) private var showWeather = false
    @AppStorage(WeatherTemperatureUnit.defaultsKey) var weatherTemperatureUnit = WeatherTemperatureUnit.celsius
    @AppStorage var showWeatherTemperatureDecimals: Bool
    @AppStorage var weatherMenuValue: WeatherMenuValue
    @AppStorage(Self.astronomyVisibilityKey) private var showAstronomy = false
    @AppStorage(Self.networkVisibilityKey) var showNetwork = false
    @AppStorage("showPowerItem") var showBattery = false
    @AppStorage("showClockItem") var showClock = false
    @AppStorage("showCPUItem") private var showCPU = false
    @AppStorage("showGPUItem") private var showGPU = false
    @AppStorage(GraphicsMemoryMenu.visibilityKey) private var showGPUMemory = false
    @AppStorage("showMemoryItem") private var showMemory = false
    @AppStorage("showDiskItem") private var showDisk = false
    @AppStorage("showTemperatureItem") private var showTemperature = false
    @AppStorage("showFanItem") private var showFan = false
    @AppStorage var temperatureSensor: String
    @AppStorage var temperatureDisplay: TemperatureMenuDisplay
    @AppStorage var metricTypography: MenuBarTypographyOverrides
    @AppStorage var fanSensor: String
    @AppStorage(SensorPreferences.temperatureUnitKey) var sensorTemperatureUnit = TemperatureUnit.celsius
    @AppStorage("PulseDeck.Sensors.visibility") var sensorVisibility = SensorVisibility()
    @AppStorage("PulseDeck.Sensors.pins") var sensorPins = SensorPins()
    @AppStorage(SensorPinLayout.defaultsKey) var sensorPinLayout = SensorPinLayout.standard
    @AppStorage("PulseDeck.Sensors.showPins") var showSensorPins = false
    @AppStorage var statusStyle: StatusStyle
    @AppStorage var cpuDisplay: CPUMenuDisplay
    @AppStorage var cpuShowsBackground: Bool
    @AppStorage var graphBackgrounds: MenuGraphBackgrounds
    @AppStorage var cpuReadouts: CPUMenuReadouts
    @AppStorage var cpuScope: CPUMenuScope
    @AppStorage var cpuUsageMode: CPUUsageMode
    @AppStorage private var storedCPUHistoryWidth: Int
    @AppStorage var gpuDisplay: GPUMenuDisplay
    @AppStorage var gpuHistoryWidth: Int
    @AppStorage var graphicsMemoryDisplay: GraphicsMemoryMenuDisplay
    @AppStorage var graphicsMemorySource: String
    @AppStorage var distinguishCoreTypes: Bool
    @AppStorage var cpuCoreColors: CPUCoreColors
    @AppStorage var diskDisplay: DiskDisplay
    @AppStorage var diskActivitySource: String
    @AppStorage var diskCapacityVolumes: MenuVolumeSelection
    @AppStorage var diskGraphStyle: TransferMenuGraphStyle
    @AppStorage var diskHistoryWidthOverride: Int?
    @AppStorage var diskHistoryColors: TransferHistoryGraphColors
    @AppStorage var diskActivityThreshold: TransferActivityThreshold
    @AppStorage var diskArrowColors: TransferIndicatorColors
    @AppStorage var diskDotColors: TransferIndicatorColors
    @AppStorage(VolumeVisibility.capacityKey)
    var includeReclaimableSpace = VolumeVisibility.includesReclaimableSpaceByDefault
    @AppStorage(VolumeVisibility.defaultsKey) var volumeVisibility = VolumeVisibility()
    @AppStorage var networkDisplay: NetworkDisplay
    @AppStorage var networkReadouts: NetworkMenuReadouts
    @AppStorage var networkTextColors: NetworkMenuTextColors
    @AppStorage var wifiMenuColors: WiFiMenuColors
    @AppStorage var internetStatusAppearance: InternetStatusDotAppearance
    @AppStorage var networkActivitySource: String
    @AppStorage var networkPingTarget: String
    @AppStorage var networkGraphStyle: TransferMenuGraphStyle
    @AppStorage var networkHistoryWidthOverride: Int?
    @AppStorage var networkHistoryColors: TransferHistoryGraphColors
    @AppStorage var networkActivityThreshold: TransferActivityThreshold
    @AppStorage var networkArrowColors: TransferIndicatorColors
    @AppStorage var networkDotColors: TransferIndicatorColors
    @AppStorage var networkRateUnit: NetworkRateUnit
    @AppStorage var networkRatePrecision: NetworkRatePrecision
    @AppStorage var networkRateUnitLength: NetworkRateUnitLength
    @AppStorage var vpnVisibility: VPNIndicatorVisibility
    @AppStorage var countryFlagVPNOnly: Bool
    @AppStorage var diskRateLabels: Bool
    @AppStorage var diskCapacityLabels: Bool
    @AppStorage var networkRateArrows: Bool
    @AppStorage private var storedMemoryDisplay: String?
    @AppStorage private var memoryPercent: Bool
    @AppStorage var memoryUsedFreeLabels: Bool
    @AppStorage private var storedMemoryHistoryWidth: Int
    @AppStorage var memoryPagingColors: MemoryPagingColors
    @AppStorage var batteryDisplay: BatteryMenuStyle
    @AppStorage var batteryMenuColors: BatteryMenuColors
    @AppStorage var showMacBattery: Bool
    @AppStorage var accessoryBatteries: AccessoryBatteryMenuSelection
    @AppStorage var batteryState: Bool
    @AppStorage var customizeBatteryStates: Bool
    @AppStorage var dischargingStyle: BatteryMenuStyle
    @AppStorage var chargingStyle: BatteryMenuStyle
    @AppStorage var chargedStyle: BatteryMenuStyle
    @AppStorage var dischargingValue: BatteryMenuValue
    @AppStorage var chargingValue: BatteryMenuValue
    @AppStorage var clockSeconds: Bool
    @AppStorage var flashClockSeparators: Bool
    @AppStorage var clocks: MenuClockLayout
    @AppStorage var clockMoonPhase: Bool
    @AppStorage var astronomyMoonPhase: Bool
    @AppStorage("monitorChartPalette") var palette = ChartPalette.standard
    @AppStorage(CPUCoreColors.panelKey) var cpuPanelCoreColors = CPUCoreColors()
    @AppStorage(CPUPanelColors.defaultsKey) var cpuPanelColors = CPUPanelColors()

    var legacyCPUReadout: CPUMenuReadout {
        CPUMenuReadout(display: cpuDisplay, scope: cpuScope, usageMode: cpuUsageMode,
                       historyWidth: cpuHistoryWidth, backgroundVisible: cpuShowsBackground)
    }

    var cpuPanelMenuDisplay: CPUMenuDisplay {
        let items = cpuReadouts.items
        if items.isEmpty { return cpuDisplay }
        return items.first { $0.display != .label && $0.display != .icon }?.display ?? .percentage
    }

    static let combinedAppearanceMigratedKey = "PulseDeck.Combined.appearanceMigrated"
    static let scopedAppearanceKeys = [
        "menuTemperatureSensor", TemperatureMenuDisplay.defaultsKey, "menuFanSensor", "statusStyle",
        weatherTemperatureDecimalsKey, WeatherMenuValue.defaultsKey,
        CPUMenuDisplay.defaultsKey, CPUMenuReadouts.defaultsKey, CPUMenuScope.defaultsKey, CPUUsageMode.defaultsKey, CPUMenuHistorySample.widthKey,
        CPUMenuDisplay.backgroundKey, MenuGraphBackgrounds.defaultsKey,
        GPUMenuDisplay.defaultsKey, GraphicsMemoryMenuDisplay.defaultsKey, GraphicsMemoryMenu.sourceKey,
        GraphicsMenuHistorySample.widthKey, CPUMenuDisplay.colorKey, CPUCoreColors.defaultsKey,
        "menuDiskDisplay", DiskDisplay.activitySourceKey, MenuVolumeSelection.defaultsKey, DiskDisplay.rateLabelsKey,
        DiskDisplay.capacityLabelsKey,
        TransferMenuGraphStyle.diskKey, NetworkDisplay.defaultsKey, NetworkMenuReadouts.defaultsKey, NetworkMenuSource.defaultsKey,
        TransferHistoryGraphWidth.diskKey, TransferHistoryGraphWidth.networkKey,
        TransferHistoryGraphColors.diskKey, TransferHistoryGraphColors.networkKey,
        TransferActivityThreshold.diskKey, TransferActivityThreshold.networkKey,
        TransferIndicatorColors.diskArrowsKey, TransferIndicatorColors.diskDotsKey,
        TransferIndicatorColors.networkArrowsKey, TransferIndicatorColors.networkDotsKey,
        NetworkPingTarget.defaultsKey, TransferMenuGraphStyle.networkKey, NetworkRateUnit.defaultsKey,
        NetworkRatePrecision.defaultsKey, NetworkRateUnitLength.defaultsKey, NetworkDisplay.arrowsKey,
        VPNIndicatorVisibility.defaultsKey,
        InternetStatusDotAppearance.defaultsKey,
        WiFiMenuColors.defaultsKey,
        NetworkMenuTextColors.defaultsKey,
        NetworkDisplay.countryFlagVPNOnlyKey,
        MemoryMenuDisplay.defaultsKey, MemoryMenuDisplay.percentageKey, MemoryMenuDisplay.labelsKey,
        MemoryMenuDisplay.historyWidthKey, MemoryPagingColors.defaultsKey, BatteryMenuStyle.defaultsKey, BatteryMenuColors.defaultsKey,
        AccessoryBatteryMenuSelection.defaultsKey, AccessoryBatteryMenuSelection.macBatteryKey,
        "menuBatteryState", "menuBatteryCustomizeStates", "menuBatteryDischargingStyle",
        "menuBatteryChargingStyle", "menuBatteryChargedStyle", "menuBatteryDischargingValue",
        "menuBatteryChargingValue", "menuClockSeconds", MenuClockLayout.defaultsKey, MenuClockLayout.flashingSeparatorsKey,
        MoonMenuPreference.clockKey, MoonMenuPreference.astronomyKey,
    ]

    static func combinedAppearanceKey(_ key: String) -> String {
        "PulseDeck.Combined." + key
    }

    func graphBackground(_ mode: MenuGraph) -> Binding<Bool> {
        Binding(get: { graphBackgrounds[mode] }, set: { graphBackgrounds[mode] = $0 })
    }

    func diskIndicatorColors(_ style: TransferActivityIndicatorStyle) -> Binding<TransferIndicatorColors> {
        style == .arrows ? $diskArrowColors : $diskDotColors
    }

    func networkIndicatorColors(_ style: TransferActivityIndicatorStyle) -> Binding<TransferIndicatorColors> {
        style == .arrows ? $networkArrowColors : $networkDotColors
    }

    init(combinedAppearance: Bool = false) {
        func key(_ preference: String) -> String {
            combinedAppearance ? Self.combinedAppearanceKey(preference) : preference
        }

        _temperatureSensor = AppStorage(wrappedValue: "", key("menuTemperatureSensor"))
        _temperatureDisplay = AppStorage(wrappedValue: .reading, key(TemperatureMenuDisplay.defaultsKey))
        _metricTypography = AppStorage(wrappedValue: MenuBarTypographyOverrides(), key(MenuBarTypographyOverrides.defaultsKey))
        _showWeatherTemperatureDecimals = AppStorage(wrappedValue: false, key(Self.weatherTemperatureDecimalsKey))
        _weatherMenuValue = AppStorage(wrappedValue: .current, key(WeatherMenuValue.defaultsKey))
        _fanSensor = AppStorage(wrappedValue: "", key("menuFanSensor"))
        _statusStyle = AppStorage(wrappedValue: StatusStyle.iconAndValue, key("statusStyle"))
        _cpuDisplay = AppStorage(wrappedValue: CPUMenuDisplay.percentage, key(CPUMenuDisplay.defaultsKey))
        _cpuShowsBackground = AppStorage(wrappedValue: true, key(CPUMenuDisplay.backgroundKey))
        _graphBackgrounds = AppStorage(wrappedValue: MenuGraphBackgrounds(), key(MenuGraphBackgrounds.defaultsKey))
        _cpuReadouts = AppStorage(wrappedValue: CPUMenuReadouts(), key(CPUMenuReadouts.defaultsKey))
        _cpuScope = AppStorage(wrappedValue: CPUMenuScope.all, key(CPUMenuScope.defaultsKey))
        _cpuUsageMode = AppStorage(wrappedValue: CPUUsageMode.total, key(CPUUsageMode.defaultsKey))
        _storedCPUHistoryWidth = AppStorage(wrappedValue: CPUMenuHistorySample.defaultWidth, key(CPUMenuHistorySample.widthKey))
        _gpuDisplay = AppStorage(wrappedValue: GPUMenuDisplay.utilization, key(GPUMenuDisplay.defaultsKey))
        _gpuHistoryWidth = AppStorage(wrappedValue: GraphicsMenuHistorySample.defaultWidth, key(GraphicsMenuHistorySample.widthKey))
        _graphicsMemoryDisplay = AppStorage(wrappedValue: GraphicsMemoryMenuDisplay.amount, key(GraphicsMemoryMenuDisplay.defaultsKey))
        _graphicsMemorySource = AppStorage(wrappedValue: "", key(GraphicsMemoryMenu.sourceKey))
        _distinguishCoreTypes = AppStorage(wrappedValue: true, key(CPUMenuDisplay.colorKey))
        _cpuCoreColors = AppStorage(wrappedValue: CPUCoreColors(), key(CPUCoreColors.defaultsKey))
        _diskDisplay = AppStorage(wrappedValue: DiskDisplay.read, key("menuDiskDisplay"))
        _diskActivitySource = AppStorage(wrappedValue: "", key(DiskDisplay.activitySourceKey))
        _diskCapacityVolumes = AppStorage(wrappedValue: MenuVolumeSelection(), key(MenuVolumeSelection.defaultsKey))
        _diskGraphStyle = AppStorage(wrappedValue: TransferMenuGraphStyle.centered, key(TransferMenuGraphStyle.diskKey))
        _diskHistoryWidthOverride = AppStorage(key(TransferHistoryGraphWidth.diskKey))
        _diskHistoryColors = AppStorage(wrappedValue: TransferHistoryGraphColors(), key(TransferHistoryGraphColors.diskKey))
        _diskActivityThreshold = AppStorage(wrappedValue: TransferActivityThreshold.oneKiB, key(TransferActivityThreshold.diskKey))
        _diskArrowColors = AppStorage(wrappedValue: TransferIndicatorColors(), key(TransferIndicatorColors.diskArrowsKey))
        _diskDotColors = AppStorage(wrappedValue: TransferIndicatorColors(), key(TransferIndicatorColors.diskDotsKey))
        _networkDisplay = AppStorage(wrappedValue: NetworkDisplay.download, key(NetworkDisplay.defaultsKey))
        _networkReadouts = AppStorage(wrappedValue: NetworkMenuReadouts(), key(NetworkMenuReadouts.defaultsKey))
        _wifiMenuColors = AppStorage(wrappedValue: WiFiMenuColors(), key(WiFiMenuColors.defaultsKey))
        _networkTextColors = AppStorage(wrappedValue: NetworkMenuTextColors(), key(NetworkMenuTextColors.defaultsKey))
        _internetStatusAppearance = AppStorage(wrappedValue: InternetStatusDotAppearance(),
                                               key(InternetStatusDotAppearance.defaultsKey))
        _networkActivitySource = AppStorage(wrappedValue: "", key(NetworkMenuSource.defaultsKey))
        _networkPingTarget = AppStorage(wrappedValue: NetworkPingTarget.defaultHost, key(NetworkPingTarget.defaultsKey))
        _networkGraphStyle = AppStorage(wrappedValue: TransferMenuGraphStyle.centered, key(TransferMenuGraphStyle.networkKey))
        _networkHistoryWidthOverride = AppStorage(key(TransferHistoryGraphWidth.networkKey))
        _networkHistoryColors = AppStorage(wrappedValue: TransferHistoryGraphColors(), key(TransferHistoryGraphColors.networkKey))
        _networkActivityThreshold = AppStorage(wrappedValue: TransferActivityThreshold.oneKiB, key(TransferActivityThreshold.networkKey))
        _networkArrowColors = AppStorage(wrappedValue: TransferIndicatorColors(), key(TransferIndicatorColors.networkArrowsKey))
        _networkDotColors = AppStorage(wrappedValue: TransferIndicatorColors(), key(TransferIndicatorColors.networkDotsKey))
        _networkRateUnit = AppStorage(wrappedValue: NetworkRateUnit.bytes, key(NetworkRateUnit.defaultsKey))
        _networkRatePrecision = AppStorage(wrappedValue: NetworkRatePrecision.automatic, key(NetworkRatePrecision.defaultsKey))
        _networkRateUnitLength = AppStorage(wrappedValue: NetworkRateUnitLength.full, key(NetworkRateUnitLength.defaultsKey))
        _vpnVisibility = AppStorage(wrappedValue: VPNIndicatorVisibility.always, key(VPNIndicatorVisibility.defaultsKey))
        _countryFlagVPNOnly = AppStorage(wrappedValue: false, key(NetworkDisplay.countryFlagVPNOnlyKey))
        _diskRateLabels = AppStorage(wrappedValue: true, key(DiskDisplay.rateLabelsKey))
        _diskCapacityLabels = AppStorage(wrappedValue: true, key(DiskDisplay.capacityLabelsKey))
        _networkRateArrows = AppStorage(wrappedValue: true, key(NetworkDisplay.arrowsKey))
        _storedMemoryDisplay = AppStorage(key(MemoryMenuDisplay.defaultsKey))
        _memoryPercent = AppStorage(wrappedValue: false, key(MemoryMenuDisplay.percentageKey))
        _memoryUsedFreeLabels = AppStorage(wrappedValue: true, key(MemoryMenuDisplay.labelsKey))
        _storedMemoryHistoryWidth = AppStorage(wrappedValue: MemoryMenuDisplay.defaultHistoryWidth,
                                              key(MemoryMenuDisplay.historyWidthKey))
        _memoryPagingColors = AppStorage(wrappedValue: MemoryPagingColors(), key(MemoryPagingColors.defaultsKey))
        _batteryDisplay = AppStorage(wrappedValue: BatteryMenuStyle.automatic, key(BatteryMenuStyle.defaultsKey))
        _batteryMenuColors = AppStorage(wrappedValue: BatteryMenuColors(), key(BatteryMenuColors.defaultsKey))
        _showMacBattery = AppStorage(wrappedValue: true, key(AccessoryBatteryMenuSelection.macBatteryKey))
        _accessoryBatteries = AppStorage(wrappedValue: AccessoryBatteryMenuSelection(),
                                         key(AccessoryBatteryMenuSelection.defaultsKey))
        _batteryState = AppStorage(wrappedValue: false, key("menuBatteryState"))
        _customizeBatteryStates = AppStorage(wrappedValue: false, key("menuBatteryCustomizeStates"))
        _dischargingStyle = AppStorage(wrappedValue: BatteryMenuStyle.automatic, key("menuBatteryDischargingStyle"))
        _chargingStyle = AppStorage(wrappedValue: BatteryMenuStyle.automatic, key("menuBatteryChargingStyle"))
        _chargedStyle = AppStorage(wrappedValue: BatteryMenuStyle.automatic, key("menuBatteryChargedStyle"))
        _dischargingValue = AppStorage(wrappedValue: BatteryMenuValue.percentage, key("menuBatteryDischargingValue"))
        _chargingValue = AppStorage(wrappedValue: BatteryMenuValue.percentage, key("menuBatteryChargingValue"))
        _clockSeconds = AppStorage(wrappedValue: false, key("menuClockSeconds"))
        _flashClockSeparators = AppStorage(wrappedValue: false, key(MenuClockLayout.flashingSeparatorsKey))
        _clocks = AppStorage(wrappedValue: MenuClockLayout(), key(MenuClockLayout.defaultsKey))
        _clockMoonPhase = AppStorage(wrappedValue: false, key(MoonMenuPreference.clockKey))
        _astronomyMoonPhase = AppStorage(wrappedValue: false, key(MoonMenuPreference.astronomyKey))
    }

    var menuBarTypography: MenuBarTypography {
        MenuBarTypography(weight: fontWeight, size: fontSize, condensed: condensedFont)
    }

    var isCombined: Bool { primary == "Combined" }
    var showsOverviewIcon: Bool { primary == Self.overviewItem || showsOverviewCPU }
    var showsOverviewCPU: Bool { primary == Self.overviewCPUItem }

    func primaryShows(_ metric: MenuMetric) -> Bool {
        Self.primaryShows(metric, primary: primary, combined: combined)
    }

    static func primaryShows(_ metric: MenuMetric, primary: String, combined: String) -> Bool {
        if primary == overviewCPUItem { return metric == .cpu }
        if primary == "Combined" { return CombinedMenuBarEntry.ordered(combined).contains { $0.metric == metric } }
        return primary == metric.rawValue
    }

    var additionalReadouts: [MenuMetric] {
        MenuMetric.allCases.filter { visibility($0).wrappedValue && !primaryShows($0) }
    }

    var cpuHistoryWidth: Int {
        get {
            let bounds = CPUMenuHistorySample.widths
            return min(bounds.upperBound, max(bounds.lowerBound, storedCPUHistoryWidth))
        }
        nonmutating set { storedCPUHistoryWidth = newValue }
    }

    var diskHistoryWidth: Int {
        TransferHistoryGraphWidth.resolved(diskHistoryWidthOverride)
    }

    var networkHistoryWidth: Int {
        TransferHistoryGraphWidth.resolved(networkHistoryWidthOverride)
    }

    var graphicsHistoryWidth: Int {
        get {
            let bounds = GraphicsMenuHistorySample.widths
            return min(bounds.upperBound, max(bounds.lowerBound, gpuHistoryWidth))
        }
        nonmutating set { gpuHistoryWidth = newValue }
    }
    var primaryMetric: MenuMetric { MenuMetric(rawValue: primary) ?? .cpu }

    var networkDisplays: [NetworkDisplay] {
        networkReadouts.items.isEmpty ? [networkDisplay] : networkReadouts.items.map(\.display)
    }

    func showsNetworkIndicator(_ status: VPNStatus, internetStatus: InternetStatus = .checking,
                               display: NetworkDisplay? = nil) -> Bool {
        func isVisible(_ display: NetworkDisplay) -> Bool {
            switch display {
            case .internetStatusDot: return internetStatusAppearance[internetStatus].visible
            case .pingAndStatus: return statusStyle != .icon || internetStatusAppearance[internetStatus].visible
            case .vpnStatus: return vpnVisibility.shows(status)
            case .publicIPCountry: return !countryFlagVPNOnly || VPNIndicatorVisibility.connected.shows(status)
            default: return true
            }
        }
        return display.map(isVisible) ?? networkDisplays.contains(where: isVisible)
    }

    static func migrateCombinedMenu(_ defaults: UserDefaults) {
        if defaults.object(forKey: combinedMenuKey) == nil {
            defaults.set(defaults.string(forKey: summaryKey) ?? defaultSummary, forKey: combinedMenuKey)
        }
        guard !defaults.bool(forKey: combinedAppearanceMigratedKey) else { return }
        for key in scopedAppearanceKeys {
            let combined = combinedAppearanceKey(key)
            if defaults.object(forKey: combined) == nil, let shared = defaults.object(forKey: key) {
                defaults.set(shared, forKey: combined)
            }
        }
        defaults.set(true, forKey: combinedAppearanceMigratedKey)
    }

    var memoryDisplay: MemoryMenuDisplay {
        get {
            storedMemoryDisplay.flatMap(MemoryMenuDisplay.init(rawValue:)) ?? (memoryPercent ? .percentage : .used)
        }
        nonmutating set { storedMemoryDisplay = newValue.rawValue }
    }

    var memoryHistoryWidth: Int {
        get {
            let bounds = MemoryMenuDisplay.historyWidths
            return min(bounds.upperBound, max(bounds.lowerBound, storedMemoryHistoryWidth))
        }
        nonmutating set { storedMemoryHistoryWidth = newValue }
    }

    static func usesWeather(_ defaults: UserDefaults) -> Bool {
        uses(.weather, visibilityKey: weatherVisibilityKey, defaults: defaults)
    }

    static func usesAstronomy(_ defaults: UserDefaults) -> Bool {
        uses(.astronomy, visibilityKey: astronomyVisibilityKey, defaults: defaults)
    }

    static func usesClockMoonPhase(_ defaults: UserDefaults) -> Bool {
        let primary = defaults.string(forKey: primaryKey)
        if defaults.bool(forKey: MoonMenuPreference.clockKey),
           primary == MenuMetric.clock.rawValue || defaults.bool(forKey: "showClockItem") {
            return true
        }
        return primary == "Combined"
            && defaults.bool(forKey: combinedAppearanceKey(MoonMenuPreference.clockKey))
            && MenuMetric.ordered(defaults.string(forKey: combinedKey) ?? "CPU,Memory").contains(.clock)
    }

    static func configuredNetworkDisplays(_ defaults: UserDefaults) -> [NetworkDisplay] {
        guard uses(.network, visibilityKey: networkVisibilityKey, defaults: defaults, includeCombinedBar: false) else { return [] }
        return networkDisplays(defaults, scoped: false)
    }

    static func configuredNetworkDisplay(_ defaults: UserDefaults) -> NetworkDisplay? {
        configuredNetworkDisplays(defaults).first
    }

    static func configuredCombinedNetworkDisplays(_ defaults: UserDefaults) -> [NetworkDisplay] {
        guard defaults.string(forKey: primaryKey) == "Combined",
              MenuMetric.ordered(defaults.string(forKey: combinedKey) ?? "CPU,Memory").contains(.network)
        else { return [] }
        return networkDisplays(defaults, scoped: true)
    }

    private static func networkDisplays(_ defaults: UserDefaults, scoped: Bool) -> [NetworkDisplay] {
        let listKey = scoped ? combinedAppearanceKey(NetworkMenuReadouts.defaultsKey) : NetworkMenuReadouts.defaultsKey
        if let items = defaults.string(forKey: listKey).flatMap(NetworkMenuReadouts.init(rawValue:))?.items,
           !items.isEmpty {
            return items.map(\.display)
        }
        let displayKey = scoped ? combinedAppearanceKey(NetworkDisplay.defaultsKey) : NetworkDisplay.defaultsKey
        return [defaults.string(forKey: displayKey).flatMap(NetworkDisplay.init(rawValue:)) ?? .download]
    }

    private static func uses(_ metric: MenuMetric, visibilityKey: String, defaults: UserDefaults,
                             includeCombinedBar: Bool = true) -> Bool {
        let primary = defaults.string(forKey: primaryKey)
        let inCombined = primary == "Combined" &&
            ((includeCombinedBar && MenuMetric.ordered(defaults.string(forKey: combinedKey) ?? "CPU,Memory").contains(metric))
             || MenuMetric.ordered(defaults.string(forKey: combinedMenuKey) ?? defaultSummary).contains(metric))
        return defaults.bool(forKey: visibilityKey)
            || primary == metric.rawValue
            || inCombined
            || MenuMetric.ordered(defaults.string(forKey: summaryKey) ?? defaultSummary).contains(metric)
    }

    func visibility(_ metric: MenuMetric) -> Binding<Bool> {
        switch metric {
        case .network: return $showNetwork
        case .battery: return $showBattery
        case .clock: return $showClock
        case .cpu: return $showCPU
        case .gpu: return $showGPU
        case .gpuMemory: return $showGPUMemory
        case .memory: return $showMemory
        case .disk: return $showDisk
        case .temperature: return $showTemperature
        case .fan: return $showFan
        case .weather: return $showWeather
        case .astronomy: return $showAstronomy
        }
    }

    func value(_ metric: MenuMetric, sample: Snapshot?, weather: PlacesForecast.Current?,
               today: WeatherMenuReading.Bounds? = nil,
               astronomy: String? = nil, ping: NetworkPingReading? = nil, wifiName: String? = nil,
               networkRoutes: [NetworkDefaultRoute] = [], networkReadout: NetworkDisplay? = nil) -> String {
        let networkDisplay = networkReadout ?? networkReadouts.items.first?.display ?? self.networkDisplay
        if metric == .astronomy { return astronomy ?? "—" }
        if metric == .network {
            if networkDisplay == .label { return String(localized: "Network") }
            if networkDisplay.usesPing {
                guard let ping, ping.target == NetworkPingTarget(networkPingTarget) else { return "—" }
                return ping.label
            }
            if networkDisplay == .wifiName { return wifiName ?? "—" }
            if networkDisplay == .wifiLabelAndName {
                return [WiFiMenuReadout.label, wifiName].compactMap { $0 }.joined(separator: " · ")
            }
        }
        if metric == .weather {
            return weatherMenuValue.text(current: weather, today: today, unit: weatherTemperatureUnit,
                                         decimals: showWeatherTemperatureDecimals ? 1 : 0)
        }
        guard let sample else { return "—" }
        switch metric {
        case .cpu: return percent(sample.cpu)
        case .gpu: return percent(sample.gpu)
        case .gpuMemory: return GraphicsMemoryMenu.reading(in: sample.graphics, source: graphicsMemorySource).value
        case .memory: return memoryDisplay.value(sample)
        case .disk:
            switch diskDisplay {
            case .read, .write, .both, .stackedRates, .activity, .activityArrows, .activityDots:
                return diskDisplay.activityText(sample.menuDiskActivity(source: diskActivitySource),
                                                showLabels: diskRateLabels || diskDisplay == .activity ||
                                                    diskDisplay.activityIndicator != nil)
            case .free, .used:
                return diskCapacityVolumes.capacityText(volumes: sample.volumes, showingFree: diskDisplay == .free,
                                                        includeReclaimable: includeReclaimableSpace)
            case .usedAndFree, .usedPercentage, .capacityBar:
                return diskCapacityVolumes.capacities(volumes: sample.volumes, includeReclaimable: includeReclaimableSpace)
                    .map { capacity in
                        if diskDisplay == .usedAndFree {
                            return capacity.titled("\(bytes(capacity.used)) used / \(bytes(capacity.available)) available")
                        }
                        return capacity.titled(percent(capacity.usedFraction))
                    }
                    .joined(separator: " · ")
            }
        case .network:
            let showArrows = networkRateArrows || networkDisplay == .activity || networkDisplay.activityIndicator != nil
            let activity = sample.menuNetworkActivity(source: NetworkMenuSource.resolved(networkActivitySource,
                                                                                          routes: networkRoutes))
            let receive = networkRateLabel(activity?.receive) + (showArrows ? " ↓" : "")
            let send = networkRateLabel(activity?.send) + (showArrows ? " ↑" : "")
            switch networkDisplay {
            case .download: return receive
            case .upload: return send
            case .both, .stackedRates, .activity, .activityArrows, .activityDots:
                return receive + (showArrows ? " " : "  ") + send
            case .ping, .pingAndStatus, .wifiName, .wifiLabelAndName, .internetStatusDot,
                 .interfaceIcon, .vpnStatus, .publicIPCountry, .label: return "—"
            }
        case .battery:
            guard let battery = sample.menuBattery else { return "—" }
            let charge = percent(battery.percent)
            if !batteryState { return charge }
            if battery.charging { return charge + " ⚡" }
            if sample.powerSource == .ups && battery.isUPS == true { return charge + " UPS" }
            if battery.state == "AC Power" { return charge + " AC" }
            return charge
        case .temperature, .fan:
            guard let reading = sensorReading(metric, in: sample.sensors) else { return "—" }
            return reading.category.readingText(reading.value, temperatureUnit: sensorTemperatureUnit, decimals: 0)
        case .clock:
            return sample.date.formatted(date: .omitted, time: clockSeconds ? .standard : .shortened)
        case .weather, .astronomy: return "—"
        }
    }

    func networkRateLabel(_ rate: Double?, fullUnit: Bool = false) -> String {
        let fullRate = networkRateUnit.label(rate, precision: networkRatePrecision)
        return fullUnit ? fullRate : networkRateUnitLength.format(fullRate)
    }

    func sensorReading(_ metric: MenuMetric, in readings: [Sensor]) -> Sensor? {
        guard let kind = metric.sensorKind else { return nil }
        let name = metric == .fan ? fanSensor : temperatureSensor
        let group = readings.filter { $0.category == kind }
        if !name.isEmpty { return group.first { $0.name == name } }
        return group.max { $0.value < $1.value }
    }

    func title(_ metric: MenuMetric, sample: Snapshot?, weather: PlacesForecast.Current?,
               today: WeatherMenuReading.Bounds? = nil,
               astronomy: String? = nil, ping: NetworkPingReading? = nil, wifiName: String? = nil,
               networkRoutes: [NetworkDefaultRoute] = []) -> String {
        if metric == .cpu {
            if cpuDisplay.usesLoadAverage { return cpuDisplay.loadAverageTitle(sample?.load ?? []) }
            if cpuDisplay == .label { return cpuScope.statusLabel }
            return cpuUsageMode.statusTitle(cpuScope, sample: sample)
        }
        if metric == .gpuMemory {
            return GraphicsMemoryMenu.reading(in: sample?.graphics ?? [], source: graphicsMemorySource).title
        }
        let value = value(metric, sample: sample, weather: weather, today: today, astronomy: astronomy, ping: ping,
                          wifiName: wifiName, networkRoutes: networkRoutes)
        switch metric {
        case .gpu: return metric.rawValue + " " + value
        case .memory: return "MEM " + value
        default: return value
        }
    }

    func batteryMenuEntry(_ sample: Snapshot?) -> BatteryMenuEntry {
        let fallback = value(.battery, sample: sample, weather: nil)
        let battery = sample?.menuBattery
        let phase = customizeBatteryStates ? battery.flatMap(BatteryMenuPhase.init) : nil
        let (details, override): (BatteryMenuValue, BatteryMenuStyle)
        switch phase {
        case .discharging: (details, override) = (dischargingValue, dischargingStyle)
        case .charging: (details, override) = (chargingValue, chargingStyle)
        case .charged: (details, override) = (.percentage, chargedStyle)
        case nil: (details, override) = (.percentage, .automatic)
        }
        let format = override == .automatic ? batteryDisplay : override
        return BatteryMenuEntry(title: battery.map { details.text(for: $0, percentage: fallback) } ?? fallback,
                                format: format, style: format.resolved(fallback: statusStyle),
                                phase: phase, battery: battery)
    }
}

struct StatusLabel: View {
    let title: String
    let name: String
    let symbol: String
    let style: StatusStyle
    var accessibleTitle: String? = nil
    var valueColor: Color? = nil

    var body: some View {
        Group {
            switch style {
            case .iconAndValue:
                Label {
                    Text(title).foregroundColor(valueColor).menuBarText()
                } icon: {
                    Image(systemName: symbol)
                }
                .labelStyle(.titleAndIcon)
            case .value:
                Text(title).foregroundColor(valueColor).menuBarText()
            case .icon:
                Image(systemName: symbol)
            }
        }
        .accessibilityLabel(name + " · " + (accessibleTitle ?? title))
    }
}

struct LabeledFrameRateStatus: View {
    let value: String
    let style: StatusStyle
    let accessibleTitle: String

    var body: some View {
        HStack(spacing: 4) {
            if style != .value { Image(systemName: MenuMetric.gpu.symbol) }
            if style != .icon {
                VStack(spacing: 0) {
                    Text("FPS").menuBarText(size: 8, weight: .medium)
                    Text(value).menuBarText(size: 10, weight: .medium).monospacedDigit()
                }
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(accessibleTitle)
    }
}

struct MetricOrderEditor: View {
    @Binding var stored: String
    var options = MenuMetric.allCases.map(\.rawValue)
    var name: (String) -> String = { $0 }
    var addLabel: LocalizedStringKey = "Add metric"
    var allowsSpacers = false

    var body: some View {
        let metrics = selected
        VStack(alignment: .leading, spacing: 6) {
            ForEach(metrics, id: rowID) { metric in
                let index = metrics.firstIndex(of: metric) ?? 0
                HStack {
                    if allowsSpacers, case .spacer(let id, let width) = CombinedMenuBarEntry(token: metric) {
                        Text("Spacer")
                        Stepper(value: spacerWidth(id: id, current: width), in: CombinedMenuBarEntry.spacerWidths) {
                            Text("\(width) pt")
                        }
                        .accessibilityLabel("Spacer width")
                    } else {
                        Text(LocalizedStringKey(name(metric)))
                    }
                    Spacer()
                    Button {
                        var ordered = metrics
                        ordered.swapAt(index - 1, index)
                        save(ordered)
                    } label: { Image(systemName: "chevron.up") }
                    .disabled(index == 0)
                    .accessibilityLabel("Move \(rowName(metric)) up")
                    Button { save(metrics.filter { $0 != metric }) } label: {
                        Image(systemName: "minus.circle")
                    }
                    .accessibilityLabel("Remove \(rowName(metric))")
                }
            }
            Menu(addLabel, systemImage: "plus") {
                ForEach(options.filter { !metrics.contains($0) }, id: \.self) { metric in
                    Button(LocalizedStringKey(name(metric))) { save(metrics + [metric]) }
                }
                if allowsSpacers {
                    Button("Spacer") {
                        save(metrics + [CombinedMenuBarEntry.spacer(UUID(), CombinedMenuBarEntry.defaultSpacerWidth).token])
                    }
                }
            }
            .disabled(!allowsSpacers && metrics.count == options.count)
        }
    }

    private var selected: [String] {
        if allowsSpacers { return CombinedMenuBarEntry.ordered(stored).map(\.token) }
        var seen = Set<String>()
        return stored.split(separator: ",").map(String.init).filter {
            options.contains($0) && seen.insert($0).inserted
        }
    }

    private var rowID: KeyPath<String, String> {
        // Spacer tokens include the editable width. ForEach needs the unchanged identity.
        allowsSpacers ? \.combinedMenuBarEntryID : \.self
    }

    private func rowName(_ token: String) -> String {
        if allowsSpacers, case .spacer = CombinedMenuBarEntry(token: token) { return NSLocalizedString("Spacer", comment: "") }
        return name(token)
    }

    private func spacerWidth(id: UUID, current: Int) -> Binding<Int> {
        Binding(get: {
            for token in selected {
                if case .spacer(let selectedID, let width) = CombinedMenuBarEntry(token: token), selectedID == id {
                    return width
                }
            }
            return current
        }, set: { width in
            save(selected.map { token in
                guard case .spacer(let selectedID, _) = CombinedMenuBarEntry(token: token),
                      selectedID == id else { return token }
                return CombinedMenuBarEntry.spacer(id, width).token
            })
        })
    }

    private func save(_ metrics: [String]) {
        stored = metrics.joined(separator: ",")
    }
}

private extension String {
    var combinedMenuBarEntryID: String { CombinedMenuBarEntry(token: self)?.id ?? self }
}
