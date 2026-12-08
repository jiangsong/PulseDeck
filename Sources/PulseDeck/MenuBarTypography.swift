import AppKit
import SwiftUI

enum MenuBarFontWeight: String, Codable, CaseIterable {
    static let defaultsKey = "PulseDeck.MenuBar.fontWeight"

    case automatic = "Automatic"
    case light = "Light"
    case regular = "Regular"
    case semibold = "Semibold"
    case bold = "Bold"

    func apply(to font: Font) -> Font {
        switch self {
        case .automatic: font
        case .light: font.weight(.light)
        case .regular: font.weight(.regular)
        case .semibold: font.weight(.semibold)
        case .bold: font.weight(.bold)
        }
    }
}

enum MenuBarFontSize: String, Codable, CaseIterable {
    static let defaultsKey = "PulseDeck.MenuBar.fontSize"

    case small = "Small"
    case standard = "Standard"
    case large = "Large"

    var adjustment: CGFloat {
        switch self {
        case .small: -1
        case .standard: 0
        case .large: 1
        }
    }
}

struct MenuBarTypography: Codable, Equatable {
    static let condensedKey = "PulseDeck.MenuBar.condensedFont"

    var weight = MenuBarFontWeight.automatic
    var size = MenuBarFontSize.standard
    var condensed = false

    func font(size baseSize: CGFloat?, weight baseWeight: Font.Weight) -> Font? {
        if let baseSize {
            return styled(.system(size: baseSize + size.adjustment, weight: baseWeight))
        }
        if size != .standard {
            return styled(.system(size: NSFont.systemFontSize + size.adjustment, weight: baseWeight))
        }
        return weight == .automatic && !condensed ? nil : styled(.body.weight(baseWeight))
    }

    func clockFont(style: ClockFont, size clockSize: ClockFontSize, stacked: Bool) -> Font {
        let clockBase = clockSize.pointSize(stacked: stacked)
        let adjustment = clockSize == .standard ? size.adjustment : 0
        let base: Font
        if let clockBase {
            base = .system(size: clockBase + adjustment)
        } else if adjustment != 0 {
            base = .system(size: NSFont.systemFontSize + adjustment)
        } else {
            base = .body
        }

        // An explicit style on a clock line takes precedence over the shared weight.
        let weighted = style == .regular || style == .condensed ? weight.apply(to: base) : base
        let font = style.apply(to: weighted)
        return condensed ? font.width(.condensed) : font
    }

    private func styled(_ font: Font) -> Font {
        let weighted = weight.apply(to: font)
        return condensed ? weighted.width(.condensed) : weighted
    }
}

private struct MenuBarTypographyKey: EnvironmentKey {
    static let defaultValue = MenuBarTypography()
}

extension EnvironmentValues {
    var menuBarTypography: MenuBarTypography {
        get { self[MenuBarTypographyKey.self] }
        set { self[MenuBarTypographyKey.self] = newValue }
    }
}

private struct MenuBarText: ViewModifier {
    @Environment(\.menuBarTypography) private var typography
    let size: CGFloat?
    let weight: Font.Weight

    func body(content: Content) -> some View {
        content.font(typography.font(size: size, weight: weight))
    }
}

extension View {
    func menuBarText(size: CGFloat? = nil, weight: Font.Weight = .regular) -> some View {
        modifier(MenuBarText(size: size, weight: weight))
    }
}

struct MenuBarTypographyOverrides: RawRepresentable {
    static let defaultsKey = "PulseDeck.MenuBar.metricTypography"
    private var settings: [String: MenuBarTypography] = [:]

    init() {}

    init?(rawValue: String) {
        guard let settings = try? JSONDecoder().decode([String: MenuBarTypography].self, from: Data(rawValue.utf8)),
              settings.keys.allSatisfy({ MenuMetric(rawValue: $0) != nil }) else { return nil }
        self.settings = settings
    }

    var rawValue: String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        guard let data = try? encoder.encode(settings) else { return "{}" }
        return String(decoding: data, as: UTF8.self)
    }

    subscript(_ metric: MenuMetric) -> MenuBarTypography? {
        get { settings[metric.rawValue] }
        set { settings[metric.rawValue] = newValue }
    }
}

struct MenuBarTypographyControls: View {
    @Binding var weight: MenuBarFontWeight
    @Binding var size: MenuBarFontSize
    @Binding var condensed: Bool

    var body: some View {
        Picker("Menu bar font size", selection: $size) {
            ForEach(MenuBarFontSize.allCases, id: \.self) { Text(LocalizedStringKey($0.rawValue)).tag($0) }
        }
        Picker("Menu bar font weight", selection: $weight) {
            ForEach(MenuBarFontWeight.allCases, id: \.self) { Text(LocalizedStringKey($0.rawValue)).tag($0) }
        }
        Toggle("Condensed menu bar text", isOn: $condensed)
    }
}

struct MenuBarMetricTypographyControls: View {
    let metrics: [MenuMetric]
    let shared: MenuBarTypography
    @Binding var overrides: MenuBarTypographyOverrides
    @State private var selected: MenuMetric?

    var body: some View {
        if let metric = selected.flatMap({ metrics.contains($0) ? $0 : nil }) ?? metrics.first {
            let style = Binding(get: { overrides[metric] ?? shared }, set: { overrides[metric] = $0 })
            Picker("Customize menu bar text for", selection: Binding(get: { metric }, set: { selected = $0 })) {
                ForEach(metrics) { Text(LocalizedStringKey($0.rawValue)).tag($0) }
            }
            Toggle("Use shared font settings", isOn: Binding(
                get: { overrides[metric] == nil },
                set: { overrides[metric] = $0 ? nil : shared }
            ))
            if overrides[metric] != nil {
                MenuBarTypographyControls(weight: style.weight, size: style.size, condensed: style.condensed)
            }
        }
    }
}
