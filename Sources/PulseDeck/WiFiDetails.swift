import CoreLocation
import CoreWLAN
import SwiftUI

struct WiFiLink: Identifiable, Sendable {
    let id: String
    let poweredOn: Bool
    var networkName: String? = nil
    var accessPoint: String? = nil
    var standard: String? = nil
    var channel: String? = nil
    var signal: Int? = nil
    var noise: Int? = nil
    var transmitRate: Double? = nil
    var security: String? = nil

    var hasLink: Bool {
        standard != nil || signal != nil || transmitRate != nil || networkName != nil || accessPoint != nil
    }

    var signalToNoise: Int? {
        guard let signal, let noise else { return nil }
        return signal - noise
    }

    static func read(includeIdentifiers: Bool) -> [Self] {
        (CWWiFiClient.shared().interfaces() ?? []).compactMap { radio in
            guard let name = radio.interfaceName else { return nil }
            let poweredOn = radio.powerOn()
            guard poweredOn else { return Self(id: name, poweredOn: false) }
            let rssi = radio.rssiValue()
            let noise = radio.noiseMeasurement()
            let rate = radio.transmitRate()
            var link = Self(id: name, poweredOn: true,
                            networkName: includeIdentifiers ? radio.ssid().flatMap(nonempty) : nil,
                            accessPoint: includeIdentifiers ? radio.bssid().flatMap(nonempty) : nil,
                            standard: standardLabel(radio.activePHYMode()),
                            channel: radio.wlanChannel().flatMap(channelLabel),
                            signal: rssi < 0 ? rssi : nil,
                            noise: noise < 0 ? noise : nil,
                            transmitRate: rate.isFinite && rate > 0 ? rate : nil)
            if link.hasLink { link.security = securityLabel(radio.security()) }
            return link
        }.sorted { $0.id.localizedStandardCompare($1.id) == .orderedAscending }
    }

    private static func nonempty(_ value: String) -> String? {
        value.isEmpty ? nil : value
    }

    private static func standardLabel(_ mode: CWPHYMode) -> String? {
        switch mode {
        case .mode11a: return "802.11a"
        case .mode11b: return "802.11b"
        case .mode11g: return "802.11g"
        case .mode11n: return "Wi-Fi 4 (802.11n)"
        case .mode11ac: return "Wi-Fi 5 (802.11ac)"
        case .mode11ax: return "802.11ax"
        case .mode11be: return "Wi-Fi 7 (802.11be)"
        default: return nil
        }
    }

    private static func channelLabel(_ channel: CWChannel) -> String? {
        guard channel.channelNumber > 0 else { return nil }
        let band: String?
        switch channel.channelBand {
        case .band2GHz: band = "2.4 GHz"
        case .band5GHz: band = "5 GHz"
        case .band6GHz: band = "6 GHz"
        default: band = nil
        }
        let width: String?
        switch channel.channelWidth {
        case .width20MHz: width = "20 MHz"
        case .width40MHz: width = "40 MHz"
        case .width80MHz: width = "80 MHz"
        case .width160MHz: width = "160 MHz"
        default: width = nil
        }
        return [String(channel.channelNumber), band, width].compactMap { $0 }.joined(separator: " · ")
    }

    private static func securityLabel(_ security: CWSecurity) -> String? {
        switch security {
        case .none: return "Open"
        case .wpaPersonal: return "WPA Personal"
        case .wpaPersonalMixed: return "WPA/WPA2 Personal"
        case .wpa2Personal: return "WPA2 Personal"
        case .wpa3Personal: return "WPA3 Personal"
        case .wpa3Transition: return "WPA2/WPA3 Personal"
        case .wpaEnterprise: return "WPA Enterprise"
        case .wpaEnterpriseMixed: return "WPA/WPA2 Enterprise"
        case .wpa2Enterprise: return "WPA2 Enterprise"
        case .wpa3Enterprise: return "WPA3 Enterprise"
        case .personal: return "Personal"
        case .enterprise: return "Enterprise"
        case .oweTransition: return "Enhanced Open transition"
        default: return nil
        }
    }
}

@MainActor final class WiFiLocationPermission: NSObject, ObservableObject, CLLocationManagerDelegate {
    @Published private(set) var status: CLAuthorizationStatus = .notDetermined
    private let manager = CLLocationManager()

    override init() {
        super.init()
        manager.delegate = self
        refresh()
    }

    var isAllowed: Bool { status == .authorizedAlways }

    func request() { manager.requestWhenInUseAuthorization() }

    nonisolated func locationManagerDidChangeAuthorization(_ manager: CLLocationManager) {
        Task { @MainActor [weak self] in self?.refresh() }
    }

    private func refresh() { status = manager.authorizationStatus }
}

struct WiFiIdentityPermission: View {
    @ObservedObject var permission: WiFiLocationPermission

    var body: some View {
        if permission.status == .notDetermined {
            Button("Allow Wi-Fi Network Names") { permission.request() }
        } else if !permission.isAllowed {
            Text("Allow PulseDeck in System Settings → Privacy & Security → Location Services to see Wi-Fi network names.")
                .font(.caption).foregroundStyle(.secondary)
        }
    }
}

struct WiFiMenuPermission: View {
    @StateObject private var permission = WiFiLocationPermission()

    var body: some View {
        WiFiIdentityPermission(permission: permission)
    }
}

protocol WiFiPowerRadio {
    var interfaceName: String? { get }
    func powerOn() -> Bool
    func setPower(_ power: Bool) throws
}

extension CWInterface: WiFiPowerRadio {}

actor WiFiPowerControl {
    static let shared = WiFiPowerControl()

    private let radios: @Sendable () -> [any WiFiPowerRadio]

    init(radios: @escaping @Sendable () -> [any WiFiPowerRadio] = {
        CWWiFiClient.shared().interfaces() ?? []
    }) {
        self.radios = radios
    }

    func setPower(_ poweredOn: Bool, on interface: String) throws {
        guard let radio = radios().first(where: { $0.interfaceName == interface }) else {
            throw Failure.interfaceUnavailable
        }
        if radio.powerOn() != poweredOn {
            try radio.setPower(poweredOn)
        }
    }

    private enum Failure: LocalizedError {
        case interfaceUnavailable

        var errorDescription: String? {
            String(localized: "The selected Wi-Fi interface is no longer available.")
        }
    }
}

struct WiFiDetails: View {
    let selectedInterface: String
    var interfaceVisibility = NetworkInterfaceVisibility()
    @StateObject private var permission = WiFiLocationPermission()
    @State private var links: [WiFiLink]?
    @State private var selectedRadio: WiFiLink?
    @State private var confirmsPowerOff = false
    @State private var changingInterface: String?
    @State private var powerError: String?
    @State private var powerChangeCount = 0

    private var visibleLinks: [WiFiLink] {
        (links ?? []).filter { interfaceVisibility.includes($0.id, in: selectedInterface) }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            if links != nil {
                if visibleLinks.isEmpty {
                    Text("No Wi-Fi radio for the selected interface").foregroundStyle(.secondary)
                }
                ForEach(visibleLinks) { link in
                    WiFiLinkRows(link: link, showsIdentifiers: permission.isAllowed)
                    WiFiPowerButton(link: link, changingInterface: changingInterface) {
                        if link.poweredOn {
                            selectedRadio = link
                            confirmsPowerOff = true
                        } else {
                            changePower(true, on: link.id)
                        }
                    }
                }
                if let powerError {
                    Text(powerError).font(.caption).foregroundStyle(.secondary)
                }
                if visibleLinks.contains(where: \.hasLink) { WiFiIdentityPermission(permission: permission) }
            } else {
                ProgressView("Reading Wi-Fi details…")
            }
        }
        .confirmationDialog("Turn Off Wi-Fi?", isPresented: $confirmsPowerOff, presenting: selectedRadio) { link in
            Button("Turn Off Wi-Fi", role: .destructive) { changePower(false, on: link.id) }
        } message: { link in
            Text("Turning off Wi-Fi on \(link.id) can interrupt network connections.")
        }
        .task(id: permission.isAllowed) {
            let includeIdentifiers = permission.isAllowed
            while !Task.isCancelled {
                if changingInterface == nil {
                    let changeCount = powerChangeCount
                    let observed = await readLinks(includeIdentifiers: includeIdentifiers)
                    guard !Task.isCancelled else { return }
                    if changeCount == powerChangeCount { links = observed }
                }
                try? await Task.sleep(for: .seconds(5))
            }
        }
    }

    private func changePower(_ poweredOn: Bool, on interface: String) {
        guard changingInterface == nil, visibleLinks.contains(where: { $0.id == interface }) else { return }
        powerChangeCount += 1
        changingInterface = interface
        powerError = nil
        Task {
            defer { changingInterface = nil }
            do {
                try await WiFiPowerControl.shared.setPower(poweredOn, on: interface)
            } catch {
                powerError = String(localized: "Wi-Fi on \(interface): \(error.localizedDescription)")
            }
            let includeIdentifiers = permission.isAllowed
            let observed = await readLinks(includeIdentifiers: includeIdentifiers)
            if includeIdentifiers == permission.isAllowed { links = observed }
        }
    }

    private func readLinks(includeIdentifiers: Bool) async -> [WiFiLink] {
        await Task.detached(priority: .utility) {
            WiFiLink.read(includeIdentifiers: includeIdentifiers)
        }.value
    }
}

struct WiFiPowerButton: View {
    let link: WiFiLink
    let changingInterface: String?
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            if changingInterface == link.id {
                Text("Changing Wi-Fi power…")
            } else {
                Text(link.poweredOn ? "Turn Off Wi-Fi" : "Turn On Wi-Fi")
            }
        }
        .disabled(changingInterface != nil)
        .font(.caption)
    }
}

struct WiFiLinkRows: View {
    let link: WiFiLink
    let showsIdentifiers: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("Wi-Fi · \(link.id)").font(.subheadline.weight(.semibold))
            if link.hasLink {
                if showsIdentifiers {
                    row("Network name (SSID)", link.networkName)
                    row("Access point (BSSID)", link.accessPoint)
                }
                row("Standard", link.standard)
                row("Channel", link.channel)
                row("Signal (RSSI)", link.signal.map { "\($0) dBm" })
                row("Noise", link.noise.map { "\($0) dBm" })
                row("Signal-to-noise ratio", link.signalToNoise.map { "\($0) dB" })
                row("Transmit link rate", link.transmitRate.map {
                    $0.formatted(.number.precision(.fractionLength(0...1))) + " Mbps"
                })
                row("Security", link.security)
            } else {
                Text(link.poweredOn ? "No active link reported" : "Wi-Fi is off")
                    .foregroundStyle(.secondary)
            }
        }
    }

    private func row(_ label: String, _ value: String?) -> some View {
        LabeledContent(label, value: value ?? "—")
            .font(.caption)
            .monospacedDigit()
            .textSelection(.enabled)
    }
}
