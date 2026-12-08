import SwiftUI

struct BatteryMenuEntry {
    let title: String
    let format: BatteryMenuStyle
    let style: StatusStyle
    let phase: BatteryMenuPhase?
    let battery: Battery?

    var usesCustomDisplay: Bool { phase != nil || format != .automatic }
}

struct BatteryMenuStatus: View {
    let entry: BatteryMenuEntry
    let symbol: String
    let palette: ChartPalette
    var theme = MenuBarGraphTheme.metricColors
    var showsGraphBackground = true
    var lowGraphColor: Color = .red

    var body: some View {
        let name = entry.battery?.isChargingOnHold == true
            ? String(localized: "Battery charging on hold")
            : entry.phase.map { "Battery · " + $0.rawValue } ?? "Battery"
        switch entry.format {
        case .stackedValue:
            VStack(spacing: 0) {
                Text("Battery")
                Text(entry.title).monospacedDigit()
            }
            .menuBarText(size: 9)
            .fixedSize()
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(name)
            .accessibilityValue(entry.title)
        case .stackedBar, .gauge:
            if let battery = entry.battery {
                let level = min(1, max(0, battery.percent))
                meter(level, charging: battery.charging)
                    .accessibilityElement(children: .ignore)
                    .accessibilityLabel(name)
                    .accessibilityValue(entry.title.contains(percent(level))
                        ? entry.title : percent(level) + ", " + entry.title)
            } else {
                StatusLabel(title: entry.title, name: name, symbol: symbol, style: entry.style,
                            accessibleTitle: "Unavailable")
            }
        case .horizontalGraph, .horizontalGraphWithValue:
            let battery = entry.battery.flatMap { reading in
                reading.isOnline && (0...1).contains(reading.percent) ? reading : nil
            }
            let isLow = entry.format == .horizontalGraph &&
                battery.map { $0.isDraining && $0.percent <= 0.10 } == true
            HStack(spacing: 3) {
                HorizontalBatteryChargeBar(level: battery?.percent,
                                           color: isLow ? lowGraphColor : theme.colors(for: palette).memory,
                                           indicator: battery.flatMap(HorizontalBatteryPowerIndicator.init))
                if entry.format == .horizontalGraphWithValue {
                    Text(battery == nil ? "—" : entry.title).menuBarText(size: 9).monospacedDigit()
                }
            }
            .fixedSize()
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(Text("Battery"))
            .accessibilityValue(battery.map { reading in
                let state = String(localized: String.LocalizationValue(reading.status))
                return accessibilityText(level: reading.percent) + ", " + state
            } ?? String(localized: "Unavailable"))
        case .verticalGraph, .ringGraph, .pieGraph:
            if let graph = entry.format.graph {
                let battery = entry.battery
                let level = battery?.isOnline == true ? battery?.percent : nil
                HStack(spacing: 3) {
                    BatteryChargeGraph(style: graph, level: level, color: theme.colors(for: palette).memory,
                                       showsBackground: showsGraphBackground)
                    Text(level == nil ? "—" : entry.title)
                        .menuBarText(size: 9).monospacedDigit()
                }
                .fixedSize()
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(name)
                .accessibilityValue(level.map { accessibilityText(level: $0) } ?? String(localized: "Unavailable"))
            }
        default:
            StatusLabel(title: entry.title, name: name, symbol: symbol, style: entry.style)
        }
    }

    private func accessibilityText(level: Double) -> String {
        let charge = percent(level)
        return entry.title.contains(charge) ? entry.title : charge + ", " + entry.title
    }

    @ViewBuilder private func meter(_ level: Double, charging: Bool) -> some View {
        let color = theme.colors(for: palette).memory
        if entry.format == .stackedBar {
            VStack(spacing: 1) {
                Text("Battery · " + entry.title).menuBarText(size: 9).monospacedDigit()
                BatteryChargeTrack(level: level, color: color).frame(height: 3)
            }
            .fixedSize()
        } else {
            BatteryChargeGauge(title: entry.title, level: level, color: color,
                               showCharging: charging && !entry.title.contains("⚡"))
        }
    }
}

enum BatteryMenuColor: String {
    case horizontalLow
}

typealias BatteryMenuColors = MenuColorOverrides<BatteryMenuColor>

extension BatteryMenuColors {
    static var defaultsKey: String { "PulseDeck.MenuBar.Battery.colors" }
}

enum HorizontalBatteryPowerIndicator: String {
    case charging = "bolt.fill"
    case charged = "checkmark"
    case connected = "powerplug"
    case onHold = "pause.fill"

    init?(_ battery: Battery) {
        if battery.isChargingOnHold {
            self = .onHold
            return
        }
        switch BatteryMenuPhase(battery) {
        case .charging: self = .charging
        case .charged: self = .charged
        case nil where battery.isOnACPower: self = .connected
        case .discharging, nil: return nil
        }
    }
}

struct HorizontalBatteryChargeBar: View {
    let level: Double?
    let color: Color
    var indicator: HorizontalBatteryPowerIndicator? = nil

    var body: some View {
        HStack(spacing: 1) {
            ZStack {
                RoundedRectangle(cornerRadius: 3)
                    .strokeBorder(.primary.opacity(0.55), lineWidth: 1)
                if let level {
                    BatteryChargeTrack(level: level, color: color)
                        .clipShape(RoundedRectangle(cornerRadius: 1.5))
                        .padding(2)
                } else {
                    Capsule().fill(.secondary).frame(width: 5, height: 1)
                }
            }
            .frame(width: 24, height: 10)
            Capsule().fill(.primary.opacity(0.55)).frame(width: 2, height: 4)
            ZStack {
                if let indicator {
                    Image(systemName: indicator.rawValue)
                        .font(.system(size: 8, weight: .semibold))
                }
            }
            .frame(width: 10, height: 10)
        }
    }
}

enum BatteryChargeGraphStyle {
    case vertical, ring, pie
}

struct BatteryChargeGraph: View {
    @Environment(\.colorScheme) private var colorScheme
    private let height: CGFloat = 14

    let style: BatteryChargeGraphStyle
    let level: Double?
    let color: Color
    let showsBackground: Bool

    var body: some View {
        let fraction = level.flatMap { $0.isFinite && (0...1).contains($0) ? $0 : nil }
        Group {
            if let fraction {
                let showsTrack = colorScheme == .light && showsBackground
                let track = Color.secondary.opacity(0.22)
                switch style {
                case .vertical:
                    GeometryReader { geometry in
                        ZStack(alignment: .bottom) {
                            Rectangle().fill(showsTrack ? track : .clear)
                            Rectangle().fill(color).frame(height: geometry.size.height * fraction)
                        }
                        .clipShape(RoundedRectangle(cornerRadius: 2))
                        .overlay { RoundedRectangle(cornerRadius: 2).strokeBorder(.primary.opacity(0.25), lineWidth: 0.5) }
                    }
                case .ring:
                    ZStack {
                        Circle().strokeBorder(.primary.opacity(0.25), lineWidth: 0.5)
                        if showsTrack {
                            Circle().strokeBorder(track, lineWidth: 3)
                        }
                        if fraction > 0 {
                            Circle().inset(by: 1.5).trim(from: 0, to: fraction)
                                .stroke(color, lineWidth: 3).rotationEffect(.degrees(-90))
                        }
                    }
                case .pie:
                    ZStack {
                        Circle().strokeBorder(.primary.opacity(0.25), lineWidth: 0.5)
                        if showsTrack {
                            Circle().fill(track)
                        }
                        if fraction == 1 {
                            Circle().fill(color)
                        } else if fraction > 0 {
                            Path { path in
                                let radius = height / 2
                                let center = CGPoint(x: radius, y: radius)
                                path.move(to: center)
                                path.addArc(center: center, radius: radius, startAngle: .degrees(-90),
                                            endAngle: .degrees(-90 + fraction * 360), clockwise: false)
                                path.closeSubpath()
                            }
                            .fill(color)
                        }
                    }
                }
            } else {
                Capsule().fill(.secondary.opacity(0.6)).frame(width: 5, height: 1)
            }
        }
        .frame(width: style == .vertical ? height / 2 : height, height: height)
    }
}

struct BatteryChargeGauge: View {
    let title: String
    let level: Double?
    let color: Color
    var showCharging = false

    var body: some View {
        HStack(spacing: 2) {
            if showCharging {
                Image(systemName: "bolt.fill").font(.system(size: 8))
            }
            Text(title).menuBarText(size: 10, weight: .medium).monospacedDigit()
        }
        .fixedSize()
        .padding(.horizontal, 5)
        .frame(minWidth: 31, minHeight: 16)
        .background { BatteryChargeTrack(level: level, color: color.opacity(0.36)) }
        .overlay { Capsule().strokeBorder(.primary.opacity(0.28), lineWidth: 0.5) }
    }
}

private struct BatteryChargeTrack: View {
    let level: Double?
    let color: Color

    var body: some View {
        GeometryReader { geometry in
            ZStack(alignment: .leading) {
                Rectangle().fill(.primary.opacity(0.10))
                if let level {
                    Rectangle().fill(color).frame(width: geometry.size.width * level)
                }
            }
            .clipShape(Capsule())
        }
    }
}
