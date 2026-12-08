import SwiftUI

enum WiFiMenuColorRole: String, Identifiable {
    case name, stackedLabel, stackedName

    var id: Self { self }
    var title: LocalizedStringKey { self == .stackedLabel ? "Wi-Fi label color" : "Wi-Fi network name color" }
    var defaultColor: Color { self == .stackedLabel ? .secondary : .primary }
}

struct WiFiMenuColor: RawRepresentable {
    let role: WiFiMenuColorRole
    let scheme: ColorScheme?

    init(_ role: WiFiMenuColorRole, scheme: ColorScheme? = nil) {
        self.role = role
        self.scheme = scheme
    }

    init?(rawValue: String) {
        let parts = rawValue.split(separator: ".", omittingEmptySubsequences: false)
        guard let first = parts.first, let role = WiFiMenuColorRole(rawValue: String(first)) else { return nil }
        switch parts.count {
        case 1: self.init(role)
        case 2 where parts[1] == "light": self.init(role, scheme: .light)
        case 2 where parts[1] == "dark": self.init(role, scheme: .dark)
        default: return nil
        }
    }

    var rawValue: String {
        guard let scheme else { return role.rawValue }
        return role.rawValue + (scheme == .dark ? ".dark" : ".light")
    }
}

typealias WiFiMenuColors = MenuColorOverrides<WiFiMenuColor>

extension WiFiMenuColors {
    static var defaultsKey: String { "PulseDeck.MenuBar.Network.wifiColors" }

    func sharedColor(for role: WiFiMenuColorRole) -> Color {
        selection(for: WiFiMenuColor(role), fallback: role.defaultColor)
    }

    func color(_ role: WiFiMenuColorRole, scheme: ColorScheme) -> Color {
        selection(for: WiFiMenuColor(role, scheme: scheme), fallback: sharedColor(for: role))
    }
}

struct WiFiMenuReadout: View {
    let display: NetworkDisplay
    let name: String?
    let colors: WiFiMenuColors
    @Environment(\.colorScheme) private var colorScheme

    static var label: String { String(localized: "Wi-Fi") }

    var body: some View {
        if display == .wifiLabelAndName {
            VStack(alignment: .leading, spacing: -1) {
                Text(verbatim: Self.label)
                    .menuBarText(size: 8, weight: .semibold)
                    .foregroundStyle(colors.color(.stackedLabel, scheme: colorScheme))
                Text(verbatim: name ?? "")
                    .menuBarText(size: 10)
                    .foregroundStyle(colors.color(.stackedName, scheme: colorScheme))
            }
            .fixedSize()
        } else {
            Text(verbatim: name ?? "—")
                .menuBarText()
                .foregroundStyle(colors.color(.name, scheme: colorScheme))
        }
    }
}

struct WiFiMenuColorSettings: View {
    let display: NetworkDisplay
    @Binding var colors: WiFiMenuColors

    private var roles: [WiFiMenuColorRole] {
        display == .wifiLabelAndName ? [.stackedLabel, .stackedName] : [.name]
    }

    private var options: [WiFiMenuColor] {
        roles.flatMap { role in
            [WiFiMenuColor(role), WiFiMenuColor(role, scheme: .light), WiFiMenuColor(role, scheme: .dark)]
        }
    }

    var body: some View {
        controls("Light appearance", scheme: .light)
        controls("Dark appearance", scheme: .dark)
        Button("Reset Wi-Fi colors", action: resetColors)
            .disabled(options.allSatisfy { colors.overrideColor(for: $0) == nil })
    }

    private func controls(_ title: LocalizedStringKey, scheme: ColorScheme) -> some View {
        Group {
            Text(title).font(.caption).foregroundStyle(.secondary)
            ForEach(roles) { role in
                MenuColorPicker(title: role.title, option: WiFiMenuColor(role, scheme: scheme),
                                fallback: colors.sharedColor(for: role), colors: $colors)
            }
        }
    }

    func resetColors() {
        var updated = colors
        for option in options { updated.resetColor(for: option) }
        colors = updated
    }
}
