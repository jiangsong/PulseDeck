import Foundation
import IOKit

struct GraphicsProcessActivity: Codable, Identifiable {
    let id: Int32
    let name: String
    let utilization: Double
    var applicationName: String? = nil

    var displayName: String {
        applicationName.map { "\(name) (\($0))" } ?? name
    }
}

struct GraphicsProcessSampler {
    struct Client {
        let pid: Int32
        let name: String
        let nanoseconds: UInt64

        init?(creator: String, usage: [[String: Any]]) {
            let fields = creator.split(separator: ",", maxSplits: 1)
            guard let identifier = fields.first, identifier.hasPrefix("pid "),
                  let pid = Int32(identifier.dropFirst(4)), pid > 0 else { return nil }

            var total: UInt64 = 0
            for entry in usage {
                guard let nanos = entry["accumulatedGPUTime"] as? NSNumber,
                      let value = UInt64(nanos.stringValue) else { return nil }
                let (sum, overflow) = total.addingReportingOverflow(value)
                guard !overflow else { return nil }
                total = sum
            }

            self.pid = pid
            self.name = fields.count == 2 ? fields[1].trimmingCharacters(in: .whitespaces) : ""
            self.nanoseconds = total
        }
    }

    private struct Sample {
        let uptime: TimeInterval
        let clients: [UInt64: Client]
    }

    private var previous: [UInt64: Sample] = [:]

    mutating func sample(device: UInt64, service: io_registry_entry_t,
                         processNames: [Int32: String]) -> [GraphicsProcessActivity]? {
        var clients: [UInt64: Client] = [:]
        var children: io_iterator_t = 0
        if IORegistryEntryGetChildIterator(service, kIOServicePlane, &children) == KERN_SUCCESS {
            defer { IOObjectRelease(children) }
            while case let child = IOIteratorNext(children), child != 0 {
                defer { IOObjectRelease(child) }
                guard let usage = property("AppUsage", on: child) as? [[String: Any]],
                      let creator = property("IOUserClientCreator", on: child) as? String,
                      let client = Client(creator: creator, usage: usage) else { continue }
                var id: UInt64 = 0
                if IORegistryEntryGetRegistryEntryID(child, &id) == KERN_SUCCESS {
                    clients[id] = client
                }
            }
        }
        return update(device: device, clients: clients.isEmpty ? nil : clients,
                      uptime: ProcessInfo.processInfo.systemUptime, processNames: processNames)
    }

    mutating func update(device: UInt64, clients: [UInt64: Client]?, uptime: TimeInterval,
                         processNames: [Int32: String]) -> [GraphicsProcessActivity]? {
        guard let clients else {
            previous.removeValue(forKey: device)
            return nil
        }
        let prior = previous.updateValue(Sample(uptime: uptime, clients: clients), forKey: device)
        guard let prior, uptime > prior.uptime else { return nil }

        let elapsedNanoseconds = (uptime - prior.uptime) * 1e9
        var byPID: [Int32: (name: String, time: Double)] = [:]
        for (id, client) in clients {
            guard let old = prior.clients[id], old.pid == client.pid,
                  client.nanoseconds > old.nanoseconds else { continue }
            let name = processNames[client.pid] ?? (client.name.isEmpty ? String(client.pid) : client.name)
            let delta = Double(client.nanoseconds - old.nanoseconds)
            byPID[client.pid, default: (name, 0)].time += delta
        }

        return byPID.map { pid, result in
            GraphicsProcessActivity(id: pid, name: result.name, utilization: result.time / elapsedNanoseconds)
        }.sorted {
            $0.utilization == $1.utilization ? $0.id < $1.id : $0.utilization > $1.utilization
        }
    }

    mutating func retainDevices(_ devices: Set<UInt64>) {
        previous = previous.filter { devices.contains($0.key) }
    }

    private func property(_ key: String, on entry: io_registry_entry_t) -> CFTypeRef? {
        IORegistryEntryCreateCFProperty(entry, key as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue()
    }
}
