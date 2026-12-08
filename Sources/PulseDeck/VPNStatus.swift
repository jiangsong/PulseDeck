import SwiftUI

enum VPNStatus: String, Sendable {
    case connected = "VPN connected"
    case tunnelDetected = "VPN tunnel detected"
    case disconnected = "VPN disconnected"
    case connecting = "VPN connecting"
    case disconnecting = "VPN disconnecting"
    case unavailable = "VPN status unavailable"

    var symbol: String {
        switch self {
        case .connected, .tunnelDetected: return "lock.shield.fill"
        case .disconnected: return "lock.open"
        case .connecting, .disconnecting: return "arrow.triangle.2.circlepath"
        case .unavailable: return "questionmark.circle"
        }
    }

    static func read() -> Self {
        let output = SupplementalReader.run("/usr/sbin/scutil", ["--nc", "list"])
            .flatMap { String(data: $0, encoding: .utf8) }
        return resolve(service: output.map(parseServiceList) ?? .unavailable, tunnel: hasTunnelEndpoint())
    }

    static func resolve(service: Self, tunnel: @autoclosure () -> Bool?) -> Self {
        guard service == .disconnected || service == .unavailable else { return service }
        switch tunnel() {
        case true?: return .tunnelDetected
        case false?: return service
        case nil: return .unavailable
        }
    }

    private static func hasTunnelEndpoint() -> Bool? {
        var head: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&head) == 0 else { return nil }
        defer { freeifaddrs(head) }

        var next = head
        while let entry = next {
            let interface = entry.pointee
            next = interface.ifa_next
            guard let name = interface.ifa_name, let source = interface.ifa_addr,
                  let peer = interface.ifa_dstaddr,
                  hasTunnelEndpoint(interface: String(cString: name), flags: interface.ifa_flags,
                                    source: source, peer: peer) else { continue }
            return true
        }
        return false
    }

    static func hasTunnelEndpoint(interface: String, flags: UInt32,
                                  source: UnsafePointer<sockaddr>, peer: UnsafePointer<sockaddr>) -> Bool {
        let required = UInt32(IFF_UP | IFF_RUNNING | IFF_POINTOPOINT)
        guard flags & required == required, interface.hasPrefix("utun"),
              source.pointee.sa_family == peer.pointee.sa_family else { return false }
        return hasRoutableAddress(source) && hasRoutableAddress(peer)
    }

    private static func hasRoutableAddress(_ socketAddress: UnsafePointer<sockaddr>) -> Bool {
        switch Int32(socketAddress.pointee.sa_family) {
        case AF_INET where Int(socketAddress.pointee.sa_len) >= MemoryLayout<sockaddr_in>.size:
            let address = socketAddress.withMemoryRebound(to: sockaddr_in.self, capacity: 1) {
                UInt32(bigEndian: $0.pointee.sin_addr.s_addr)
            }
            let firstOctet = address >> 24
            return firstOctet > 0 && firstOctet != 127 && firstOctet < 224 && address >> 16 != 0xA9FE
        case AF_INET6 where Int(socketAddress.pointee.sa_len) >= MemoryLayout<sockaddr_in6>.size:
            var address = socketAddress.withMemoryRebound(to: sockaddr_in6.self, capacity: 1) {
                $0.pointee.sin6_addr
            }
            // Global unicast and unique local addresses are meaningful tunnel endpoints.
            return withUnsafeBytes(of: &address) { $0[0] & 0xE0 == 0x20 || $0[0] & 0xFE == 0xFC }
        default:
            return false
        }
    }

    static func parseServiceList(_ output: String) -> Self {
        let lines = output.split(whereSeparator: \.isNewline)
        guard lines.first?.hasPrefix("Available network connection services") == true else { return .unavailable }
        let states = lines.dropFirst().filter { $0.hasPrefix("*") }.map { line -> Self in
            guard let end = line.firstIndex(of: ")") else { return .unavailable }
            let prefix = line[..<end].dropFirst().trimmingCharacters(in: .whitespaces)
            switch prefix {
            case "(Connected": return .connected
            case "(Connecting": return .connecting
            case "(Disconnecting": return .disconnecting
            case "(Disconnected": return .disconnected
            default: return .unavailable
            }
        }
        return [.connected, .connecting, .disconnecting, .unavailable].first { states.contains($0) } ?? .disconnected
    }
}

enum VPNIndicatorVisibility: String, CaseIterable, Identifiable {
    static let defaultsKey = "PulseDeck.MenuBar.Network.vpnVisibility"

    case always = "Always"
    case connected = "While connected"
    case disconnected = "While disconnected"
    case never = "Never"

    var id: Self { self }

    init(whenConnected: Bool, whenDisconnected: Bool) {
        switch (whenConnected, whenDisconnected) {
        case (true, true): self = .always
        case (true, false): self = .connected
        case (false, true): self = .disconnected
        case (false, false): self = .never
        }
    }

    var whenConnected: Bool {
        get { self == .always || self == .connected }
        set { self = Self(whenConnected: newValue, whenDisconnected: whenDisconnected) }
    }

    var whenDisconnected: Bool {
        get { self == .always || self == .disconnected }
        set { self = Self(whenConnected: whenConnected, whenDisconnected: newValue) }
    }

    func shows(_ status: VPNStatus) -> Bool {
        switch self {
        case .always: return true
        case .connected: return status == .connected || status == .tunnelDetected || status == .disconnecting
        case .disconnected: return status == .disconnected || status == .connecting
        case .never: return false
        }
    }
}

struct VPNIndicatorSettings: View {
    @Binding var visibility: VPNIndicatorVisibility

    var body: some View {
        Toggle("Show VPN indicator when connected", isOn: $visibility.whenConnected)
        Toggle("Show VPN indicator when disconnected", isOn: $visibility.whenDisconnected)
        Button("Reset VPN indicator visibility", action: resetVisibility)
            .disabled(visibility == .always)
    }

    func resetVisibility() {
        visibility = .always
    }
}

struct VPNStatusIcon: View {
    let status: VPNStatus

    var body: some View {
        Image(systemName: status.symbol)
            .accessibilityLabel(status.rawValue)
            .help(status.rawValue)
    }
}
