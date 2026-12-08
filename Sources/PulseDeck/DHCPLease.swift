import Security
import SwiftUI
import SystemConfiguration

struct DHCPLease: Equatable, Sendable {
    let serviceID: String
    let interface: String
    let name: String

    enum Renewal: Equatable, Sendable {
        case requested, unavailable, rejected

        var message: String {
            switch self {
            case .requested: "DHCP renewal requested."
            case .unavailable: "The selected DHCP service has changed. Choose an interface and try again."
            case .rejected: "macOS could not request a DHCP renewal."
            }
        }
    }

    static func current(selection: String) -> Self? {
        guard let prefs = SCPreferencesCreate(nil, "PulseDeck DHCP" as CFString, nil) else { return nil }
        return resolve(selection: selection, preferences: prefs)?.lease
    }

    func renew(selection: String) -> Renewal {
        guard Self.current(selection: selection) == self else { return .unavailable }
        var authorization: AuthorizationRef?
        guard AuthorizationCreate(nil, nil, [], &authorization) == errAuthorizationSuccess,
              let authorization else { return .rejected }
        defer { AuthorizationFree(authorization, []) }
        guard let prefs = SCPreferencesCreateWithAuthorization(nil, "PulseDeck DHCP" as CFString, nil, authorization) else {
            return .rejected
        }
        guard let current = Self.resolve(selection: selection, preferences: prefs), current.lease == self else {
            return .unavailable
        }
        return withExtendedLifetime(prefs) {
            SCNetworkInterfaceForceConfigurationRefresh(current.handle) ? .requested : .rejected
        }
    }

    static func choose(selection: String, primaryID: String?, from leases: [Self]) -> Self? {
        if selection.isEmpty { return leases.first { $0.serviceID == primaryID } }
        let matching = leases.filter { $0.interface == selection }
        if matching.count == 1 { return matching.first }
        return matching.first { $0.serviceID == primaryID }
    }

    private static func resolve(selection: String, preferences: SCPreferences) -> (lease: Self, handle: SCNetworkInterface)? {
        guard let location = SCNetworkSetCopyCurrent(preferences),
              let services = SCNetworkSetCopyServices(location) as? [SCNetworkService] else { return nil }
        let candidates = services.compactMap { service -> (lease: Self, handle: SCNetworkInterface)? in
            guard SCNetworkServiceGetEnabled(service),
                  let ipv4 = SCNetworkServiceCopyProtocol(service, kSCNetworkProtocolTypeIPv4),
                  SCNetworkProtocolGetEnabled(ipv4),
                  let configuration = SCNetworkProtocolGetConfiguration(ipv4) as? [String: Any],
                  configuration[kSCPropNetIPv4ConfigMethod as String] as? String == kSCValNetIPv4ConfigMethodDHCP as String,
                  let handle = SCNetworkServiceGetInterface(service),
                  let interface = SCNetworkInterfaceGetBSDName(handle) as String?,
                  let id = SCNetworkServiceGetServiceID(service) as String? else { return nil }
            let name = SCNetworkServiceGetName(service) as String? ?? interface
            return (Self(serviceID: id, interface: interface, name: name), handle)
        }
        let global = SCDynamicStoreCreate(nil, "PulseDeck DHCP" as CFString, nil, nil).flatMap {
            SCDynamicStoreCopyValue($0, NetworkDefaultRoute.Family.ipv4.stateKey as CFString) as? [String: Any]
        }
        let primaryID = global?[kSCDynamicStorePropNetPrimaryService as String] as? String
        guard let chosen = choose(selection: selection, primaryID: primaryID, from: candidates.map(\.lease)) else { return nil }
        return candidates.first { $0.lease == chosen }
    }
}

struct DHCPLeaseControls: View {
    let selection: String
    let connected: Set<String>
    let paused: Bool

    @State private var lease: DHCPLease?
    @State private var confirmation: DHCPLease?
    @State private var renewing = false
    @State private var result: DHCPLease.Renewal?

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            if let lease, connected.contains(lease.interface) {
                Button(renewing ? "Requesting…" : "Renew DHCP Lease") {
                    confirmation = lease
                }
                .disabled(paused || renewing)
                .accessibilityHint("Renews the IPv4 lease for \(lease.name).")
            }
            if let result { Text(result.message).font(.caption).foregroundStyle(.secondary) }
        }
        .confirmationDialog("Renew DHCP lease?", isPresented: Binding(
            get: { confirmation != nil }, set: { if !$0 { confirmation = nil } }
        ), presenting: confirmation) { target in
            Button("Renew \(target.name)") { request(target) }
                .disabled(paused || renewing || !connected.contains(target.interface))
            Button("Cancel", role: .cancel) {}
        } message: { target in
            Text("Renewing the IPv4 lease for \(target.name) (\(target.interface)) may briefly interrupt network connections.")
        }
        .task {
            while !Task.isCancelled {
                let latest = DHCPLease.current(selection: selection)
                if latest != lease {
                    lease = latest
                    result = nil
                }
                try? await Task.sleep(for: .seconds(5))
            }
        }
    }

    private func request(_ target: DHCPLease) {
        guard !paused, !renewing, connected.contains(target.interface) else { return }
        renewing = true
        result = nil
        let selection = selection
        Task {
            result = await Task.detached(priority: .userInitiated) { target.renew(selection: selection) }.value
            renewing = false
        }
    }
}
