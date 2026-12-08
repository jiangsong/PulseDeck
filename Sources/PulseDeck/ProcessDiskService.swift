import Foundation
import Telemetry

struct ProcessDiskSnapshot: Codable, Sendable {
    struct Counter: Codable, Sendable {
        let start: UInt64
        let read: UInt64
        let write: UInt64
    }

    let uptime: TimeInterval
    let counters: [Int32: Counter]

    static func capture() -> Self {
        withProcessSnapshot { processes in
            var counters: [Int32: Counter] = [:]
            for process in processes where process.hasUsage != 0 && process.wallStartUS != 0 {
                guard pd_process_wall_start(process.pid) == process.wallStartUS else { continue }
                counters[process.pid] = Counter(start: process.wallStartUS, read: process.readBytes,
                                               write: process.writeBytes)
            }
            return Self(uptime: ProcessInfo.processInfo.systemUptime, counters: counters)
        }
    }
}

struct ProcessDiskSampler {
    struct Reading {
        let start: UInt64
        let read: Double?
        let write: Double?
    }

    private var previous: ProcessDiskSnapshot?

    mutating func sample(_ snapshot: ProcessDiskSnapshot?) -> [Int32: Reading] {
        guard let snapshot else { previous = nil; return [:] }
        if let previous, snapshot.uptime == previous.uptime { return [:] }
        defer { previous = snapshot }
        guard let previous, snapshot.uptime > previous.uptime else { return [:] }
        let elapsed = snapshot.uptime - previous.uptime
        var readings: [Int32: Reading] = [:]
        for (pid, counter) in snapshot.counters {
            guard let prior = previous.counters[pid], prior.start == counter.start else { continue }
            readings[pid] = Reading(start: counter.start, read: rate(counter.read, prior.read, elapsed),
                                    write: rate(counter.write, prior.write, elapsed))
        }
        return readings
    }
}

@objc private protocol ProcessDiskProtocol {
    func snapshot(reply: @escaping (Data?) -> Void)
}

final class ProcessDiskService: NSObject, NSXPCListenerDelegate, ProcessDiskProtocol {
    static let name = "local.pulsedeck.monitor.process-disk"
    private let queue = DispatchQueue(label: "PulseDeck.processDisk", qos: .utility)
    private var latest: (snapshot: ProcessDiskSnapshot, encoded: Data)?

    private enum StartupError: Error {
        case requiresRoot
    }

    func snapshot(reply: @escaping (Data?) -> Void) {
        queue.async {
            if let latest = self.latest, ProcessInfo.processInfo.systemUptime - latest.snapshot.uptime < 0.5 {
                reply(latest.encoded)
                return
            }
            let snapshot = ProcessDiskSnapshot.capture()
            let encoded = try? PropertyListEncoder().encode(snapshot)
            self.latest = encoded.map { (snapshot, $0) }
            reply(encoded)
        }
    }

    func listener(_ listener: NSXPCListener, shouldAcceptNewConnection connection: NSXPCConnection) -> Bool {
        connection.exportedInterface = NSXPCInterface(with: ProcessDiskProtocol.self)
        connection.exportedObject = self
        connection.resume()
        return true
    }

    static func run() throws -> Never {
        guard geteuid() == 0 else { throw StartupError.requiresRoot }
        let listener = NSXPCListener(machServiceName: name)
        let delegate = ProcessDiskService()
        listener.setConnectionCodeSigningRequirement(try FanService.codeRequirement())
        listener.delegate = delegate
        listener.resume()
        withExtendedLifetime((listener, delegate)) { dispatchMain() }
    }

    static func makeConnection() throws -> NSXPCConnection {
        let connection = NSXPCConnection(machServiceName: name, options: .privileged)
        connection.remoteObjectInterface = NSXPCInterface(with: ProcessDiskProtocol.self)
        connection.setCodeSigningRequirement(try FanService.codeRequirement())
        return connection
    }

    static func request(_ connection: NSXPCConnection, reply: @escaping (Data?) -> Void) {
        let remote = connection.remoteObjectProxyWithErrorHandler { _ in reply(nil) }
        guard let peer = remote as? ProcessDiskProtocol else { reply(nil); return }
        peer.snapshot(reply: reply)
    }
}
