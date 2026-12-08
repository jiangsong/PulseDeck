import Network
import SwiftUI

enum NetworkInterfaceStatus: Equatable {
    enum Kind: Equatable {
        case wifi, ethernet, cellular, tunnel, loopback, other

        init(_ type: NWInterface.InterfaceType) {
            switch type {
            case .wifi: self = .wifi
            case .wiredEthernet: self = .ethernet
            case .cellular: self = .cellular
            case .loopback: self = .loopback
            case .other: self = .other
            @unknown default: self = .other
            }
        }

        var symbol: String {
            switch self {
            case .wifi: "wifi"
            case .ethernet: "cable.connector"
            case .cellular: "antenna.radiowaves.left.and.right"
            case .tunnel: "lock.shield"
            case .loopback: "arrow.clockwise"
            case .other: "network"
            }
        }

        var label: String {
            switch self {
            case .wifi: "Wi-Fi"
            case .ethernet: "Ethernet"
            case .cellular: "Cellular"
            case .tunnel: "Tunnel"
            case .loopback: "Loopback"
            case .other: "Network"
            }
        }
    }

    case waiting, offline, active(Kind, String?)

    var connected: Bool? {
        switch self {
        case .waiting: nil
        case .offline: false
        case .active: true
        }
    }

    var symbol: String {
        switch self {
        case .waiting: "network"
        case .offline: "exclamationmark.circle"
        case let .active(kind, _): kind.symbol
        }
    }

    var label: String {
        switch self {
        case .waiting: "Network interface unavailable"
        case .offline: "Network offline"
        case let .active(kind, name):
            name.map { "\(kind.label) (\($0))" } ?? kind.label
        }
    }

    static func read(_ path: NWPath) -> Self {
        guard path.status == .satisfied else { return .offline }
        let interfaces = path.availableInterfaces.map { ($0.name, Kind($0.type)) }
        let used = [NWInterface.InterfaceType.wifi, .wiredEthernet, .cellular, .loopback, .other]
            .filter { path.usesInterfaceType($0) }.map(Kind.init)
        return resolve(primary: NetworkDefaultRoute.current().first?.interface, interfaces: interfaces, used: used)
    }

    static func resolve(primary: String?, interfaces: [(name: String, kind: Kind)], used: [Kind]) -> Self {
        if let primary {
            return .active(classify(primary, kind: interfaces.first { $0.name == primary }?.kind ?? .other), primary)
        }
        let candidates = interfaces.filter { used.contains($0.kind) }
        if candidates.count == 1, let interface = candidates.first {
            return .active(classify(interface.name, kind: interface.kind), interface.name)
        }
        return .active(used.count == 1 ? used[0] : .other, nil)
    }

    private static func classify(_ name: String, kind: Kind) -> Kind {
        let prefix = name.prefix { !$0.isNumber }
        return ["utun", "tun", "ipsec", "ppp"].contains(prefix) ? .tunnel : kind
    }
}

struct NetworkInterfaceStatusIcon: View {
    let status: NetworkInterfaceStatus

    var body: some View {
        Image(systemName: status.symbol)
            .accessibilityLabel(status.label)
            .help(status.label)
    }
}
