import DiskArbitration
import Foundation
import IOKit

struct DiskActivity: Codable {
    static let metrics: [WritableKeyPath<DiskActivity, Double?>] = [\.read, \.write, \.readOperations, \.writeOperations]

    var read: Double? = nil
    var write: Double? = nil
    var readOperations: Double? = nil
    var writeOperations: Double? = nil

    var hasReading: Bool { Self.metrics.contains { self[keyPath: $0] != nil } }
}

struct DiskReading: Codable, Identifiable {
    let id: String
    let name: String
    let device: String
    var activity: DiskActivity

    var label: String { name == device ? device : "\(name) · \(device)" }
}

enum DiskActivityPresentation: String {
    case combined = "Combined", separate = "Separate"

    static let defaultsKey = "PulseDeck.Storage.activityPresentation"
}

struct DiskActivityGraphVisibility: RawRepresentable {
    static let defaultsKey = "PulseDeck.Storage.activityGraphVisibility"
    private var hidden: Set<String> = []

    init() {}

    init?(rawValue: String) {
        guard let identifiers = try? JSONDecoder().decode([String].self, from: Data(rawValue.utf8)),
              identifiers.allSatisfy({ !$0.isEmpty }) else { return nil }
        hidden = Set(identifiers)
    }

    var rawValue: String {
        guard let encoded = try? JSONEncoder().encode(hidden.sorted()) else { return "[]" }
        return String(decoding: encoded, as: UTF8.self)
    }

    func showsGraph(for source: String) -> Bool {
        !hidden.contains(source)
    }

    mutating func toggleGraph(for disk: String) {
        guard !disk.isEmpty else { return }
        if hidden.remove(disk) == nil { hidden.insert(disk) }
    }
}

struct DiskActivitySampler {
    struct Counters {
        let read: UInt64?
        let write: UInt64?
        let readOperations: UInt64?
        let writeOperations: UInt64?

        func activity(since baseline: Self?, seconds: Double?) -> DiskActivity {
            guard let baseline, let seconds, seconds > 0 else { return DiskActivity() }
            func delta(_ current: UInt64?, _ previous: UInt64?) -> Double? {
                guard let current, let previous else { return nil }
                return rate(current, previous, seconds)
            }
            return DiskActivity(read: delta(read, baseline.read), write: delta(write, baseline.write),
                                readOperations: delta(readOperations, baseline.readOperations),
                                writeOperations: delta(writeOperations, baseline.writeOperations))
        }
    }

    struct Device {
        let attachment: UInt64
        let id: String
        let name: String
        let device: String
        let counters: Counters
    }

    private struct Description {
        let id: String
        let name: String
        let physical: Bool
    }

    private var previous: [UInt64: Counters] = [:]
    private var knownDevices: [UInt64: Description] = [:]
    private let session = DASessionCreate(nil)

    private static let bootID: String = {
        var uuid = [CChar](repeating: 0, count: 64)
        var size = uuid.count
        guard sysctlbyname("kern.bootsessionuuid", &uuid, &size, nil, 0) == 0 else {
            return UUID().uuidString
        }
        return String(cString: uuid)
    }()

    mutating func sample(seconds: Double?) -> (total: DiskActivity, disks: [DiskReading]) {
        let devices = readDevices()
        return sample(devices, seconds: seconds)
    }

    mutating func sample(_ devices: [Device], seconds: Double?) -> (total: DiskActivity, disks: [DiskReading]) {
        var current: [UInt64: Counters] = [:]
        var total = DiskActivity()
        var disks: [DiskReading] = []
        let idCounts = devices.reduce(into: [String: Int]()) { $0[$1.id, default: 0] += 1 }
        for device in devices where current[device.attachment] == nil {
            current[device.attachment] = device.counters
            let activity = device.counters.activity(since: previous[device.attachment], seconds: seconds)
            let id = idCounts[device.id, default: 0] > 1 ? Self.attachmentID(device.attachment) : device.id
            disks.append(DiskReading(id: id, name: device.name, device: device.device, activity: activity))
            for metric in DiskActivity.metrics {
                if let value = activity[keyPath: metric] {
                    total[keyPath: metric] = (total[keyPath: metric] ?? 0) + value
                }
            }
        }
        previous = current
        return (total, disks.sorted { $0.device.localizedStandardCompare($1.device) == .orderedAscending })
    }

    private mutating func readDevices() -> [Device] {
        var iterator: io_iterator_t = 0
        guard IOServiceGetMatchingServices(kIOMainPortDefault, IOServiceMatching("IOBlockStorageDriver"),
                                           &iterator) == KERN_SUCCESS else { return [] }
        defer { IOObjectRelease(iterator) }
        var seen: Set<UInt64> = []
        var devices: [Device] = []
        while case let driver = IOIteratorNext(iterator), driver != 0 {
            defer { IOObjectRelease(driver) }
            var children: io_iterator_t = 0
            guard IORegistryEntryGetChildIterator(driver, kIOServicePlane, &children) == KERN_SUCCESS else { continue }
            defer { IOObjectRelease(children) }
            while case let media = IOIteratorNext(children), media != 0 {
                defer { IOObjectRelease(media) }
                var attachment: UInt64 = 0
                guard IOObjectConformsTo(media, "IOMedia") != 0, property(media, "Whole") as? Bool == true,
                      let device = property(media, "BSD Name") as? String,
                      IORegistryEntryGetRegistryEntryID(media, &attachment) == KERN_SUCCESS else { continue }
                seen.insert(attachment)
                let identity = knownDevices[attachment] ?? identify(media: media, attachment: attachment, device: device)
                knownDevices[attachment] = identity
                guard let identity, identity.physical else { continue }
                let values = property(driver, "Statistics") as? [String: NSNumber] ?? [:]
                let counters = Counters(read: values["Bytes (Read)"]?.uint64Value,
                                        write: values["Bytes (Write)"]?.uint64Value,
                                        readOperations: values["Operations (Read)"]?.uint64Value,
                                        writeOperations: values["Operations (Write)"]?.uint64Value)
                devices.append(Device(attachment: attachment, id: identity.id, name: identity.name,
                                      device: device, counters: counters))
            }
        }
        knownDevices = knownDevices.filter { seen.contains($0.key) }
        return devices
    }

    private func identify(media: io_service_t, attachment: UInt64, device: String) -> Description? {
        guard let session, let disk = DADiskCreateFromIOMedia(nil, session, media),
              let values = DADiskCopyDescription(disk) as? [String: Any] else { return nil }
        let connection = values[kDADiskDescriptionDeviceProtocolKey as String] as? String
        let onboard = values[kDADiskDescriptionDeviceInternalKey as String] as? Bool == true
        guard connection != nil || onboard else { return nil }
        let name = (values[kDADiskDescriptionDeviceModelKey as String] as? String)?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let id: String
        if let guid = values[kDADiskDescriptionDeviceGUIDKey as String] as? Data, guid.contains(where: { $0 != 0 }) {
            id = "guid:" + guid.base64EncodedString()
        } else if onboard, let path = values[kDADiskDescriptionDevicePathKey as String] as? String, !path.isEmpty {
            id = "internal:" + path + ":" + (name ?? "")
        } else {
            id = Self.attachmentID(attachment)
        }
        let physical = connection != "Virtual Interface"
        return Description(id: id, name: name.flatMap { $0.isEmpty ? nil : $0 } ?? device, physical: physical)
    }

    private static func attachmentID(_ attachment: UInt64) -> String { "attachment:\(bootID):\(attachment)" }

    private func property(_ service: io_registry_entry_t, _ key: String) -> CFTypeRef? {
        IORegistryEntryCreateCFProperty(service, key as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue()
    }
}
