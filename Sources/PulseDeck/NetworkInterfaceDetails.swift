import AppKit
import SwiftUI
import SystemConfiguration

enum LocalAddressGroup: Int, CaseIterable, Identifiable {
    case ipv4, securedIPv6, temporaryIPv6, dynamicIPv6, otherIPv6

    var id: Self { self }
    var mask: Int { 1 << rawValue }
    var title: String {
        switch self {
        case .ipv4: return "IPv4"
        case .securedIPv6: return "Secured IPv6"
        case .temporaryIPv6: return "Temporary IPv6"
        case .dynamicIPv6: return "Dynamic IPv6"
        case .otherIPv6: return "Other IPv6"
        }
    }
}

struct LocalAddressVisibility: RawRepresentable {
    static let defaultsKey = "PulseDeck.Network.localAddressVisibility"
    private static let allGroups = LocalAddressGroup.allCases.reduce(0) { $0 | $1.mask }
    private(set) var rawValue: Int

    init() { rawValue = Self.allGroups }

    init?(rawValue: Int) {
        guard (rawValue & ~Self.allGroups) == 0 else { return nil }
        self.rawValue = rawValue
    }

    func includes(_ group: LocalAddressGroup) -> Bool { rawValue & group.mask != 0 }

    mutating func setVisible(_ visible: Bool, group: LocalAddressGroup) {
        rawValue = visible ? rawValue | group.mask : rawValue & ~group.mask
    }
}

struct NetworkAddressCopyButton: View {
    let address: String
    let onCopied: () -> Void

    var body: some View {
        Button {
            if Self.copy(address, to: .general) { onCopied() }
        } label: {
            Image(systemName: "document.on.document")
        }
        .buttonStyle(.borderless)
        .help("Copy address")
        .accessibilityLabel("Copy address")
        .accessibilityValue(Text(verbatim: address))
    }

    static func copy(_ address: String, to pasteboard: NSPasteboard) -> Bool {
        pasteboard.clearContents()
        return pasteboard.setString(address, forType: .string)
    }
}

struct LocalAddressList: View {
    let addresses: [InterfaceAddress]
    @Binding var visibility: LocalAddressVisibility
    let onAddressCopied: () -> Void

    var body: some View {
        let groups = Dictionary(grouping: addresses.filter { visibility.includes($0.group) }, by: \.group)
        DisclosureGroup("Filter addresses") {
            VStack(alignment: .leading, spacing: 4) {
                ForEach(LocalAddressGroup.allCases) { group in
                    Toggle(group.title, isOn: Binding(
                        get: { visibility.includes(group) },
                        set: { visibility.setVisible($0, group: group) }
                    ))
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.top, 6)
        }
        if groups.isEmpty {
            Text(addresses.isEmpty ? "No local addresses" : "No addresses match the filters")
                .foregroundStyle(.secondary)
        }
        ForEach(LocalAddressGroup.allCases) { group in
            if let readings = groups[group] {
                VStack(alignment: .leading, spacing: 4) {
                    Text(group.title).font(.subheadline.weight(.semibold))
                    ForEach(readings) { address in
                        VStack(alignment: .leading, spacing: 2) {
                            HStack {
                                Text(address.display).font(.system(.caption, design: .monospaced)).textSelection(.enabled)
                                Spacer(minLength: 4)
                                NetworkAddressCopyButton(address: address.host, onCopied: onAddressCopied)
                            }
                            if address.family == .ipv4 {
                                LabeledContent("Subnet mask") {
                                    Text(address.subnetMask ?? "—").monospacedDigit().textSelection(.enabled)
                                }
                                .font(.caption)
                            }
                        }
                    }
                }
            }
        }
    }
}

struct NetworkInterfaceVisibility: RawRepresentable {
    static let defaultsKey = "PulseDeck.Network.interfaceVisibility"
    static let selectionKey = "PulseDeck.Network.interface"

    var hidden: Set<String> = []

    init() {}

    init?(rawValue: String) {
        guard let names = try? JSONDecoder().decode([String].self, from: Data(rawValue.utf8)),
              !names.contains("") else { return nil }
        hidden = Set(names)
    }

    var rawValue: String {
        guard let encoded = try? JSONEncoder().encode(hidden.sorted()) else { return "[]" }
        return String(decoding: encoded, as: UTF8.self)
    }

    func displaySelection(_ selection: String) -> String {
        hidden.contains(selection) ? "" : selection
    }

    func includes(_ interface: String, in selection: String) -> Bool {
        !hidden.contains(interface) && (selection.isEmpty || interface == selection)
    }
}

struct EthernetLinkDetails: View {
    let selection: String
    let visibility: NetworkInterfaceVisibility
    let paused: Bool
    @State private var expanded = false
    @State private var links: [EthernetLink]?

    var body: some View {
        DisclosureGroup("Wired interface details", isExpanded: $expanded) {
            if paused {
                Text("Monitoring paused").foregroundStyle(.secondary)
            } else if let links {
                let visible = links.filter { visibility.includes($0.id, in: selection) }
                if visible.isEmpty {
                    Text("No wired interfaces in this selection").foregroundStyle(.secondary)
                } else {
                    VStack(alignment: .leading, spacing: 10) {
                        ForEach(visible) { link in
                            EthernetLinkRow(link: link)
                        }
                    }
                }
            } else {
                ProgressView().controlSize(.small)
            }
        }
        .task(id: expanded && !paused) {
            links = nil
            guard expanded, !paused else { return }
            while !Task.isCancelled {
                let readings = await Task.detached(priority: .utility) { EthernetLink.read() }.value
                guard !Task.isCancelled else { return }
                links = readings
                do { try await Task.sleep(for: .seconds(5)) }
                catch { return }
            }
        }
    }
}

struct NetworkDefaultRoute: Identifiable, Equatable, Sendable {
    enum Family: String, CaseIterable, Sendable {
        case ipv4 = "IPv4", ipv6 = "IPv6"

        var stateKey: String {
            let entity = self == .ipv4 ? kSCEntNetIPv4 : kSCEntNetIPv6
            return SCDynamicStoreKeyCreateNetworkGlobalEntity(nil, kSCDynamicStoreDomainState, entity) as String
        }

        var routerKey: String { (self == .ipv4 ? kSCPropNetIPv4Router : kSCPropNetIPv6Router) as String }
    }

    let family: Family
    let interface: String
    let router: String?

    var id: Family { family }

    static func current() -> [Self] {
        guard let store = SCDynamicStoreCreate(nil, "PulseDeck" as CFString, nil, nil) else { return [] }
        return read(in: store) ?? []
    }

    static func read(in store: SCDynamicStore) -> [Self]? {
        guard let state = SCDynamicStoreCopyMultiple(store, Family.allCases.map(\.stateKey) as CFArray, nil)
                as? [String: [String: Any]] else { return nil }
        return decode(state)
    }

    static func decode(_ state: [String: [String: Any]]) -> [Self] {
        Family.allCases.compactMap { family in
            guard let properties = state[family.stateKey],
                  let interface = properties[kSCDynamicStorePropNetPrimaryInterface as String] as? String,
                  !interface.isEmpty else { return nil }
            let router = properties[family.routerKey] as? String
            return Self(family: family, interface: interface, router: router?.isEmpty == false ? router : nil)
        }
    }
}

struct NetworkDNSServers: Equatable, Sendable {
    var global: [String] = []
    var byInterface: [String: [String]] = [:]

    private static let globalKey = "State:/Network/Global/DNS"
    private static let servicePrefix = "State:/Network/Service/"
    private static let setupPrefix = "Setup:/Network/Service/"
    private static let interfaceKey = kSCPropInterfaceName as String
    private static let addressKey = kSCPropNetDNSServerAddresses as String

    static func current() -> Self {
        let keys = [globalKey] + NetworkDefaultRoute.Family.allCases.map(\.stateKey)
        let patterns = [servicePrefix + "[^/]+/(IPv4|IPv6|DNS)", setupPrefix + "[^/]+/DNS"]
        guard let store = SCDynamicStoreCreate(nil, "PulseDeck DNS" as CFString, nil, nil),
              let state = SCDynamicStoreCopyMultiple(store, keys as CFArray, patterns as CFArray)
                  as? [String: [String: Any]] else { return Self() }
        return decode(state)
    }

    static func decode(_ state: [String: [String: Any]]) -> Self {
        func addresses(_ key: String) -> [String]? {
            (state[key]?[addressKey] as? [String])?.filter { !$0.isEmpty }
        }
        func addresses(forService service: String) -> [String] {
            addresses(servicePrefix + service + "/DNS") ?? addresses(setupPrefix + service + "/DNS") ?? []
        }

        var interfacesByService: [String: Set<String>] = [:]
        for (key, properties) in state where key.hasPrefix(servicePrefix) && (key.hasSuffix("/IPv4") || key.hasSuffix("/IPv6")) {
            guard let interface = properties[interfaceKey] as? String, !interface.isEmpty else { continue }
            let service = String(key.dropFirst(servicePrefix.count).dropLast(5))
            interfacesByService[service, default: []].insert(interface)
        }
        var primaryServices: [String] = []
        for family in NetworkDefaultRoute.Family.allCases {
            guard let properties = state[family.stateKey],
                  let service = properties[kSCDynamicStorePropNetPrimaryService as String] as? String,
                  let interface = properties[kSCDynamicStorePropNetPrimaryInterface as String] as? String,
                  !service.isEmpty, !interface.isEmpty else { continue }
            primaryServices.append(service)
            interfacesByService[service, default: []].insert(interface)
        }
        let serviceOrder = unique(primaryServices + interfacesByService.keys.sorted())
        var perInterface: [String: [String]] = [:]
        for service in serviceOrder {
            let servers = addresses(forService: service)
            guard !servers.isEmpty else { continue }
            for interface in interfacesByService[service] ?? [] {
                perInterface[interface, default: []].append(contentsOf: servers)
            }
        }
        return Self(global: unique(addresses(globalKey) ?? primaryServices.flatMap { addresses(forService: $0) }),
                    byInterface: perInterface.mapValues(unique))
    }

    private static func unique(_ values: [String]) -> [String] {
        var seen = Set<String>()
        return values.filter { seen.insert($0).inserted }
    }
}

struct NetworkDNSServerList: View {
    let servers: [String]

    var body: some View {
        if !servers.isEmpty {
            VStack(alignment: .leading, spacing: 4) {
                Text("DNS servers").font(.subheadline.weight(.semibold))
                ForEach(servers, id: \.self) { server in
                    Text(server).font(.system(.caption, design: .monospaced)).textSelection(.enabled)
                }
            }
        }
    }
}

enum NetworkPanelColor: String {
    case receive, send, interfaceIcon

    var defaultColor: Color {
        switch self {
        case .receive: .mint
        case .send: .blue
        case .interfaceIcon: .secondary
        }
    }
}

typealias NetworkPanelColors = MenuColorOverrides<NetworkPanelColor>

extension NetworkPanelColors {
    static var defaultsKey: String { "PulseDeck.Panel.Network.colors" }

    func color(for role: NetworkPanelColor) -> Color {
        selection(for: role, fallback: role.defaultColor)
    }
}

struct NetworkInterfaceControls: View {
    let choices: Set<String>
    let connected: Set<String>
    @Binding var storedSelection: String
    @Binding var visibility: NetworkInterfaceVisibility
    var iconColor: Color = .secondary

    var body: some View {
        let ordered = choices.sorted { $0.localizedStandardCompare($1) == .orderedAscending }
        let selected = Binding(get: { visibility.displaySelection(storedSelection) }, set: { storedSelection = $0 })
        VStack(alignment: .leading, spacing: 8) {
            Picker("Network interface", selection: selected) {
                Text("Mac total").tag("")
                ForEach(ordered.filter { visibility.includes($0, in: "") }, id: \.self) { name in
                    label(for: name).tag(name)
                }
            }
            if !ordered.isEmpty || !visibility.hidden.isEmpty {
                DisclosureGroup("Manage interfaces") {
                    VStack(alignment: .leading, spacing: 8) {
                        ForEach(ordered, id: \.self) { name in
                            Toggle(isOn: Binding(
                                get: { !visibility.hidden.contains(name) },
                                set: { shown in
                                    if shown { visibility.hidden.remove(name) }
                                    else { visibility.hidden.insert(name) }
                                }
                            )) {
                                label(for: name)
                            }
                        }
                        if !visibility.hidden.isEmpty {
                            Button("Show all interfaces") { visibility.hidden.removeAll() }
                        }
                    }
                    .padding(.top, 6)
                }
            }
        }
    }

    private func label(for name: String) -> some View {
        let isConnected = connected.contains(name)
        return HStack {
            Image(systemName: isConnected ? "network" : "exclamationmark.circle")
                .foregroundStyle(iconColor)
                .accessibilityHidden(true)
            Text(isConnected ? name : "\(name) (disconnected)")
        }
    }
}
