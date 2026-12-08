import CryptoKit
import DiskArbitration
import Foundation
import IOKit
import IOKit.ps
import Network
import Telemetry

struct DriveStatus: Identifiable, Sendable {
    static let monitoringKey = "PulseDeck.Storage.monitorSMART"
    private static let temperaturePrefix = "SMART temperature · "

    static func monitoringEnabled(in defaults: UserDefaults) -> Bool {
        defaults.object(forKey: monitoringKey) as? Bool ?? true
    }

    let id: String
    let name: String
    let health: String
    let attachment: UInt64?
    var smartTemperatureCelsius: Double? = nil
    var device: String? = nil

    var temperatureSensor: Sensor? {
        guard let temperature = smartTemperatureCelsius, temperature.isFinite else { return nil }
        // Keep equally named drives distinct without displaying the full device path.
        let suffix = SHA256.hash(data: Data(id.utf8)).prefix(6).map { String(format: "%02x", $0) }.joined()
        return Sensor(name: "\(Self.temperaturePrefix)\(name) · \(suffix)", value: temperature, kind: .temperature)
    }

    static func isTemperatureSensor(_ name: String) -> Bool {
        name.hasPrefix(temperaturePrefix)
    }

    static func smartTemperature(in diskInfo: [String: Any]) -> Double? {
        // diskutil exposes device-specific fields. Require NVMe log fields before interpreting Kelvin.
        guard let log = diskInfo["SMARTDeviceSpecificKeysMayVaryNotGuaranteed"] as? [String: Any],
              log["AVAILABLE_SPARE"] is NSNumber,
              log["CONTROLLER_BUSY_TIME_0"] is NSNumber,
              let kelvin = log["TEMPERATURE"] as? Int,
              (180...500).contains(kelvin) else { return nil }
        return Double(kelvin) - 273.15
    }

    var observedHealth: String? {
        switch health.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "verified", "passed": return "Verified"
        case "failing", "failed", "fatal": return "Failing"
        default: return nil
        }
    }
}

@MainActor private final class WholeDiskObserver {
    private let session: DASession
    private let changed: (String?) -> Void

    init?(changed: @escaping (String?) -> Void) {
        guard let session = DASessionCreate(kCFAllocatorDefault) else { return nil }
        self.session = session
        self.changed = changed
        let context = Unmanaged.passUnretained(self).toOpaque()
        let wholeMedia = kDADiskDescriptionMatchMediaWhole.takeUnretainedValue()
        DARegisterDiskAppearedCallback(session, wholeMedia, { _, context in
            guard let context else { return }
            MainActor.assumeIsolated {
                Unmanaged<WholeDiskObserver>.fromOpaque(context).takeUnretainedValue().changed(nil)
            }
        }, context)
        DARegisterDiskDisappearedCallback(session, wholeMedia, { disk, context in
            guard let context, let bsdName = DADiskGetBSDName(disk) else { return }
            let device = String(cString: bsdName)
            MainActor.assumeIsolated {
                Unmanaged<WholeDiskObserver>.fromOpaque(context).takeUnretainedValue().changed(device)
            }
        }, context)
        DASessionSetDispatchQueue(session, .main)
    }

    deinit {
        DASessionSetDispatchQueue(session, nil)
    }
}

struct InterfaceAddress: Hashable, Identifiable {
    enum Family { case ipv4, ipv6 }

    let interface: String
    let host: String
    let family: Family
    var ipv6Group: LocalAddressGroup = .otherIPv6
    var subnetMask: String? = nil
    var group: LocalAddressGroup { family == .ipv4 ? .ipv4 : ipv6Group }
    var id: Self { self }
    var display: String { interface + "  " + host }

    static func ipv4SubnetMask(_ mask: UnsafePointer<sockaddr>?) -> String? {
        guard let mask,
              let addressOffset = MemoryLayout<sockaddr_in>.offset(of: \.sin_addr),
              let familyOffset = MemoryLayout<sockaddr>.offset(of: \.sa_family) else { return nil }
        let storage = UnsafeRawPointer(mask)
        let length = Int(storage.load(as: UInt8.self))
        var octets = [UInt8](repeating: 0, count: MemoryLayout<in_addr>.size)
        // Darwin omits trailing zero bytes from IPv4 masks, including all bytes for /0.
        if length != 0 {
            guard length >= addressOffset else { return nil }
            let bytes = UnsafeRawBufferPointer(start: storage, count: length)
            guard bytes[familyOffset] == AF_INET || bytes[familyOffset] == AF_UNSPEC else { return nil }
            for index in 0..<min(octets.count, length - addressOffset) {
                octets[index] = bytes[addressOffset + index]
            }
        }
        return octets.map(String.init).joined(separator: ".")
    }

    var canObserveChanges: Bool {
        switch family {
        case .ipv4:
            return !host.hasPrefix("169.254.") && host != "0.0.0.0"
        case .ipv6:
            return host != "::" && !["fe8", "fe9", "fea", "feb"].contains(String(host.lowercased().prefix(3)))
        }
    }
}

@MainActor final class Connections: ObservableObject {
    @Published private(set) var processTraffic: [ProcessTraffic]?
    @Published private(set) var drives: [DriveStatus] = []
    private(set) var driveTemperatures: [Sensor] = []
    @Published private(set) var accessories: [AccessoryBattery] = []
    private(set) var accessoryObservation: AccessoryBatteryObservation?
    @Published private(set) var observedAddresses: [InterfaceAddress]?
    var addresses: [InterfaceAddress] { observedAddresses ?? [] }
    @Published private(set) var defaultRoutes: [NetworkDefaultRoute] = []
    @Published private(set) var dnsServers = NetworkDNSServers()
    @Published private(set) var networkInterface = NetworkInterfaceStatus.waiting
    @Published private(set) var internetLink = InternetLinkState.waiting
    @Published private(set) var physicalLinks: [String: Bool]?
    var connected: Bool? { networkInterface.connected }
    private let queue = DispatchQueue(label: "PulseDeck.connections", qos: .utility)
    private var path: NWPathMonitor?
    private var timer: DispatchSourceTimer?
    private var generation = 0
    private let driveQueue = DispatchQueue(label: "PulseDeck.drives", qos: .utility)
    private let readDriveStatuses: @Sendable () -> [DriveStatus]
    private var smartMonitoringEnabled: Bool
    private var driveTimer: DispatchSourceTimer?
    private var driveObserver: WholeDiskObserver?
    private var driveRevision = 0
    private var driveReading = false
    private var queuedDriveRead = false
    private let accessoryQueue = DispatchQueue(label: "PulseDeck.bluetoothBatteries", qos: .utility)
    private let readAccessoryBatteries: @Sendable () -> [AccessoryBattery]
    private var accessoryMonitoringEnabled: Bool
    private var accessoryTimer: DispatchSourceTimer?
    private var accessoryRevision = 0

    init(smartMonitoringEnabled: Bool = true,
         readDriveStatuses: @escaping @Sendable () -> [DriveStatus] = { SupplementalReader.readDrives() },
         accessoryMonitoringEnabled: Bool = true,
         readAccessoryBatteries: @escaping @Sendable () -> [AccessoryBattery] = { SupplementalReader.readAccessories() }) {
        self.smartMonitoringEnabled = smartMonitoringEnabled
        self.readDriveStatuses = readDriveStatuses
        self.accessoryMonitoringEnabled = accessoryMonitoringEnabled
        self.readAccessoryBatteries = readAccessoryBatteries
        start()
    }

    func start() {
        guard timer == nil else { return }
        generation += 1
        let generation = self.generation
        networkInterface = .waiting
        internetLink = .waiting
        physicalLinks = nil
        processTraffic = nil
        updateDrives([])
        observedAddresses = nil
        defaultRoutes = []
        dnsServers = NetworkDNSServers()
        accessories = []
        accessoryObservation = nil
        let path = NWPathMonitor()
        self.path = path
        path.pathUpdateHandler = { [weak self] update in
            let status = NetworkInterfaceStatus.read(update)
            let physicalLinks = InternetLinkState.physicalLinkActivity()
            let link = InternetLinkState.resolve(interface: status, routes: NetworkDefaultRoute.current(),
                                                 addresses: SupplementalReader.localAddresses(),
                                                 activeLinks: physicalLinks.map { Set($0.filter(\.value).keys) })
            Task { @MainActor in
                guard let self, self.generation == generation else { return }
                if self.networkInterface != status { self.networkInterface = status }
                if self.internetLink != link { self.internetLink = link }
                if self.physicalLinks != physicalLinks { self.physicalLinks = physicalLinks }
            }
        }
        path.start(queue: queue)
        let reader = SupplementalReader()
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now(), repeating: .seconds(15), leeway: .seconds(1))
        timer.setEventHandler { [weak self] in
            let result = reader.read()
            let routes = NetworkDefaultRoute.current()
            let dns = NetworkDNSServers.current()
            let physicalLinks = InternetLinkState.physicalLinkActivity()
            Task { @MainActor in
                guard let self, self.generation == generation else { return }
                self.processTraffic = result.0
                self.observedAddresses = result.1
                let link = InternetLinkState.resolve(interface: self.networkInterface, routes: routes,
                                                     addresses: result.1,
                                                     activeLinks: physicalLinks.map { Set($0.filter(\.value).keys) })
                if self.internetLink != link { self.internetLink = link }
                if self.physicalLinks != physicalLinks { self.physicalLinks = physicalLinks }
                if self.defaultRoutes != routes { self.defaultRoutes = routes }
                if self.dnsServers != dns { self.dnsServers = dns }
            }
        }
        timer.resume()
        self.timer = timer
        startDriveMonitoring()
        startAccessoryMonitoring()
    }

    func setAccessoryMonitoringEnabled(_ enabled: Bool) {
        guard accessoryMonitoringEnabled != enabled else { return }
        accessoryMonitoringEnabled = enabled
        if enabled {
            startAccessoryMonitoring()
        } else {
            stopAccessoryMonitoring()
            accessories = []
            accessoryObservation = nil
        }
    }

    private func startAccessoryMonitoring() {
        guard accessoryMonitoringEnabled, timer != nil, accessoryTimer == nil else { return }
        let revision = accessoryRevision
        let source = DispatchSource.makeTimerSource(queue: accessoryQueue)
        source.schedule(deadline: .now(), repeating: .seconds(60), leeway: .seconds(1))
        source.setEventHandler { [weak self, readAccessoryBatteries] in
            let readings = readAccessoryBatteries()
            let date = Date()
            Task { @MainActor in
                guard let self, self.accessoryRevision == revision else { return }
                if self.accessoryObservation == nil || !self.accessories.isEmpty || !readings.isEmpty {
                    self.accessoryObservation = AccessoryBatteryObservation(readings, at: date)
                }
                self.accessories = readings
            }
        }
        accessoryTimer = source
        source.resume()
    }

    private func stopAccessoryMonitoring() {
        accessoryRevision += 1
        accessoryTimer?.cancel()
        accessoryTimer = nil
    }

    func internetObservation(source: String, interfaces: [NetworkInterface]?) -> InterfaceInternetTarget.Observation? {
        guard !source.isEmpty, let name = NetworkMenuSource.resolved(source, routes: defaultRoutes) else { return nil }
        return InterfaceInternetTarget.resolve(name, addresses: observedAddresses,
                                               interfaces: interfaces, physicalLinks: physicalLinks)
    }

    func setSMARTMonitoringEnabled(_ enabled: Bool) {
        guard smartMonitoringEnabled != enabled else { return }
        smartMonitoringEnabled = enabled
        if enabled { startDriveMonitoring() }
        else {
            stopDriveMonitoring()
            updateDrives([])
        }
    }

    private func startDriveMonitoring() {
        guard smartMonitoringEnabled, timer != nil, driveTimer == nil else { return }
        let source = DispatchSource.makeTimerSource(queue: .main)
        source.setEventHandler { [weak self] in self?.refreshDrives() }
        driveTimer = source
        driveObserver = WholeDiskObserver { [weak self] removedDevice in self?.diskChanged(removedDevice) }
        scheduleDriveRefresh()
        source.resume()
    }

    private func stopDriveMonitoring() {
        driveRevision += 1
        queuedDriveRead = false
        driveObserver = nil
        driveTimer?.cancel()
        driveTimer = nil
    }

    private func scheduleDriveRefresh() {
        // Coalesce the initial Disk Arbitration enumeration and bursts of device events.
        driveTimer?.schedule(deadline: .now() + .milliseconds(300), repeating: .seconds(120), leeway: .milliseconds(100))
    }

    private func diskChanged(_ removedDevice: String?) {
        driveRevision += 1
        queuedDriveRead = false
        if let removedDevice, drives.contains(where: { $0.device == removedDevice }) {
            updateDrives(drives.filter { $0.device != removedDevice })
        }
        scheduleDriveRefresh()
    }

    private func refreshDrives() {
        guard driveTimer != nil else { return }
        guard !driveReading else {
            queuedDriveRead = true
            return
        }
        driveReading = true
        let revision = driveRevision
        driveQueue.async { [weak self, readDriveStatuses] in
            let result = readDriveStatuses()
            Task { @MainActor in
                guard let self else { return }
                self.driveReading = false
                if self.driveRevision == revision { self.updateDrives(result) }
                if self.queuedDriveRead {
                    self.queuedDriveRead = false
                    self.refreshDrives()
                }
            }
        }
    }

    private func updateDrives(_ results: [DriveStatus]) {
        var seen = Set<String>()
        driveTemperatures = results.compactMap(\.temperatureSensor).filter { seen.insert($0.name).inserted }
        drives = results
    }

    func stop() {
        generation += 1
        path?.cancel()
        path = nil
        timer?.cancel()
        timer = nil
        stopDriveMonitoring()
        stopAccessoryMonitoring()
    }
}

final class SupplementalReader {
    private var trafficSampler = NettopTrafficSampler()

    func read() -> ([ProcessTraffic]?, [InterfaceAddress]?) {
        (readTraffic(), Self.localAddresses())
    }

    private func readTraffic() -> [ProcessTraffic]? {
        let arguments = ["-n", "-P", "-L", "1", "-k", "time", "-J", "bytes_in,bytes_out"]
        let data = Self.run("/usr/bin/nettop", arguments)
        return trafficSampler.sample(data, at: ProcessInfo.processInfo.systemUptime) { pid in
            ProcessStart(native: pd_process_start(pid), wall: pd_process_wall_start(pid))
        }
    }

    static func readDrives() -> [DriveStatus] {
        guard let list = run("/usr/sbin/diskutil", ["list", "-plist", "physical"]),
              let plist = parse(list), let disks = plist["WholeDisks"] as? [String] else { return [] }
        return disks.compactMap { disk in
            let media = driveMedia(disk)
            guard media != IO_OBJECT_NULL else { return nil }
            defer { IOObjectRelease(media) }
            guard let attachment = driveAttachment(media),
                  let info = run("/usr/sbin/diskutil", ["info", "-plist", disk]),
                  let values = parse(info) else { return nil }
            var health = values["SMARTStatus"] as? String ?? "Unavailable"
            var temperature = DriveStatus.smartTemperature(in: values)
            if temperature == nil {
                let ata = pd_ata_smart_read(media)
                switch ata.status {
                case PDATASMARTVerified: health = "Verified"
                case PDATASMARTFailing: health = "Failing"
                default: break
                }
                if ata.temperatureCelsius >= 0 { temperature = Double(ata.temperatureCelsius) }
            }
            let currentMedia = driveMedia(disk)
            guard currentMedia != IO_OBJECT_NULL else { return nil }
            defer { IOObjectRelease(currentMedia) }
            guard driveAttachment(currentMedia) == attachment else { return nil }
            let stableID = (values["DeviceTreePath"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? disk
            return DriveStatus(id: stableID, name: values["MediaName"] as? String ?? disk,
                               health: health, attachment: attachment,
                               smartTemperatureCelsius: temperature, device: disk)
        }
    }

    private static func driveMedia(_ disk: String) -> io_service_t {
        IOServiceGetMatchingService(kIOMainPortDefault, IOBSDNameMatching(kIOMainPortDefault, 0, disk))
    }

    private static func driveAttachment(_ media: io_service_t) -> UInt64? {
        var identifier: UInt64 = 0
        return IORegistryEntryGetRegistryEntryID(media, &identifier) == KERN_SUCCESS ? identifier : nil
    }

    static func readAccessories() -> [AccessoryBattery] {
        let args = ["SPBluetoothDataType", "-json", "-timeout", "6"]
        guard let data = Self.run("/usr/sbin/system_profiler", args) else { return [] }
        return AccessoryBattery.decodeProfilerData(data, powerSources: AccessoryPowerSources.read() ?? [])
    }

    private static func parse(_ data: Data) -> [String: Any]? {
        (try? PropertyListSerialization.propertyList(from: data, format: nil)) as? [String: Any]
    }

    static func localAddresses() -> [InterfaceAddress]? {
        var head: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&head) == 0 else { return nil }
        defer { freeifaddrs(head) }
        let ipv6Socket = socket(AF_INET6, SOCK_DGRAM, 0)
        defer { if ipv6Socket >= 0 { close(ipv6Socket) } }
        var addresses = Set<InterfaceAddress>()
        var item: UnsafeMutablePointer<ifaddrs>? = head
        while let entry = item {
            let value = entry.pointee
            item = value.ifa_next
            guard value.ifa_flags & UInt32(IFF_LOOPBACK) == 0,
                  value.ifa_flags & UInt32(IFF_UP) != 0, let addr = value.ifa_addr,
                  addr.pointee.sa_family == AF_INET || addr.pointee.sa_family == AF_INET6 else { continue }
            var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            guard getnameinfo(addr, socklen_t(addr.pointee.sa_len), &host, socklen_t(host.count),
                              nil, 0, NI_NUMERICHOST) == 0 else { return nil }
            let family: InterfaceAddress.Family = addr.pointee.sa_family == AF_INET ? .ipv4 : .ipv6
            var reading = InterfaceAddress(interface: String(cString: value.ifa_name), host: String(cString: host), family: family)
            if family == .ipv4 {
                reading.subnetMask = InterfaceAddress.ipv4SubnetMask(value.ifa_netmask)
            }
            if family == .ipv6, Int(addr.pointee.sa_len) >= MemoryLayout<sockaddr_in6>.size {
                let kind = addr.withMemoryRebound(to: sockaddr_in6.self, capacity: 1) {
                    pd_ipv6_address_kind(ipv6Socket, value.ifa_name, $0)
                }
                switch kind {
                case PDIPv6Secured: reading.ipv6Group = .securedIPv6
                case PDIPv6Temporary: reading.ipv6Group = .temporaryIPv6
                case PDIPv6Dynamic: reading.ipv6Group = .dynamicIPv6
                default: break
                }
            }
            addresses.insert(reading)
        }
        return addresses.sorted { $0.display < $1.display }
    }

    static func run(_ executable: String, _ arguments: [String]) -> Data? {
        let command = Process()
        let output = Pipe()
        command.executableURL = URL(fileURLWithPath: executable)
        command.arguments = arguments
        command.standardOutput = output
        command.standardError = FileHandle.nullDevice
        guard (try? command.run()) != nil else { return nil }
        let data = output.fileHandleForReading.readDataToEndOfFile()
        command.waitUntilExit()
        return command.terminationStatus == 0 ? data : nil
    }
}

extension AccessoryBattery {
    static func decodeProfilerData(_ data: Data, powerSources: [[String: Any]] = []) -> [Self] {
        guard let plist = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let controllers = plist["SPBluetoothDataType"] as? [[String: Any]] else { return [] }
        let fields = [
            ("device_batteryLevelMain", "Main"),
            ("device_batteryLevelLeft", "Left"),
            ("device_batteryLevelRight", "Right"),
            ("device_batteryLevelCase", "Case")
        ]
        let separators = CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: "%"))
        let devices = controllers.flatMap { $0["device_connected"] as? [[String: Any]] ?? [] }
            .flatMap { row in row.sorted { $0.key < $1.key } }
        var readings: [Self] = []
        var addressesByName: [String: Set<String>] = [:]
        var deviceCountByName: [String: Int] = [:]
        var splitDevices: Set<String> = []
        for (name, value) in devices {
            guard let properties = value as? [String: Any] else { continue }
            let address = deviceAddress(properties["device_address"] as? String)
            deviceCountByName[name, default: 0] += 1
            if let address { addressesByName[name, default: []].insert(address) }
            if fields.dropFirst().contains(where: { properties[$0.0] != nil }) {
                splitDevices.insert(address ?? name)
            }
            for (key, component) in fields {
                let raw = properties[key]
                if let number = raw as? NSNumber, CFGetTypeID(number) == CFBooleanGetTypeID() { continue }
                let level = (raw as? NSNumber)?.doubleValue ??
                    (raw as? String).flatMap { Double($0.trimmingCharacters(in: separators)) }
                guard let level, (0...100).contains(level) else { continue }
                readings.append(Self(name: name, component: component, percent: level / 100, address: address))
            }
        }

        var byID: [String: Self] = [:]
        for var reading in readings where reading.address != nil {
            if addressesByName[reading.name, default: []].count > 1 {
                reading.addressSuffix = reading.address.map { String($0.suffix(6)).uppercased() }
            }
            if byID[reading.id] == nil { byID[reading.id] = reading }
        }
        for var reading in readings where reading.address == nil {
            let candidates = addressesByName[reading.name, default: []]
            guard candidates.count <= 1 else { continue }
            reading.address = candidates.first
            if byID[reading.id] == nil { byID[reading.id] = reading }
        }
        let sources = powerSources.compactMap(AccessoryPowerSources.Reading.init)
        let sourcesByName = Dictionary(grouping: sources, by: \.name)
        let sourcesByAddress = Dictionary(grouping: sources) { deviceAddress($0.identifier) }
        return byID.values.map { reading in
            guard reading.component == "Main",
                  !splitDevices.contains(reading.address ?? reading.name) else { return reading }
            var reading = reading
            let addressed = reading.address.flatMap { sourcesByAddress[$0] } ?? []
            if !addressed.isEmpty {
                if addressed.count == 1 { reading.powerSource = addressed.first?.powerSource }
            } else if deviceCountByName[reading.name] == 1,
                      let named = sourcesByName[reading.name], named.count == 1,
                      let source = named.first, reading.address == nil || deviceAddress(source.identifier) == nil {
                reading.powerSource = source.powerSource
            }
            return reading
        }.sorted {
            let order = $0.displayName.localizedStandardCompare($1.displayName)
            return order == .orderedSame ? $0.id < $1.id : order == .orderedAscending
        }
    }

    private static func deviceAddress(_ raw: String?) -> String? {
        guard let raw else { return nil }
        let address = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            .replacingOccurrences(of: ":", with: "").replacingOccurrences(of: "-", with: "")
        guard address.utf8.count == 12, address.utf8.allSatisfy({
            (48...57).contains($0) || (97...102).contains($0)
        }), address != "000000000000" else { return nil }
        return address
    }
}

enum AccessoryPowerSources {
    struct Reading {
        let name: String
        let identifier: String?
        let powerSource: PowerSource?

        init?(_ description: [String: Any]) {
            let transport = description[kIOPSTransportTypeKey] as? String
            let part = description["Part Identifier"] as? String
            guard description[kIOPSTypeKey] as? String == "Accessory Source",
                  transport == "Bluetooth" || transport == "Bluetooth LE",
                  part == nil || part == "Single",
                  description["Combined Parts"] == nil,
                  description[kIOPSIsPresentKey] as? Bool != false else { return nil }
            name = description[kIOPSNameKey] as? String ?? ""
            identifier = description["Accessory Identifier"] as? String
            switch description[kIOPSPowerSourceStateKey] as? String {
            case kIOPSACPowerValue: powerSource = .adapter
            case kIOPSBatteryPowerValue: powerSource = .battery
            default: powerSource = nil
            }
        }
    }

    private typealias CopyPowerSources = @convention(c) (Int32) -> Unmanaged<CFTypeRef>?
    private static let accessoryType: Int32 = 4 // kIOPSSourceForAccessories
    private static let copyPowerSources: CopyPowerSources? = {
        // The optional accessory query uses the IOKit image already linked into PulseDeck.
        guard let symbol = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "IOPSCopyPowerSourcesByType") else {
            return nil
        }
        return unsafeBitCast(symbol, to: CopyPowerSources.self)
    }()

    static func read() -> [[String: Any]]? {
        guard let snapshot = copyPowerSources?(accessoryType)?.takeRetainedValue(),
              let sources = IOPSCopyPowerSourcesList(snapshot)?.takeRetainedValue() as? [CFTypeRef] else { return nil }
        return sources.compactMap {
            IOPSGetPowerSourceDescription(snapshot, $0)?.takeUnretainedValue() as? [String: Any]
        }
    }
}
