import SwiftUI
import SystemConfiguration

struct EthernetLink: Identifiable, Sendable {
    struct Medium: Sendable {
        enum Duplex: Sendable { case full, half }

        let name: String
        let options: [String]?

        init?(_ data: [String: Any]?) {
            guard let name = data?[kSCPropNetEthernetMediaSubType as String] as? String,
                  !name.isEmpty else { return nil }
            self.name = name
            options = data?[kSCPropNetEthernetMediaOptions as String] as? [String]
        }

        var megabitsPerSecond: Double? {
            let medium = name.lowercased()
            let label = medium.hasPrefix("pciexpress-")
                ? medium.dropFirst("pciexpress-".count)
                : medium[...]
            let number = label.prefix { $0.isASCII && ($0.isNumber || $0 == ".") }
            guard let value = Double(number), value.isFinite, value > 0 else { return nil }
            let unit = label.dropFirst(number.count)
            if unit.hasPrefix("gbase") || unit.hasPrefix("g-") || unit == "g" { return value * 1_000 }
            if unit.hasPrefix("base") || unit.hasPrefix("m-") { return value }
            return nil
        }

        var duplex: Duplex? {
            let full = options?.contains("full-duplex") == true
            let half = options?.contains("half-duplex") == true
            guard full != half else { return nil }
            return full ? .full : .half
        }

        var flowControl: Bool? { options?.contains("flow-control") }
    }

    let id: String
    let name: String?
    let macAddress: String?
    let isActive: Bool?
    let configured: Medium?
    private let active: Medium?

    init(id: String, name: String?, macAddress: String?, isActive: Bool?, configured: Medium?, active: Medium?) {
        self.id = id
        self.name = name
        self.macAddress = macAddress
        self.isActive = isActive
        self.configured = configured
        self.active = active
    }

    var negotiated: Medium? {
        guard isActive == true, let active,
              !["none", "auto", "autoselect", "manual"].contains(active.name.lowercased()) else { return nil }
        return active
    }

    static func read() -> [Self] {
        let store = SCDynamicStoreCreate(nil, "PulseDeck Ethernet" as CFString, nil, nil)
        let interfaces = SCNetworkInterfaceCopyAll() as? [SCNetworkInterface] ?? []
        return interfaces.compactMap { interface -> Self? in
            guard SCNetworkInterfaceGetInterfaceType(interface) == kSCNetworkInterfaceTypeEthernet,
                  let bsdName = SCNetworkInterfaceGetBSDName(interface) else { return nil }
            let linkKey = SCDynamicStoreKeyCreateNetworkInterfaceEntity(
                nil, kSCDynamicStoreDomainState, bsdName, kSCEntNetLink
            )
            let state = store.flatMap { SCDynamicStoreCopyValue($0, linkKey) } as? [String: Any]
            var configured: Unmanaged<CFDictionary>?
            var active: Unmanaged<CFDictionary>?
            SCNetworkInterfaceCopyMediaOptions(interface, &configured, &active, nil, false)
            return Self(
                id: bsdName as String,
                name: SCNetworkInterfaceGetLocalizedDisplayName(interface) as String?,
                macAddress: SCNetworkInterfaceGetHardwareAddressString(interface) as String?,
                isActive: state?[kSCPropNetLinkActive as String] as? Bool,
                configured: Medium(configured?.takeRetainedValue() as? [String: Any]),
                active: Medium(active?.takeRetainedValue() as? [String: Any])
            )
        }.sorted { $0.id.localizedStandardCompare($1.id) == .orderedAscending }
    }
}

struct EthernetLinkRow: View {
    let link: EthernetLink

    var body: some View {
        let negotiated = link.negotiated
        VStack(alignment: .leading, spacing: 4) {
            Text(link.name ?? link.id).font(.subheadline.weight(.semibold))
            LabeledContent("BSD interface", value: link.id)
            LabeledContent("MAC address") {
                Text(link.macAddress ?? "—").monospaced().textSelection(.enabled)
            }
            LabeledContent("Link status") {
                switch link.isActive {
                case true?: Text("Connected")
                case false?: Text("Disconnected")
                case nil: Text("—")
                }
            }
            LabeledContent("Configured medium", value: link.configured?.name ?? "—")
            LabeledContent("Active medium", value: negotiated?.name ?? "—")
            LabeledContent("Link speed") {
                if let speed = negotiated?.megabitsPerSecond {
                    let format = FloatingPointFormatStyle<Double>.number.precision(.fractionLength(0...3))
                    if speed >= 1_000 { Text("\(speed / 1_000, format: format) Gbps") }
                    else { Text("\(speed, format: format) Mbps") }
                } else {
                    Text("—")
                }
            }
            LabeledContent("Duplex") {
                switch negotiated?.duplex {
                case .full?: Text("Full duplex")
                case .half?: Text("Half duplex")
                case nil: Text("—")
                }
            }
            LabeledContent("Flow control") {
                switch negotiated?.flowControl {
                case true?: Text("Enabled")
                case false?: Text("Disabled")
                case nil: Text("—")
                }
            }
        }
        .font(.caption)
    }
}
