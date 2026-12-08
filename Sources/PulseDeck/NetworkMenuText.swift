import SwiftUI

enum NetworkMenuTextRole: String, Identifiable, CaseIterable {
    case download, upload, ping, statusPing, label

    var id: Self { self }

    var title: LocalizedStringKey {
        switch self {
        case .download: "Download color"
        case .upload: "Upload color"
        case .ping, .statusPing: "Ping value color"
        case .label: "Network label color"
        }
    }
}

extension NetworkDisplay {
    var textColorRoles: [NetworkMenuTextRole] {
        switch self {
        case .download: [.download]
        case .upload: [.upload]
        case .both, .stackedRates: [.download, .upload]
        case .ping: [.ping]
        case .pingAndStatus: [.statusPing]
        case .label: [.label]
        default: []
        }
    }
}

struct NetworkMenuTextColor: RawRepresentable {
    let role: NetworkMenuTextRole
    let scheme: ColorScheme

    init(_ role: NetworkMenuTextRole, scheme: ColorScheme) {
        self.role = role
        self.scheme = scheme
    }

    init?(rawValue: String) {
        let parts = rawValue.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 2, let role = NetworkMenuTextRole(rawValue: String(parts[0])) else { return nil }
        switch parts[1] {
        case "light": self.init(role, scheme: .light)
        case "dark": self.init(role, scheme: .dark)
        default: return nil
        }
    }

    var rawValue: String { role.rawValue + (scheme == .dark ? ".dark" : ".light") }
}

typealias NetworkMenuTextColors = MenuColorOverrides<NetworkMenuTextColor>

extension NetworkMenuTextColors {
    static var defaultsKey: String { "PulseDeck.MenuBar.Network.textColors" }

    func color(_ role: NetworkMenuTextRole, scheme: ColorScheme) -> Color {
        selection(for: NetworkMenuTextColor(role, scheme: scheme), fallback: .primary)
    }
}

struct NetworkMenuTextColorSettings: View {
    let roles: [NetworkMenuTextRole]
    @Binding var colors: NetworkMenuTextColors

    private var options: [NetworkMenuTextColor] {
        [.light, .dark].flatMap { scheme in roles.map { NetworkMenuTextColor($0, scheme: scheme) } }
    }

    var body: some View {
        DisclosureGroup("Network text colors") {
            controls("Light appearance", scheme: .light)
            controls("Dark appearance", scheme: .dark)
            Button("Reset network text colors", action: resetColors)
                .disabled(options.allSatisfy { colors.overrideColor(for: $0) == nil })
        }
    }

    private func controls(_ title: LocalizedStringKey, scheme: ColorScheme) -> some View {
        Group {
            Text(title).font(.caption).foregroundStyle(.secondary)
            ForEach(roles) { role in
                MenuColorPicker(title: role.title, option: NetworkMenuTextColor(role, scheme: scheme),
                                fallback: .primary, colors: $colors)
            }
        }
    }

    func resetColors() {
        var updated = colors
        for option in options { updated.resetColor(for: option) }
        colors = updated
    }
}
