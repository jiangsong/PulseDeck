import SwiftUI
import SystemConfiguration

enum InternetStatus: String, CaseIterable, Identifiable {
    case connected, noInternet, noAddress, disconnected, checking

    var id: Self { self }

    var label: LocalizedStringKey {
        switch self {
        case .connected: "Internet available"
        case .noInternet: "Internet unreachable"
        case .noAddress: "No usable IP address"
        case .disconnected: "Network disconnected"
        case .checking: "Internet status pending"
        }
    }

    var defaultColor: UInt32 {
        switch self {
        case .connected: 0x62BA46
        case .noInternet: 0xF7821B
        case .noAddress: 0xFFC600
        case .disconnected: 0xFF5257
        case .checking: 0x8E8E93
        }
    }
}

enum InternetLinkState: Equatable {
    case waiting, disconnected, noAddress, localOnly, routed

    func status(probe: Bool?) -> InternetStatus {
        switch self {
        case .waiting: return .checking
        case .disconnected: return .disconnected
        case .noAddress: return .noAddress
        case .localOnly: return .noInternet
        case .routed:
            guard let probe else { return .checking }
            return probe ? .connected : .noInternet
        }
    }

    static func resolve(interface: NetworkInterfaceStatus, routes: [NetworkDefaultRoute],
                        addresses: [InterfaceAddress]?, activeLinks: Set<String>?) -> Self {
        let addressed = addresses.map { Set($0.filter(\.canObserveChanges).map(\.interface)) }
        switch interface {
        case .waiting:
            return .waiting
        case .offline:
            guard let activeLinks else { return .waiting }
            guard !activeLinks.isEmpty else { return .disconnected }
            guard let addressed else { return .waiting }
            return activeLinks.isDisjoint(with: addressed) ? .noAddress : .localOnly
        case let .active(_, name):
            // IPv4 and IPv6 can have different primary interfaces.
            var candidates = Set(routes.map(\.interface))
            if let name { candidates.insert(name) }
            if let addressed, !candidates.isEmpty, candidates.isDisjoint(with: addressed) {
                return .noAddress
            }
            return .routed
        }
    }

    static func physicalLinkActivity() -> [String: Bool]? {
        guard let store = SCDynamicStoreCreate(nil, "PulseDeck" as CFString, nil, nil),
              let links = SCDynamicStoreCopyMultiple(
                store, nil, ["State:/Network/Interface/en[0-9]+/Link"] as CFArray
              ) as? [String: [String: Any]] else { return nil }
        return Dictionary(uniqueKeysWithValues: links.compactMap { key, value in
            guard let active = value[kSCPropNetLinkActive as String] as? Bool,
                  let name = key.split(separator: "/").dropLast().last else { return nil }
            return (String(name), active)
        })
    }
}

struct InterfaceInternetTarget: Hashable, Sendable {
    let name: String
    let addresses: Set<String>

    static func resolve(_ name: String, addresses: [InterfaceAddress]?,
                        interfaces: [NetworkInterface]?, physicalLinks: [String: Bool]?) -> Observation {
        guard let addresses else { return .waiting }
        let own = addresses.filter { $0.interface == name }
        let hasLink = physicalLinks?[name] ?? interfaces?.first { $0.name == name }?.isUp ?? !own.isEmpty
        guard hasLink else { return .disconnected }
        let usable = Set(own.filter(\.canObserveChanges).map(\.host))
        return usable.isEmpty ? .noAddress : .ready(Self(name: name, addresses: usable))
    }

    enum Observation {
        case waiting, disconnected, noAddress, ready(InterfaceInternetTarget)

        var target: InterfaceInternetTarget? {
            if case let .ready(target) = self { return target }
            return nil
        }

        func status(readings: [InterfaceInternetTarget: Bool]) -> InternetStatus {
            switch self {
            case .waiting: return .checking
            case .disconnected: return .disconnected
            case .noAddress: return .noAddress
            case let .ready(target): return InternetLinkState.routed.status(probe: readings[target])
            }
        }
    }
}

struct InternetStatusDotAppearance: RawRepresentable {
    static let defaultsKey = "menuInternetStatusDotAppearance"

    struct Preference: Codable, Equatable {
        var visible = true
        var rgb: UInt32
    }

    private var overrides: [String: Preference] = [:]
    var isEmpty: Bool { overrides.isEmpty }

    init() {}

    init?(rawValue: String) {
        guard let values = try? JSONDecoder().decode([String: Preference].self, from: Data(rawValue.utf8)),
              values.allSatisfy({ key, value in
                  InternetStatus(rawValue: key).map { $0 != .checking } == true && value.rgb <= 0xFFFFFF
              }) else { return nil }
        overrides = values
    }

    var rawValue: String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        guard let data = try? encoder.encode(overrides) else { return "{}" }
        return String(decoding: data, as: UTF8.self)
    }

    subscript(status: InternetStatus) -> Preference {
        get { overrides[status.rawValue] ?? Preference(rgb: status.defaultColor) }
        set { overrides[status.rawValue] = newValue }
    }

    func color(for status: InternetStatus) -> Color {
        let rgb = self[status].rgb
        return Color(.sRGB, red: Double(rgb >> 16) / 255, green: Double((rgb >> 8) & 0xFF) / 255,
                     blue: Double(rgb & 0xFF) / 255)
    }

    mutating func setColor(_ color: Color, for status: InternetStatus) {
        guard let rgb = NSColor(color).usingColorSpace(.sRGB) else { return }
        let red = UInt32((min(1, max(0, rgb.redComponent)) * 255).rounded())
        let green = UInt32((min(1, max(0, rgb.greenComponent)) * 255).rounded())
        let blue = UInt32((min(1, max(0, rgb.blueComponent)) * 255).rounded())
        self[status].rgb = (red << 16) | (green << 8) | blue
    }
}

struct InternetStatusDot: View {
    let status: InternetStatus
    let appearance: InternetStatusDotAppearance

    var body: some View {
        if appearance[status].visible {
            Circle().fill(appearance.color(for: status)).frame(width: 8, height: 8)
                .accessibilityLabel(Text(status.label))
                .help(Text(status.label))
        }
    }
}

struct InternetStatusDotSettings: View {
    @Binding var appearance: InternetStatusDotAppearance

    var body: some View {
        DisclosureGroup("Internet status dot appearance") {
            ForEach(InternetStatus.allCases.filter { $0 != .checking }) { status in
                HStack {
                    Toggle(status.label, isOn: Binding(
                        get: { appearance[status].visible },
                        set: { appearance[status].visible = $0 }
                    ))
                    Spacer()
                    ColorPicker(selection: Binding(
                        get: { appearance.color(for: status) },
                        set: { appearance.setColor($0, for: status) }
                    ), supportsOpacity: false) {
                        Text(status.label)
                    }
                    .labelsHidden()
                }
            }
            Button("Reset Internet status dot appearance", action: resetAppearance)
                .disabled(appearance.isEmpty)
        }
    }

    func resetAppearance() {
        appearance = InternetStatusDotAppearance()
    }
}
