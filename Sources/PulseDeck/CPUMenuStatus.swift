import SwiftUI

enum CPUMenuScope: String, CaseIterable, Identifiable, Codable {
    case all, superCore = "super", performance, efficiency

    static let defaultsKey = "PulseDeck.MenuBar.CPU.scope"

    var id: Self { self }
    var type: CPUCoreType? { CPUCoreType(rawValue: rawValue) }
    var label: String { type?.label ?? "All cores" }
    var statusLabel: String { type.map { "CPU " + $0.abbreviation } ?? "CPU" }
    var accessibilityLabel: String { type.map { "CPU " + $0.label.lowercased() } ?? "CPU" }

    static func options(for sample: Snapshot?, selection: Self) -> [Self] {
        allCases.filter { scope in
            guard let type = scope.type else { return true }
            return scope == selection || sample?.coreTypes?.contains(type) == true ||
                sample?.coreGroupUsage?[type.rawValue] != nil
        }
    }

    func usage(in sample: Snapshot?) -> Double? {
        guard let type else { return sample?.cpu }
        return sample?.coreGroupUsage?[type.rawValue]
    }

    func usage(in point: HistoryPoint) -> Double? {
        guard let type else { return point.cpu }
        return point.coreGroupUsage?[type.rawValue]
    }

    func execution(in sample: Snapshot?) -> CPUExecutionUsage? {
        guard let type else { return sample?.cpuExecution }
        return sample?.coreGroupExecution?[type.rawValue]
    }

    func execution(in point: HistoryPoint) -> CPUExecutionUsage? {
        guard let type else { return point.cpuExecution }
        return point.coreGroupExecution?[type.rawValue]
    }
}

enum CPUUsageMode: String, CaseIterable, Identifiable, Codable {
    case total = "Total usage"
    case user = "User time"
    case system = "System time"
    case userAndSystem = "User and system time"

    static let defaultsKey = "PulseDeck.MenuBar.CPU.usage"
    var id: Self { self }

    func reading(total: Double?, execution: CPUExecutionUsage?) -> CPUMenuReading {
        switch self {
        case .total: CPUMenuReading(usage: total)
        case .user: CPUMenuReading(usage: execution?.user)
        case .system: CPUMenuReading(usage: execution?.system)
        case .userAndSystem: CPUMenuReading(usage: execution?.user, system: execution?.system)
        }
    }

    func statusTitle(_ scope: CPUMenuScope, sample: Snapshot?) -> String {
        let reading = reading(total: scope.usage(in: sample), execution: scope.execution(in: sample))
        let value = reading.usage.map(Self.percent) ?? "—"
        switch self {
        case .total: return scope.statusLabel + " " + value
        case .user: return scope.statusLabel + " User " + value
        case .system: return scope.statusLabel + " System " + value
        case .userAndSystem:
            return scope.statusLabel + " User " + value + " · System " + (reading.system.map(Self.percent) ?? "—")
        }
    }

    static func percent(_ value: Double) -> String {
        value.formatted(.percent.precision(.fractionLength(0)))
    }
}

struct CPUMenuReading {
    let usage: Double?
    let system: Double?

    init(usage: Double?, system: Double? = nil) {
        self.usage = usage.flatMap { (0...1).contains($0) ? $0 : nil }
        self.system = system.flatMap { (0...1).contains($0) ? $0 : nil }
    }

    var spokenValue: String {
        guard let usage else { return "Unavailable" }
        guard let system else { return CPUUsageMode.percent(usage) }
        return "User " + CPUUsageMode.percent(usage) + ", system " + CPUUsageMode.percent(system)
    }

    var compactValue: String {
        guard let usage else { return "—" }
        let value = CPUUsageMode.percent(usage)
        guard let system else { return value }
        return value + "/" + CPUUsageMode.percent(system)
    }
}

enum LoadAverageWindow: Int, CaseIterable {
    case one = 1, five = 5, fifteen = 15

    var label: String { "\(rawValue) min" }

    func reading(_ values: [Double]) -> Double? {
        let index: Int
        switch self {
        case .one: index = 0
        case .five: index = 1
        case .fifteen: index = 2
        }
        guard values.indices.contains(index), values[index].isFinite, values[index] >= 0 else { return nil }
        return values[index]
    }

    static func text(_ value: Double, locale: Locale = .autoupdatingCurrent) -> String {
        value.formatted(.number.locale(locale).precision(.fractionLength(2)))
    }
}

enum CPUMenuDisplay: String, CaseIterable, Identifiable, Codable {
    case percentage, cores, groups, pie, history
    case loadAverage1, loadAverage5, loadAverage15
    case labeledValue, labeledBar, icon, label

    static let defaultsKey = "PulseDeck.MenuBar.CPU.display"
    static let colorKey = "PulseDeck.MenuBar.CPU.distinguishTypes"
    static let backgroundKey = "PulseDeck.MenuBar.CPU.showsBackground"

    var id: Self { self }

    var label: String {
        switch self {
        case .percentage: "Total percentage"
        case .cores: "Individual core bars"
        case .groups: "Core group bars"
        case .pie: "Total usage pie"
        case .history: "History graph (1 minute)"
        case .loadAverage1: "Load average (1 minute)"
        case .loadAverage5: "Load average (5 minutes)"
        case .loadAverage15: "Load average (15 minutes)"
        case .labeledValue: "Label and value"
        case .labeledBar: "Label and bar"
        case .icon: "CPU icon"
        case .label: "CPU label"
        }
    }

    var showsCoreBars: Bool { self == .cores || self == .groups }
    var usesLabel: Bool { self == .labeledValue || self == .labeledBar }
    var supportsGraphBackground: Bool { showsCoreBars || self == .pie || self == .history || self == .labeledBar }

    func colorsByCoreType(scope: CPUMenuScope) -> Bool {
        showsCoreBars || (scope.type != nil && (self == .pie || self == .history || self == .labeledBar))
    }

    private var loadWindow: LoadAverageWindow? {
        switch self {
        case .loadAverage1: .one
        case .loadAverage5: .five
        case .loadAverage15: .fifteen
        default: nil
        }
    }

    var usesLoadAverage: Bool { loadWindow != nil }
    var usesUsageMode: Bool { !usesLoadAverage && self != .label }
    var usesScope: Bool { !usesLoadAverage }

    func loadAverageText(_ load: [Double], locale: Locale = .autoupdatingCurrent) -> String {
        guard let value = loadWindow?.reading(load) else { return "—" }
        return LoadAverageWindow.text(value, locale: locale)
    }

    func loadAverageTitle(_ load: [Double], locale: Locale = .autoupdatingCurrent) -> String {
        guard let window = loadWindow else { return loadAverageText(load, locale: locale) }
        return "Load \(window.rawValue)m " + loadAverageText(load, locale: locale)
    }

    func bars(for sample: Snapshot?, scope: CPUMenuScope = .all, usageMode: CPUUsageMode = .total,
              combineHyperThreads: Bool = false) -> [CPUMenuBar] {
        guard let sample else { return [] }
        switch self {
        case .percentage, .pie, .history, .loadAverage1, .loadAverage5, .loadAverage15, .labeledValue, .labeledBar, .icon, .label:
            return []
        case .cores:
            if combineHyperThreads, scope.type == nil, let cores = sample.physicalCoreExecution {
                return cores.enumerated().map { index, execution in
                    let reading = usageMode.reading(total: execution?.total, execution: execution)
                    return CPUMenuBar(label: "Physical core \(index + 1)", usage: reading.usage, type: nil,
                                      system: reading.system)
                }
            }
            return sample.cores.enumerated().compactMap { index, usage in
                let type = sample.coreType(at: index)
                guard scope.type == nil || type == scope.type else { return nil }
                let execution = sample.coreExecution.flatMap { $0.indices.contains(index) ? $0[index] : nil }
                let reading = usageMode.reading(total: usage, execution: execution)
                return CPUMenuBar(label: "Core \(index + 1)", usage: reading.usage, type: type, system: reading.system)
            }
        case .groups:
            guard let readings = sample.coreGroupUsage, !readings.isEmpty else { return [] }
            return CPUCoreType.allCases.compactMap { type in
                guard scope.type == nil || type == scope.type else { return nil }
                let usage = readings[type.rawValue]
                guard usage != nil || sample.coreTypes?.contains(type) == true else { return nil }
                let reading = usageMode.reading(total: usage, execution: sample.coreGroupExecution?[type.rawValue])
                return CPUMenuBar(label: type.label, usage: reading.usage, type: type, system: reading.system)
            }
        }
    }
}

struct CPUMenuReadout: Codable, Equatable, Identifiable {
    var id = UUID()
    var display: CPUMenuDisplay
    var scope: CPUMenuScope = .all
    var usageMode: CPUUsageMode = .total
    var historyWidth = CPUMenuHistorySample.defaultWidth
    var backgroundVisible: Bool? = nil

    var showsBackground: Bool {
        get { backgroundVisible ?? true }
        set { backgroundVisible = newValue }
    }

    func title(sample: Snapshot?) -> String {
        if display.usesLoadAverage { return display.loadAverageTitle(sample?.load ?? []) }
        if display == .label { return scope.statusLabel }
        return usageMode.statusTitle(scope, sample: sample)
    }

    func percentageText(sample: Snapshot?) -> String {
        let reading = usageMode.reading(total: scope.usage(in: sample), execution: scope.execution(in: sample))
        return (scope.type.map { $0.abbreviation + " " } ?? "") + reading.compactValue
    }
}

struct CPUMenuReadouts: RawRepresentable, Equatable {
    static let defaultsKey = "PulseDeck.MenuBar.CPU.readouts"
    var items: [CPUMenuReadout] = []

    init() {}

    init?(rawValue: String) {
        guard let items = try? JSONDecoder().decode([CPUMenuReadout].self, from: Data(rawValue.utf8)),
              Set(items.map(\.id)).count == items.count,
              items.allSatisfy({ CPUMenuHistorySample.widths.contains($0.historyWidth) }) else { return nil }
        self.items = items
    }

    var rawValue: String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        guard let data = try? encoder.encode(items) else { return "[]" }
        return String(decoding: data, as: UTF8.self)
    }

    mutating func add(beside legacy: CPUMenuReadout) {
        if items.isEmpty { items.append(legacy) }
        let display: CPUMenuDisplay = items.contains { $0.display == .history } ? .percentage : .history
        items.append(CPUMenuReadout(display: display))
    }

    mutating func move(_ id: UUID, by offset: Int) {
        guard let index = items.firstIndex(where: { $0.id == id }),
              items.indices.contains(index + offset) else { return }
        items.swapAt(index, index + offset)
    }
}

struct MenuColorOverrides<Option: RawRepresentable>: RawRepresentable where Option.RawValue == String {
    private var overrides: [String: UInt32] = [:]
    var isEmpty: Bool { overrides.isEmpty }

    init() {}

    init?(rawValue: String) {
        guard let values = try? JSONDecoder().decode([String: UInt32].self, from: Data(rawValue.utf8)),
              values.allSatisfy({ Option(rawValue: $0.key) != nil && $0.value <= 0xFFFFFF })
        else { return nil }
        overrides = values
    }

    var rawValue: String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        guard let data = try? encoder.encode(overrides) else { return "{}" }
        return String(decoding: data, as: UTF8.self)
    }

    func overrideColor(for option: Option) -> Color? {
        guard let rgb = overrides[option.rawValue] else { return nil }
        return Color(.sRGB, red: Double(rgb >> 16) / 255, green: Double((rgb >> 8) & 0xFF) / 255,
                     blue: Double(rgb & 0xFF) / 255)
    }

    mutating func setColor(_ color: Color, for option: Option) {
        guard let rgb = NSColor(color).usingColorSpace(.sRGB) else { return }
        func channel(_ value: CGFloat) -> UInt32 { UInt32((min(1, max(0, value)) * 255).rounded()) }
        overrides[option.rawValue] = channel(rgb.redComponent) << 16 | channel(rgb.greenComponent) << 8 |
            channel(rgb.blueComponent)
    }

    func selection(for option: Option, fallback: Color) -> Color {
        overrideColor(for: option) ?? fallback
    }

    mutating func resetColor(for option: Option) {
        overrides.removeValue(forKey: option.rawValue)
    }
}

typealias CPUCoreColors = MenuColorOverrides<CPUCoreType>

extension CPUCoreColors {
    static var defaultsKey: String { "PulseDeck.MenuBar.CPU.coreColors" }
    static var panelKey: String { "PulseDeck.Panel.CPU.coreColors" }

    func color(for type: CPUCoreType) -> Color {
        selection(for: type, fallback: type.menuColor)
    }
}

enum CPUPanelColor: String {
    case user, system, unclassifiedCore
}

typealias CPUPanelColors = MenuColorOverrides<CPUPanelColor>

extension CPUPanelColors {
    static var defaultsKey: String { "PulseDeck.Panel.CPU.graphColors" }

    func coreColor(for type: CPUCoreType?, coreColors: CPUCoreColors) -> Color? {
        if let type { return coreColors.overrideColor(for: type) }
        return overrideColor(for: .unclassifiedCore)
    }
}

struct MenuColorPicker<Option: RawRepresentable>: View where Option.RawValue == String {
    var title: LocalizedStringKey
    var option: Option
    var fallback: Color
    @Binding var colors: MenuColorOverrides<Option>

    var body: some View {
        ColorPicker(title, selection: Binding(
            get: { colors.selection(for: option, fallback: fallback) },
            set: { colors.setColor($0, for: option) }
        ), supportsOpacity: false)
    }
}

struct CPUCoreColorControls: View {
    @Binding var colors: CPUCoreColors
    var fallback: Color? = nil

    var body: some View {
        ForEach(CPUCoreType.allCases, id: \.self) { type in
            MenuColorPicker(title: LocalizedStringKey(type.label), option: type,
                           fallback: fallback ?? type.menuColor, colors: $colors)
        }
        Button("Reset core colors") { colors = CPUCoreColors() }
            .disabled(colors.isEmpty)
    }
}

struct CPUCoreUsageProgressStyle: ProgressViewStyle {
    let color: Color

    func makeBody(configuration: Configuration) -> some View {
        GeometryReader { geometry in
            Capsule()
                .fill(.secondary.opacity(0.18))
                .overlay(alignment: .leading) {
                    Capsule()
                        .fill(color)
                        .frame(width: geometry.size.width * (configuration.fractionCompleted ?? 0))
                }
        }
        .frame(height: 6)
        .padding(.vertical, 4)
    }
}

struct CPUMenuHistorySample {
    static let duration = MenuHistoryInterval.duration
    static let widthKey = "PulseDeck.MenuBar.CPU.historyWidth"
    static let defaultWidth = 48
    static let widths = 24...120

    let start: Double
    let end: Double
    let usage: Double
    var system: Double? = nil

    static func recent(_ history: [HistoryPoint], endingAt end: Date, scope: CPUMenuScope = .all,
                       usageMode: CPUUsageMode = .total) -> [Self] {
        MenuHistoryInterval.recent(history, endingAt: end).compactMap { interval, point in
            let reading = usageMode.reading(total: scope.usage(in: point), execution: scope.execution(in: point))
            guard let usage = reading.usage else { return nil }
            return Self(start: interval.start, end: interval.end, usage: usage, system: reading.system)
        }
    }
}

struct CPUMenuGraph: View {
    @Environment(\.colorScheme) private var colorScheme
    let display: CPUMenuDisplay
    let usage: Double?
    let history: [CPUMenuHistorySample]
    var scope: CPUMenuScope = .all
    var distinguishTypes = false
    var theme = MenuBarGraphTheme.metricColors
    var system: Double? = nil
    var usageMode: CPUUsageMode = .total
    var historyWidth = CPUMenuHistorySample.defaultWidth
    var coreColors = CPUCoreColors()
    var showsBackground = true

    private var fill: Color {
        let typeColor = distinguishTypes ? scope.type.map(coreColors.color(for:)) : nil
        return typeColor ?? theme.cpuColor
    }
    private var currentUsage: Double? {
        usage.flatMap { (0...1).contains($0) ? $0 : nil }
    }

    var body: some View {
        Group {
            if display == .history {
                if history.isEmpty {
                    Text("—").menuBarText()
                } else {
                    ZStack {
                        CPUMenuHistoryShape(samples: history, system: false).fill(fill)
                        if usageMode == .userAndSystem {
                            CPUMenuHistoryShape(samples: history, system: true).fill(fill.opacity(0.48))
                        }
                    }
                }
            } else if let currentUsage {
                Circle()
                    .strokeBorder(.primary.opacity(0.45), lineWidth: 1)
                    .overlay {
                        Canvas { context, size in
                            context.fill(Self.wedge(in: size, from: 0, to: currentUsage), with: .color(fill))
                            if let system, system > 0 {
                                let end = min(1, currentUsage + system)
                                context.fill(Self.wedge(in: size, from: currentUsage, to: end),
                                             with: .color(fill.opacity(0.48)))
                            }
                        }
                    }
            } else {
                Text("—").menuBarText()
            }
        }
        .frame(width: display == .history ? CGFloat(historyWidth) : 14, height: 14)
        .background {
            if colorScheme == .light && showsBackground {
                if display == .history && !history.isEmpty {
                    RoundedRectangle(cornerRadius: 2).fill(.secondary.opacity(0.18))
                } else if display == .pie && currentUsage != nil {
                    Circle().fill(.secondary.opacity(0.18))
                }
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(usageMode == .total
                            ? scope.accessibilityLabel + (display == .history ? " history, last minute" : " load")
                            : scope.accessibilityLabel + " " + usageMode.rawValue.lowercased()
                                + (display == .history ? ", history for last minute" : ""))
        .accessibilityValue(CPUMenuReading(usage: currentUsage, system: system).spokenValue)
    }

    private static func wedge(in size: CGSize, from start: Double, to end: Double) -> Path {
        var path = Path()
        if start == 0 && end == 1 {
            path.addEllipse(in: CGRect(origin: .zero, size: size))
        } else if end > start {
            let radius = size.width / 2
            let center = CGPoint(x: radius, y: radius)
            path.move(to: center)
            path.addArc(center: center, radius: radius, startAngle: .degrees(360 * start - 90),
                        endAngle: .degrees(360 * end - 90), clockwise: false)
            path.closeSubpath()
        }
        return path
    }
}

private struct CPUMenuHistoryShape: Shape {
    let samples: [CPUMenuHistorySample]
    let system: Bool

    func path(in bounds: CGRect) -> Path {
        var path = Path()
        for sample in samples {
            let base = system ? min(bounds.height, bounds.height * sample.usage) : 0
            let fraction = system ? (sample.system ?? 0) : sample.usage
            let height = sample.system == nil ? max(1, bounds.height * fraction) :
                min(bounds.height - base, bounds.height * fraction)
            guard height > 0, !system || sample.system != nil else { continue }
            path.addRect(CGRect(x: bounds.minX + bounds.width * sample.start, y: bounds.maxY - base - height,
                                width: bounds.width * (sample.end - sample.start), height: height))
        }
        return path
    }
}

struct CPUMenuBar {
    let label: String
    let usage: Double?
    let type: CPUCoreType?
    let system: Double?

    init(label: String, usage: Double?, type: CPUCoreType?, system: Double? = nil) {
        self.label = label
        self.usage = usage.flatMap { $0.isFinite && (0...1).contains($0) ? $0 : nil }
        self.type = type
        self.system = system
    }

    var spokenValue: String {
        label + " " + CPUMenuReading(usage: usage, system: system).spokenValue
    }
}

struct CPUMenuStatus: View {
    @Environment(\.colorScheme) private var colorScheme
    let bars: [CPUMenuBar]
    let showGroupLabels: Bool
    let distinguishTypes: Bool
    var scope: CPUMenuScope = .all
    var theme = MenuBarGraphTheme.metricColors
    var usageMode: CPUUsageMode = .total
    var coreColors = CPUCoreColors()
    var showsBackground = true

    var body: some View {
        HStack(spacing: showGroupLabels ? 5 : 1) {
            ForEach(bars.indices, id: \.self) { index in
                let bar = bars[index]
                HStack(spacing: 2) {
                    if showGroupLabels, let type = bar.type {
                        Text(type.abbreviation).menuBarText(size: 9, weight: .semibold)
                    }
                    meter(for: bar)
                }
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(scope.accessibilityLabel + (usageMode == .total ? " load" : " " + usageMode.rawValue.lowercased()))
        .accessibilityValue(bars.map(\.spokenValue).joined(separator: ", "))
    }

    private func meter(for bar: CPUMenuBar) -> some View {
        let width: CGFloat = showGroupLabels ? 5 : (bars.count > 12 ? 2 : 4)
        let height: CGFloat = 14
        let shape = RoundedRectangle(cornerRadius: 1)
        return ZStack(alignment: .bottom) {
            if let usage = bar.usage {
                if colorScheme == .dark || showsBackground {
                    shape.fill(.secondary.opacity(0.22))
                }
                let userHeight = bar.system == nil ? max(1, height * usage) : height * usage
                if usage > 0 {
                    shape.fill(color(for: bar.type)).frame(height: userHeight)
                }
                if let system = bar.system, system > 0 {
                    shape.fill(color(for: bar.type).opacity(0.48))
                        .frame(height: min(height - userHeight, height * system))
                        .offset(y: -userHeight)
                }
            } else {
                shape.strokeBorder(.secondary.opacity(0.6), style: StrokeStyle(lineWidth: 1, dash: [2, 2]))
            }
        }
        .frame(width: width, height: height)
    }

    private func color(for type: CPUCoreType?) -> Color {
        let typeColor = distinguishTypes ? type.map(coreColors.color(for:)) : nil
        return typeColor ?? theme.cpuColor
    }
}

private extension CPUCoreType {
    var menuColor: Color {
        switch self {
        case .superCore: .purple
        case .performance: .orange
        case .efficiency: .teal
        }
    }
}
