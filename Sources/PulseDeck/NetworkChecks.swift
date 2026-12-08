import CoreWLAN
import Foundation
import SwiftUI
import SystemConfiguration

struct InternetCheckEndpoint: Equatable, Sendable {
    static let defaultsKey = "PulseDeck.Network.internetCheckAddress"
    let url: URL

    init?(_ input: String) {
        let address = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !address.isEmpty, address.utf8.count <= 2048,
              address.rangeOfCharacter(from: .whitespacesAndNewlines.union(.controlCharacters)) == nil,
              !address.contains("\\"), !address.hasPrefix("/") else { return nil }
        let absolute = address.contains("://") ? address : "https://" + address
        guard var parts = URLComponents(string: absolute), parts.scheme?.lowercased() == "https",
              let host = parts.host, !host.isEmpty,
              parts.user == nil, parts.password == nil, parts.fragment == nil,
              parts.port.map({ (1...65535).contains($0) }) ?? true else { return nil }
        parts.scheme = "https"
        parts.host = host.lowercased()
        if parts.port == 443 { parts.port = nil }
        if parts.path.isEmpty { parts.path = "/" }
        guard let url = parts.url else { return nil }
        self.url = url
    }
}

struct InternetCheckEndpointField: View {
    @Binding var address: String
    @State private var input = ""

    var body: some View {
        let candidate = InternetCheckEndpoint(input)
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                TextField("Host or HTTPS address", text: $input)
                    .onSubmit(apply)
                Button("Apply", action: apply)
                    .disabled(candidate == nil || candidate == InternetCheckEndpoint(address))
                Button("Use defaults") {
                    address = ""
                    input = ""
                }
                .disabled(address.isEmpty && input.isEmpty)
            }
            Text(!input.isEmpty && candidate == nil
                 ? "Enter a host or an HTTPS address without credentials or a fragment."
                 : "Ping & Status and internet alerts use this server when set. Defaults check Apple and Cloudflare.")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
        .onAppear { input = address }
        .onChange(of: address) { input = $0 }
    }

    private func apply() {
        guard let candidate = InternetCheckEndpoint(input) else { return }
        address = candidate.url.absoluteString
        input = address
    }
}

private final class InternetCheckRedirects: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}

enum PublicIPFamily: String, CaseIterable, Sendable {
    case ipv4 = "IPv4", ipv6 = "IPv6"

    init(address: String) {
        self = address.contains(":") ? .ipv6 : .ipv4
    }

    var lookupURL: URL {
        URL(string: self == .ipv4 ? "https://api.ipify.org" : "https://api6.ipify.org")!
    }
}

enum PublicIPDisplay: String, CaseIterable {
    case both = "IPv4 and IPv6", ipv4 = "IPv4 only", ipv6 = "IPv6 only"

    static let defaultsKey = "PulseDeck.Network.publicIPDisplay"

    var families: [PublicIPFamily] {
        switch self {
        case .both: return PublicIPFamily.allCases
        case .ipv4: return [.ipv4]
        case .ipv6: return [.ipv6]
        }
    }
}

enum PublicIPReading: Equatable {
    case checking(String?), available(String), unavailable(String?), lastSeen(String)

    var isChecking: Bool {
        if case .checking = self { return true }
        return false
    }

    var lastAddress: String? {
        switch self {
        case let .available(address), let .lastSeen(address): return address
        case let .checking(address), let .unavailable(address): return address
        }
    }

    var display: String {
        switch self {
        case let .available(address): return address
        case .checking: return "Checking…"
        case .unavailable, .lastSeen:
            return lastAddress.map { "\($0) · Last seen" } ?? "Unavailable"
        }
    }

    var country: PublicIPCountry? {
        lastAddress.flatMap { IPCountryDirectory.bundled?.country(for: $0) }
    }
}

@MainActor final class NetworkChecks: ObservableObject {
    @Published private(set) var internetAvailable: Bool?
    @Published private(set) var interfaceInternet: [InterfaceInternetTarget: Bool] = [:]
    @Published private(set) var publicIPReadings: [PublicIPFamily: PublicIPReading] = [:]
    @Published private var pingReadings: [NetworkPingTarget: NetworkPingReading] = [:]
    @Published private(set) var identity = NetworkIdentity()
    private var primaryPingTarget: NetworkPingTarget?
    private var pingRequests: [NetworkPingTarget: Task<Void, Never>] = [:]
    private var nextPingChecks: [NetworkPingTarget: TimeInterval] = [:]
    private var latestPingReplies: [NetworkPingTarget: NetworkPingReading] = [:]
    private var identityRequest: Task<Void, Never>?
    private var nextIdentityCheck = 0.0
    private var checksWiFi = false
    private var checksInterface = false
    private var checksVPN = false
    private var pathAvailable: Bool?
    private var checksInternet = false
    private var internetEndpoint: InternetCheckEndpoint?
    private var internetInterface: NetworkInterfaceStatus?
    private var checksAddress = false
    private var internetRequest: Task<Void, Never>?
    private var interfaceInternetRequests: [InterfaceInternetTarget: Task<Void, Never>] = [:]
    private var nextInterfaceInternetChecks: [InterfaceInternetTarget: TimeInterval] = [:]
    private var addressRequests: [PublicIPFamily: Task<Void, Never>] = [:]
    private var nextInternetCheck = 0.0
    private var nextAddressChecks: [PublicIPFamily: TimeInterval] = [:]
    private let resolvePublicIP: @Sendable (PublicIPFamily) async -> String?
    private let checkInternet: @Sendable (InternetCheckEndpoint?) async -> Bool
    private let checkInterfaceInternet: @Sendable (String, InternetCheckEndpoint?) async -> Bool
    private let probePing: @Sendable (NetworkPingTarget) async -> NetworkPingReading

    init(resolvePublicIP: @escaping @Sendable (PublicIPFamily) async -> String? = {
        try? await NetworkChecks.fetchAddress($0)
    }, checkInternet: @escaping @Sendable (InternetCheckEndpoint?) async -> Bool = {
        await NetworkChecks.probeInternet($0)
    }, checkInterfaceInternet: @escaping @Sendable (String, InternetCheckEndpoint?) async -> Bool = {
        await NetworkChecks.probeInterface($0, endpoint: $1)
    }, probePing: @escaping @Sendable (NetworkPingTarget) async -> NetworkPingReading = {
        await NetworkPingReading.probe($0)
    }) {
        self.resolvePublicIP = resolvePublicIP
        self.checkInternet = checkInternet
        self.checkInterfaceInternet = checkInterfaceInternet
        self.probePing = probePing
    }

    var addressesForAlerts: [PublicIPFamily: String] {
        guard checksAddress, pathAvailable == true else { return [:] }
        return publicIPReadings.compactMapValues { reading in
            if case let .available(address) = reading { return address }
            return nil
        }
    }

    func publicIPCountry(for display: PublicIPDisplay) -> PublicIPCountry? {
        for family in display.families {
            guard let reading = publicIPReadings[family] else { continue }
            switch reading {
            case .checking, .available:
                if let country = reading.country { return country }
            case .unavailable, .lastSeen:
                continue
            }
        }
        return nil
    }

    func cancelMonitoring() {
        updatePing(primary: nil, combined: nil, panel: [], uptime: 0)
        identityRequest?.cancel()
        internetRequest?.cancel()
        resetInterfaceInternet(keeping: [])
        resetAddressLookups(keepLastSeen: true)
        identityRequest = nil
        internetRequest = nil
        nextIdentityCheck = 0
        nextInternetCheck = 0
        identity = NetworkIdentity()
        internetAvailable = nil
        pathAvailable = nil
    }

    func update(pathAvailable: Bool?, checksInternet: Bool, checksAddress: Bool, uptime: TimeInterval,
                checksWiFi: Bool = false, checksInterface: Bool = false, checksVPN: Bool = false,
                countryFamilies: [PublicIPFamily] = [],
                pingTarget: NetworkPingTarget? = nil,
                combinedPingTarget: NetworkPingTarget? = nil, panelPingTargets: [NetworkPingTarget] = [],
                internetEndpoint: InternetCheckEndpoint? = nil,
                internetInterface: NetworkInterfaceStatus? = nil,
                interfaceTargets: Set<InterfaceInternetTarget> = []) {
        updateIdentity(checksWiFi: checksWiFi, checksInterface: checksInterface, checksVPN: checksVPN, uptime: uptime)
        updatePing(primary: pingTarget, combined: combinedPingTarget, panel: panelPingTargets, uptime: uptime)
        if self.internetEndpoint != internetEndpoint { resetInterfaceInternet(keeping: []) }
        updateInterfaceInternet(targets: interfaceTargets, endpoint: internetEndpoint, uptime: uptime)
        if self.pathAvailable != pathAvailable && (self.pathAvailable != nil || pathAvailable == false) {
            resetAddressLookups()
        }
        if self.pathAvailable != pathAvailable || self.checksInternet != checksInternet
            || self.internetEndpoint != internetEndpoint || self.internetInterface != internetInterface {
            internetRequest?.cancel()
            internetRequest = nil
            nextInternetCheck = 0
            internetAvailable = checksInternet && pathAvailable == false ? false : nil
        }
        if self.checksAddress != checksAddress {
            nextAddressChecks.removeAll()
        }
        self.pathAvailable = pathAvailable
        self.checksInternet = checksInternet
        self.internetEndpoint = internetEndpoint
        self.internetInterface = internetInterface
        self.checksAddress = checksAddress

        guard pathAvailable == true else { return }
        if checksInternet && uptime >= nextInternetCheck && internetRequest == nil {
            internetRequest = Task { [weak self, checkInternet] in
                guard !Task.isCancelled else { return }
                let available = await checkInternet(internetEndpoint)
                guard !Task.isCancelled, let self else { return }
                if self.internetAvailable != available { self.internetAvailable = available }
                self.nextInternetCheck = ProcessInfo.processInfo.systemUptime + 15
                self.internetRequest = nil
            }
        }
        let addressFamilies = checksAddress ? PublicIPFamily.allCases : countryFamilies
        lookupAddresses(addressFamilies.filter { uptime >= nextAddressChecks[$0, default: 0] })
    }

    func internetStatus(_ connections: Connections, source: String = "",
                        interfaces: [NetworkInterface]? = nil) -> InternetStatus {
        if let observation = connections.internetObservation(source: source, interfaces: interfaces) {
            return observation.status(readings: interfaceInternet)
        }
        let probe = internetInterface == connections.networkInterface ? internetAvailable : nil
        return connections.internetLink.status(probe: probe)
    }

    private func resetInterfaceInternet(keeping targets: Set<InterfaceInternetTarget>) {
        for target in Set(interfaceInternetRequests.keys).subtracting(targets) {
            interfaceInternetRequests.removeValue(forKey: target)?.cancel()
        }
        nextInterfaceInternetChecks = nextInterfaceInternetChecks.filter { targets.contains($0.key) }
        let retained = interfaceInternet.filter { targets.contains($0.key) }
        if retained != interfaceInternet { interfaceInternet = retained }
    }

    private func updateInterfaceInternet(targets: Set<InterfaceInternetTarget>, endpoint: InternetCheckEndpoint?,
                                         uptime: TimeInterval) {
        resetInterfaceInternet(keeping: targets)
        for target in targets where interfaceInternetRequests[target] == nil
            && uptime >= nextInterfaceInternetChecks[target, default: 0] {
            interfaceInternetRequests[target] = Task { [weak self, checkInterfaceInternet] in
                guard !Task.isCancelled else { return }
                let available = await checkInterfaceInternet(target.name, endpoint)
                guard let self, !Task.isCancelled else { return }
                if self.interfaceInternet[target] != available { self.interfaceInternet[target] = available }
                self.nextInterfaceInternetChecks[target] = ProcessInfo.processInfo.systemUptime + 15
                self.interfaceInternetRequests[target] = nil
            }
        }
    }

    var pingReading: NetworkPingReading? {
        primaryPingTarget.flatMap { pingReadings[$0] }
    }

    func pingReading(for host: String) -> NetworkPingReading? {
        NetworkPingTarget(host).flatMap { pingReadings[$0] }
    }

    func panelPingReading(for host: String, now: Date = Date()) -> NetworkPingReading? {
        guard let target = NetworkPingTarget(host), let current = pingReadings[target] else { return nil }
        if let reply = latestPingReplies[target], now.timeIntervalSince(reply.checkedAt) <= 30 { return reply }
        return NetworkPingReading(target: target, milliseconds: nil, checkedAt: current.checkedAt)
    }

    private func updatePing(primary: NetworkPingTarget?, combined: NetworkPingTarget?,
                            panel: [NetworkPingTarget], uptime: TimeInterval) {
        primaryPingTarget = primary
        let active = Set(panel + [primary, combined].compactMap { $0 })
        let known = Set(pingRequests.keys).union(nextPingChecks.keys)
        for target in known.subtracting(active) {
            pingRequests.removeValue(forKey: target)?.cancel()
            nextPingChecks.removeValue(forKey: target)
            latestPingReplies.removeValue(forKey: target)
            if pingReadings[target] != nil { pingReadings.removeValue(forKey: target) }
        }
        for target in active where pingRequests[target] == nil && uptime >= nextPingChecks[target, default: 0] {
            pingRequests[target] = Task { [weak self, probePing] in
                let reading = await probePing(target)
                guard !Task.isCancelled, let self else { return }
                self.pingRequests[target] = nil
                if reading.milliseconds != nil { self.latestPingReplies[target] = reading }
                self.pingReadings[target] = reading
                self.nextPingChecks[target] = ProcessInfo.processInfo.systemUptime + 10
            }
        }
    }

    private func updateIdentity(checksWiFi: Bool, checksInterface: Bool, checksVPN: Bool, uptime: TimeInterval) {
        if self.checksWiFi != checksWiFi || self.checksInterface != checksInterface || self.checksVPN != checksVPN {
            self.checksWiFi = checksWiFi
            self.checksInterface = checksInterface
            self.checksVPN = checksVPN
            if !checksWiFi { identity.wifiStatus = nil }
            if !checksInterface { identity.primaryStatus = nil }
            if !checksVPN { identity.vpnStatus = .unavailable }
            identityRequest?.cancel()
            identityRequest = nil
            nextIdentityCheck = 0
        }
        guard (checksWiFi || checksInterface || checksVPN), identityRequest == nil, uptime >= nextIdentityCheck else { return }
        identityRequest = Task { [weak self] in
            let observed = await Task.detached(priority: .utility) {
                NetworkIdentity.read(wifi: checksWiFi, primaryInterface: checksInterface, vpn: checksVPN)
            }.value
            guard !Task.isCancelled, let self else { return }
            if checksVPN && VPNIndicatorVisibility.connected.shows(self.identity.vpnStatus)
                != VPNIndicatorVisibility.connected.shows(observed.vpnStatus) {
                self.resetAddressLookups(keepLastSeen: true)
            }
            if self.identity != observed { self.identity = observed }
            self.nextIdentityCheck = ProcessInfo.processInfo.systemUptime + 5
            self.identityRequest = nil
        }
    }

    func lookupAddresses(_ families: [PublicIPFamily]) {
        for family in families where addressRequests[family] == nil {
            let lastAddress = publicIPReadings[family]?.lastAddress
            publicIPReadings[family] = .checking(lastAddress)
            addressRequests[family] = Task { [weak self, resolvePublicIP] in
                guard !Task.isCancelled else { return }
                let address = await resolvePublicIP(family)
                guard !Task.isCancelled, let self else { return }
                self.nextAddressChecks[family] = ProcessInfo.processInfo.systemUptime + (address == nil ? 60 : 300)
                self.addressRequests[family] = nil
                self.publicIPReadings[family] = address.map(PublicIPReading.available) ?? .unavailable(lastAddress)
            }
        }
    }

    private func resetAddressLookups(keepLastSeen: Bool = false) {
        for request in addressRequests.values { request.cancel() }
        addressRequests.removeAll()
        nextAddressChecks.removeAll()
        if !publicIPReadings.isEmpty {
            publicIPReadings = keepLastSeen ? publicIPReadings.compactMapValues {
                $0.lastAddress.map(PublicIPReading.lastSeen)
            } : [:]
        }
    }

    nonisolated static func probeInternet(_ endpoint: InternetCheckEndpoint?) async -> Bool {
        if let endpoint { return await responds(endpoint.url, delegate: InternetCheckRedirects()) }
        async let apple = responds(URL(string: "https://captive.apple.com/hotspot-detect.html")!)
        async let cloudflare = responds(URL(string: "https://www.cloudflare.com/cdn-cgi/trace")!)
        let (appleAvailable, cloudflareAvailable) = await (apple, cloudflare)
        return appleAvailable || cloudflareAvailable
    }

    nonisolated static func probeInterface(_ interface: String, endpoint: InternetCheckEndpoint?) async -> Bool {
        if let endpoint { return await responds(endpoint.url, on: interface) }
        async let apple = responds(URL(string: "https://captive.apple.com/hotspot-detect.html")!, on: interface)
        async let cloudflare = responds(URL(string: "https://www.cloudflare.com/cdn-cgi/trace")!, on: interface)
        let (appleAvailable, cloudflareAvailable) = await (apple, cloudflare)
        return appleAvailable || cloudflareAvailable
    }

    nonisolated private static func responds(_ url: URL, on interface: String) async -> Bool {
        guard !Task.isCancelled, if_nametoindex(interface) != 0 else { return false }
        return await withCheckedContinuation { continuation in
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/usr/bin/curl")
            // if! requires a real interface and prevents fallback to an address or hostname.
            process.arguments = ["-q", "--interface", "if!" + interface, "--noproxy", "*", "--max-time", "5",
                                 "--globoff", "--proto", "=https", "--head", "--silent", "--url", url.absoluteString]
            process.standardOutput = FileHandle.nullDevice
            process.standardError = FileHandle.nullDevice
            process.terminationHandler = { child in
                continuation.resume(returning: child.terminationReason == .exit && child.terminationStatus == 0)
            }
            do { try process.run() } catch { continuation.resume(returning: false) }
        }
    }

    nonisolated private static func responds(_ url: URL, delegate: URLSessionTaskDelegate? = nil) async -> Bool {
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 5)
        request.httpMethod = "HEAD"
        guard let (_, response) = try? await URLSession.shared.data(for: request, delegate: delegate),
              let finalURL = (response as? HTTPURLResponse)?.url else { return false }
        return finalURL.scheme == "https" && finalURL.host == url.host
    }

    nonisolated static func fetchAddress(_ family: PublicIPFamily = .ipv4) async throws -> String {
        do {
            return try await fetchAddress(family, from: family.lookupURL)
        } catch {
            try Task.checkCancellation()
            return try await fetchAddress(family, from: URL(string: "https://api64.ipify.org")!)
        }
    }

    nonisolated private static func fetchAddress(_ family: PublicIPFamily, from url: URL) async throws -> String {
        let request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 8)
        let (data, response) = try await URLSession.shared.data(for: request)
        guard let response = response as? HTTPURLResponse, response.statusCode == 200,
              response.url?.scheme == "https", response.url?.host == url.host,
              let address = canonicalAddress(String(decoding: data, as: UTF8.self)),
              PublicIPFamily(address: address) == family else {
            throw URLError(.badServerResponse)
        }
        return address
    }

    nonisolated static func canonicalAddress(_ response: String) -> String? {
        let address = response.trimmingCharacters(in: .whitespacesAndNewlines)
        var ipv4 = in_addr()
        if inet_pton(AF_INET, address, &ipv4) == 1 { return address }
        var ipv6 = in6_addr()
        var buffer = [CChar](repeating: 0, count: Int(INET6_ADDRSTRLEN))
        guard inet_pton(AF_INET6, address, &ipv6) == 1,
              inet_ntop(AF_INET6, &ipv6, &buffer, socklen_t(buffer.count)) != nil else { return nil }
        return String(cString: buffer)
    }
}

struct NetworkIdentity: Equatable, Sendable {
    enum Status: Equatable, Sendable {
        case named(String)
        case disconnected

        var name: String? {
            if case .named(let value) = self { return value }
            return nil
        }

        var label: String { name ?? String(localized: "Not connected") }
    }

    var wifiStatus: Status?
    var primaryStatus: Status?
    var vpnStatus = VPNStatus.unavailable
    var wifi: String? { wifiStatus?.name }
    var primaryInterface: String? { primaryStatus?.name }

    static func read(wifi: Bool, primaryInterface: Bool, vpn: Bool = false) -> Self {
        let store = wifi || primaryInterface ? SCDynamicStoreCreate(nil, "PulseDeck" as CFString, nil, nil) : nil
        var result = Self()
        if vpn { result.vpnStatus = VPNStatus.read() }
        if wifi, let interface = CWWiFiClient.shared().interface() {
            let active = store.flatMap { store in
                interface.interfaceName.flatMap { linkActive(for: $0, in: store) }
            }
            result.wifiStatus = wifiStatus(ssid: interface.ssid(), linkActive: active)
        }
        if primaryInterface, let store, let routes = NetworkDefaultRoute.read(in: store) {
            result.primaryStatus = routes.first.map { .named($0.interface) } ?? .disconnected
        }
        return result
    }

    static func wifiStatus(ssid: String?, linkActive: Bool?) -> Status? {
        if linkActive == false { return .disconnected }
        guard let ssid, !ssid.isEmpty else { return nil }
        return .named(ssid)
    }

    private static func linkActive(for name: String, in store: SCDynamicStore) -> Bool? {
        let key = SCDynamicStoreKeyCreateNetworkInterfaceEntity(nil, kSCDynamicStoreDomainState,
                                                               name as CFString, kSCEntNetLink)
        let link = SCDynamicStoreCopyValue(store, key) as? [String: Any]
        return link?[kSCPropNetLinkActive as String] as? Bool
    }
}
