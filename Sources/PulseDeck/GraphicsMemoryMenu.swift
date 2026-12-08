import SwiftUI

enum GraphicsMemoryMenuDisplay: String, CaseIterable {
    static let defaultsKey = "menuGraphicsMemoryDisplay"

    case amount = "Memory amount", labeledValue = "Label and value", labeledBar = "Label and bar"
    case history = "History graph"
}

struct GraphicsMemoryMenu {
    static let visibilityKey = "showGPUMemoryItem"
    static let sourceKey = "menuGraphicsMemorySource"

    let graphics: Graphics?

    var value: String {
        if let dedicated = dedicatedMemory {
            let used = bytes(dedicated.used)
            return dedicated.capacity.map { used + " / " + bytes($0) } ?? used
        }
        return bytes(graphics?.memoryInUse)
    }

    var label: String { dedicatedMemory == nil ? "GPU MEM" : "VRAM" }

    var title: String { label + " " + value }

    var barFraction: Double? {
        if let dedicated = dedicatedMemory {
            return Self.fraction(used: dedicated.used, capacity: dedicated.capacity)
        }
        return Self.fraction(used: graphics?.memoryInUse, capacity: graphics?.memoryAllocated)
    }

    var barAccessibilityValue: String {
        guard let barFraction else { return value + ", percentage unavailable" }
        if dedicatedMemory != nil {
            return value + ", " + percent(barFraction) + " of dedicated memory"
        }
        return value + ", " + percent(barFraction) + " of allocated GPU memory"
    }

    static func fraction(used: UInt64?, capacity: UInt64?) -> Double? {
        guard let used, let capacity, capacity > 0, used <= capacity else { return nil }
        return Double(used) / Double(capacity)
    }

    private var hasUsage: Bool {
        if let dedicated = dedicatedMemory {
            return dedicated.used != nil
        }
        return graphics?.memoryInUse != nil
    }

    private var dedicatedMemory: DedicatedGraphicsMemory? {
        guard let memory = graphics?.dedicatedMemory, memory.used != nil || memory.capacity != nil else { return nil }
        return memory
    }

    static func effectiveSource(_ source: String) -> String {
        Graphics.isCompatibilityAccelerator(source) ? "" : source
    }

    static func reading(in readings: [Graphics], source: String) -> Self {
        let source = effectiveSource(source)
        if !source.isEmpty {
            return Self(graphics: readings.first { $0.registryPath == source })
        }
        let sorted = readings.sorted {
            precedes($0.name, $0.registryPath ?? "", $1.name, $1.registryPath ?? "")
        }
        return sorted.map(Self.init(graphics:)).first(where: \.hasUsage) ?? Self(graphics: nil)
    }

    static func orderedDevices(_ names: [String: String]) -> [String] {
        names.keys.sorted { precedes(names[$0, default: ""], $0, names[$1, default: ""], $1) }
    }

    private static func precedes(_ firstName: String, _ firstID: String, _ secondName: String, _ secondID: String) -> Bool {
        let order = firstName.localizedStandardCompare(secondName)
        return order == .orderedSame ? firstID < secondID : order == .orderedAscending
    }
}

struct GraphicsMenuHistorySample {
    static let widthKey = "menuGPUHistoryGraphWidth"
    static let defaultWidth = 48
    static let widths = 24...120

    let interval: MenuHistoryInterval
    let fraction: Double

    static func recent(_ history: [HistoryPoint], endingAt end: Date,
                       reading: (HistoryPoint) -> Double?) -> [Self] {
        MenuHistoryInterval.recent(history, endingAt: end).compactMap { interval, point in
            guard let value = reading(point), (0...1).contains(value) else { return nil }
            return Self(interval: interval, fraction: value)
        }
    }
}

struct GraphicsMenuHistoryGraph: View {
    @Environment(\.colorScheme) private var colorScheme
    let label: String
    let symbol: String
    let style: StatusStyle
    let samples: [GraphicsMenuHistorySample]
    let width: Int
    let color: Color
    let accessibilityValue: String
    var showsBackground = true

    var body: some View {
        HStack(spacing: 4) {
            if style != .value { Image(systemName: symbol) }
            if style != .icon {
                Text(label).menuBarText(size: 9, weight: .medium)
                Group {
                    if samples.isEmpty {
                        Text("—").menuBarText()
                    } else {
                        Canvas { context, size in
                            for sample in samples {
                                let height = max(1, size.height * sample.fraction)
                                let rect = CGRect(x: size.width * sample.interval.start, y: size.height - height,
                                                  width: size.width * (sample.interval.end - sample.interval.start),
                                                  height: height)
                                context.fill(Path(rect), with: .color(color))
                            }
                        }
                    }
                }
                .frame(width: CGFloat(width), height: 14)
                .background {
                    if colorScheme == .light && showsBackground && !samples.isEmpty {
                        RoundedRectangle(cornerRadius: 2).fill(.secondary.opacity(0.18))
                    }
                }
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(label + " history, last minute")
        .accessibilityValue(accessibilityValue)
    }
}

struct LabeledMetricStatus: View {
    @Environment(\.colorScheme) private var colorScheme
    enum Reading {
        case value(String)
        case bar(Double?, color: Color, secondaryFraction: Double = 0)
    }

    let label: String
    let symbol: String
    let style: StatusStyle
    let reading: Reading
    let accessibilityValue: String
    var accessibilityName: String? = nil
    var showsBarBackground = true

    var body: some View {
        HStack(spacing: 4) {
            if style != .value { Image(systemName: symbol) }
            if style != .icon {
                VStack(spacing: 1) {
                    Text(label).menuBarText(size: 8, weight: .medium)
                    readingRow.frame(height: 14)
                }
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(accessibilityName ?? label)
        .accessibilityValue(accessibilityValue)
    }

    @ViewBuilder private var readingRow: some View {
        switch reading {
        case .value(let value):
            valueText(value)
        case .bar(let fraction, let color, let secondaryFraction):
            Group {
                if let fraction, fraction.isFinite, (0...1).contains(fraction) {
                    Capsule().fill(.primary.opacity(colorScheme == .dark || showsBarBackground ? 0.20 : 0))
                        .overlay(alignment: .leading) {
                            HStack(spacing: 0) {
                                color.frame(width: 34 * fraction)
                                color.opacity(0.48).frame(width: 34 * min(1 - fraction, secondaryFraction))
                            }
                            .clipShape(Capsule())
                        }
                        .frame(height: 5)
                        .clipShape(Capsule())
                } else {
                    valueText("—")
                }
            }
            .frame(width: 34)
        }
    }

    private func valueText(_ value: String) -> some View {
        Text(value).menuBarText(size: 10, weight: .medium).monospacedDigit()
    }
}

struct GraphicsMemorySourcePicker: View {
    let names: [String: String]
    @Binding var selection: String

    var body: some View {
        let source = GraphicsMemoryMenu.effectiveSource(selection)
        let choice = Binding(get: { source }, set: { selection = $0 })
        Picker("GPU memory device", selection: choice) {
            Text("Automatic").tag("")
            ForEach(GraphicsMemoryMenu.orderedDevices(names), id: \.self) { id in
                Text(label(id)).tag(id)
            }
            if !source.isEmpty && names[source] == nil {
                Text("Unavailable device").tag(source)
            }
        }
    }

    private func label(_ id: String) -> String {
        let name = names[id, default: id]
        if names.values.filter({ $0 == name }).count > 1, let location = id.split(separator: "/").last {
            return name + " · " + location
        }
        return name
    }
}
