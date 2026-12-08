import AppKit
import SwiftUI

enum MenuBarGraphTheme: String, CaseIterable {
    case metricColors = "Metric colors"
    case accent = "System accent"
    case monochrome = "Monochrome"

    static let lightKey = "PulseDeck.Appearance.lightMenuBarGraphs"
    static let darkKey = "PulseDeck.Appearance.darkMenuBarGraphs"

    var cpuColor: Color { self == .accent ? .accentColor : .primary }

    func colors(for palette: ChartPalette) -> (cpu: Color, memory: Color, gpu: Color) {
        switch self {
        case .metricColors: return palette.colors
        case .accent: return (.accentColor.opacity(0.66), .accentColor, .accentColor.opacity(0.4))
        case .monochrome: return (.primary.opacity(0.58), .primary, .primary.opacity(0.34))
        }
    }
}

enum PanelAppearance: String, CaseIterable {
    case system = "Follow macOS"
    case light = "Light"
    case dark = "Dark"

    static let defaultsKey = "PulseDeck.Appearance.panels"

    @MainActor static func apply(to surface: NSAppearanceCustomization, defaults: UserDefaults = .standard) {
        let choice = defaults.string(forKey: defaultsKey).flatMap(Self.init(rawValue:)) ?? .system
        let name: NSAppearance.Name?
        switch choice {
        case .system: name = nil
        case .light: name = .aqua
        case .dark: name = .darkAqua
        }
        if surface.appearance?.name != name {
            surface.appearance = name.flatMap { NSAppearance(named: $0) }
        }
    }
}

struct AppearancePreferences: DynamicProperty {
    @Environment(\.colorScheme) private var scheme
    @AppStorage(MenuBarGraphTheme.lightKey) var light = MenuBarGraphTheme.metricColors
    @AppStorage(MenuBarGraphTheme.darkKey) var dark = MenuBarGraphTheme.metricColors
    @AppStorage(PanelAppearance.defaultsKey) var panels = PanelAppearance.system

    var menuBarGraphs: MenuBarGraphTheme { scheme == .dark ? dark : light }
}

struct MenuNavigationSurface: ViewModifier {
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    func body(content: Content) -> some View {
        if #available(macOS 26, *), !reduceTransparency {
            content.glassEffect(.regular, in: RoundedRectangle(cornerRadius: 9))
        } else {
            content.background(.quaternary, in: RoundedRectangle(cornerRadius: 7))
        }
    }
}
