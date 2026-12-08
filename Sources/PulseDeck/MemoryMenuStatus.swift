import SwiftUI

enum MemoryMenuDisplay: String, CaseIterable, Identifiable {
    static let defaultsKey = "menuMemoryDisplay"
    static let percentageKey = "menuMemoryPercent"
    static let labelsKey = "menuMemoryUsedFreeLabels"
    static let historyWidthKey = "menuMemoryHistoryGraphWidth"
    static let historyWidths = 24...120
    static let defaultHistoryWidth = 48

    case used = "Used size"
    case remaining = "Remaining size"
    case usedAndFree = "Used and available"
    case percentage = "Used percentage"
    case sizeAndPercentage = "Used size and percentage"
    case pressure = "Memory pressure"
    case labeledUsage = "Memory label and value"
    case labeledUsageBar = "Memory label and bar"
    case labeledPressure = "Pressure label and value"
    case labeledPressureBar = "Pressure label and bar"
    case icon = "Memory icon"
    case paging = "Page in and page out"
    case pagingDots = "Paging activity dots"
    case pagingHistory = "Paging activity graph"
    case bar = "Memory breakdown bar"
    case pie = "Memory breakdown pie"
    case usageHistory = "Memory usage history graph"
    case pressureHistory = "Memory pressure history graph"

    var id: Self { self }
    var usesMemoryHistory: Bool { self == .usageHistory || self == .pressureHistory }
    var usesCustomStatus: Bool {
        usesMemoryHistory || self == .bar || self == .pie ||
        self == .pagingHistory || self == .pagingDots || self == .paging || self == .usedAndFree ||
        self == .labeledUsage || self == .labeledUsageBar ||
        self == .labeledPressure || self == .labeledPressureBar
    }

    func value(_ sample: Snapshot?) -> String {
        let usage = MemoryMenuUsage(sample)
        switch self {
        case .used, .bar, .pie, .usageHistory, .labeledUsage, .labeledUsageBar, .icon:
            return bytes(usage?.used ?? sample?.memory)
        case .remaining: return bytes(usage?.remaining)
        case .usedAndFree: return bytes(usage?.used ?? sample?.memory) + " · " + bytes(usage?.remaining)
        case .percentage: return usage.map { percent($0.fraction) } ?? bytes(sample?.memory)
        case .sizeAndPercentage:
            let size = bytes(usage?.used ?? sample?.memory)
            return usage.map { size + " · " + percent($0.fraction) } ?? size
        case .pressure, .pressureHistory, .labeledPressure, .labeledPressureBar:
            if let fraction = sample?.memoryPressureFraction, (0...1).contains(fraction) { return percent(fraction) }
            return sample?.memoryPressure?.label ?? "—"
        case .paging, .pagingDots, .pagingHistory:
            return "↓ " + rateLabel(sample?.pageIn) + " ↑ " + rateLabel(sample?.pageOut)
        }
    }

    func pagingAccessibilityValue(_ sample: Snapshot?) -> String {
        String(localized: "Page in \(rateLabel(sample?.pageIn)), page out \(rateLabel(sample?.pageOut))")
    }
}

enum MemoryPagingColor: String {
    case pageIn, pageOut, border
    case lightPageIn, lightPageOut, lightBorder
    case darkPageIn, darkPageOut, darkBorder

    static func keys(for scheme: ColorScheme) -> (pageIn: Self, pageOut: Self, border: Self) {
        scheme == .dark ? (.darkPageIn, .darkPageOut, .darkBorder) : (.lightPageIn, .lightPageOut, .lightBorder)
    }
}

typealias MemoryPagingColors = MenuColorOverrides<MemoryPagingColor>

extension MemoryPagingColors {
    static var defaultsKey: String { "PulseDeck.MenuBar.Memory.pagingColors" }
    static var defaultBorder: Color { .secondary.opacity(0.65) }
}

struct MemoryPagingDots: View {
    static let minimumActivePages = 1_024.0
    @Environment(\.colorScheme) private var scheme

    let sample: Snapshot?
    let palette: ChartPalette
    let theme: MenuBarGraphTheme
    let colors: MemoryPagingColors
    let showsBackground: Bool

    var body: some View {
        let keys = MemoryPagingColor.keys(for: scheme)
        let graph = theme.colors(for: palette)
        let pageIn = colors.selection(for: keys.pageIn, fallback: colors.selection(for: .pageIn, fallback: graph.memory))
        let pageOut = colors.selection(for: keys.pageOut, fallback: colors.selection(for: .pageOut, fallback: graph.gpu))
        let border = colors.selection(for: keys.border, fallback: colors.selection(for: .border, fallback: MemoryPagingColors.defaultBorder))
        TransferActivityIndicator(style: .dots,
                                  incoming: sample?.pageInCount.map { Double($0) },
                                  outgoing: sample?.pageOutCount.map { Double($0) },
                                  incomingColor: pageIn, outgoingColor: pageOut,
                                  label: String(localized: "Memory paging"),
                                  value: MemoryMenuDisplay.pagingDots.pagingAccessibilityValue(sample),
                                  showsBackground: showsBackground,
                                  minimumActiveReading: Self.minimumActivePages, borderColor: border)
    }
}

struct MemoryPagingColorControls: View {
    let scheme: ColorScheme
    let theme: MenuBarGraphTheme
    let palette: ChartPalette
    @Binding var colors: MemoryPagingColors

    var body: some View {
        let keys = MemoryPagingColor.keys(for: scheme)
        let graph = theme.colors(for: palette)
        let title: LocalizedStringKey = scheme == .dark ? "Dark mode colors" : "Light mode colors"
        GroupBox(title) {
            VStack(alignment: .leading, spacing: 8) {
                MenuColorPicker(title: "Page in color", option: keys.pageIn,
                                fallback: colors.selection(for: .pageIn, fallback: graph.memory), colors: $colors)
                MenuColorPicker(title: "Page out color", option: keys.pageOut,
                                fallback: colors.selection(for: .pageOut, fallback: graph.gpu), colors: $colors)
                MenuColorPicker(title: "Paging dot border color", option: keys.border,
                                fallback: colors.selection(for: .border, fallback: MemoryPagingColors.defaultBorder),
                                colors: $colors)
            }
        }
    }
}

struct MemoryHistoryBreakdown: Codable {
    let app: Double
    let wired: Double
    let compressed: Double

    init?(_ usage: MemoryMenuUsage?) {
        guard let usage, let app = usage.app, let wired = usage.wired, let compressed = usage.compressed else { return nil }
        let total = Double(usage.total)
        self.app = Double(app) / total
        self.wired = Double(wired) / total
        self.compressed = Double(compressed) / total
    }

    func matches(_ fraction: Double) -> Bool {
        [app, wired, compressed].allSatisfy { (0...1).contains($0) } &&
            abs(app + wired + compressed - fraction) < 0.000001
    }
}

struct MemoryMenuHistorySample {
    let interval: MenuHistoryInterval
    let fraction: Double
    let breakdown: MemoryHistoryBreakdown?

    static func recent(_ history: [HistoryPoint], endingAt end: Date, pressure: Bool) -> [Self] {
        MenuHistoryInterval.recent(history, endingAt: end).compactMap { interval, point in
            let reading = pressure ? point.memoryPressureFraction : point.memory
            guard let fraction = reading, (0...1).contains(fraction) else { return nil }
            let breakdown = point.memoryMenuBreakdown
            return Self(interval: interval, fraction: fraction,
                        breakdown: !pressure && breakdown?.matches(fraction) == true ? breakdown : nil)
        }
    }
}

struct MemoryMenuHistoryGraph: View {
    let samples: [MemoryMenuHistorySample]
    let pressure: Bool
    let width: Int
    let palette: ChartPalette
    let theme: MenuBarGraphTheme
    let currentReading: String

    var body: some View {
        Group {
            if samples.isEmpty {
                Text("—").menuBarText()
            } else {
                Canvas { context, size in
                    let colors = theme.colors(for: palette)
                    for sample in samples {
                        let x = size.width * sample.interval.start
                        let width = size.width * (sample.interval.end - sample.interval.start)
                        let height = max(1, size.height * sample.fraction)
                        let top = size.height - height
                        if let breakdown = sample.breakdown, sample.fraction > 0 {
                            let appTop = max(top, size.height - height * breakdown.app / sample.fraction)
                            let wiredTop = max(top, appTop - height * breakdown.wired / sample.fraction)
                            let bands = [(appTop, size.height, colors.memory), (wiredTop, appTop, colors.cpu),
                                         (top, wiredTop, colors.gpu)]
                            for (lowerY, upperY, color) in bands where upperY > lowerY {
                                let band = CGRect(x: x, y: lowerY, width: width, height: upperY - lowerY)
                                context.fill(Path(band), with: .color(color))
                            }
                        } else {
                            let bounds = CGRect(x: x, y: top, width: width, height: height)
                            context.fill(Path(bounds), with: .color(colors.memory))
                        }
                    }
                }
            }
        }
        .frame(width: CGFloat(width), height: 14)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(pressure ? Text("Memory pressure, last minute") : Text("Memory usage, last minute"))
        .accessibilityValue(currentReading)
    }
}

struct MemoryMenuUsage {
    let total: UInt64
    let used: UInt64
    let wired: UInt64?
    let compressed: UInt64?

    init?(_ sample: Snapshot?) {
        guard let sample, let total = sample.totalMemory, total > 0, let used = sample.memory else { return nil }
        self.total = total
        self.used = min(used, total)
        wired = sample.wired
        compressed = sample.compressed
    }

    var remaining: UInt64 { total - used }
    var fraction: Double { Double(used) / Double(total) }

    var app: UInt64? {
        guard let wired, let compressed, wired <= used, compressed <= used - wired else { return nil }
        return used - wired - compressed
    }

    var spokenValue: String {
        var parts = ["Used \(bytes(used)), \(percent(fraction))", "Remaining \(bytes(remaining))"]
        if let app {
            parts += ["App memory \(bytes(app))", "Wired \(bytes(wired))", "Compressed \(bytes(compressed))"]
        }
        return parts.joined(separator: ", ")
    }
}

struct MemoryMenuGraph: View {
    let usage: MemoryMenuUsage?
    let display: MemoryMenuDisplay
    let palette: ChartPalette
    var theme = MenuBarGraphTheme.metricColors

    var body: some View {
        Group {
            if let usage {
                Canvas { context, size in
                    let bounds = CGRect(origin: .zero, size: size)
                    let track = display == .pie ? Path(ellipseIn: bounds) : Path(roundedRect: bounds, cornerRadius: 2)
                    var clipped = context
                    clipped.clip(to: track)
                    clipped.fill(track, with: .color(.secondary.opacity(0.23)))
                    let colors = theme.colors(for: palette)
                    let segments: [(UInt64, Color)]
                    if let app = usage.app, let wired = usage.wired, let compressed = usage.compressed {
                        segments = [(app, colors.memory), (wired, colors.cpu), (compressed, colors.gpu)]
                    } else {
                        segments = [(usage.used, colors.memory)]
                    }
                    var offset: UInt64 = 0
                    for (amount, color) in segments where amount > 0 {
                        let start = Double(offset) / Double(usage.total)
                        offset += amount
                        let end = Double(offset) / Double(usage.total)
                        let path = display == .pie ? wedge(start: start, end: end, in: bounds) :
                            Path(CGRect(x: size.width * start, y: 0, width: size.width * (end - start), height: size.height))
                        clipped.fill(path, with: .color(color))
                    }
                }
                .frame(height: display == .pie ? 14 : 9)
            } else {
                Text("—").menuBarText()
            }
        }
        .frame(width: display == .pie ? 14 : 42, height: 14)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Memory usage")
        .accessibilityValue(usage?.spokenValue ?? "Unavailable")
    }

    private func wedge(start: Double, end: Double, in bounds: CGRect) -> Path {
        if start == 0 && end == 1 { return Path(ellipseIn: bounds) }
        let center = CGPoint(x: bounds.midX, y: bounds.midY)
        return Path { path in
            path.move(to: center)
            path.addArc(center: center, radius: bounds.width / 2,
                        startAngle: .degrees(360 * start - 90), endAngle: .degrees(360 * end - 90),
                        clockwise: false)
            path.closeSubpath()
        }
    }
}
