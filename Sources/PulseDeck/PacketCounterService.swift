import Foundation
import Telemetry

struct PacketCounterSnapshot: Codable, Sendable {
    let session: UUID
    let uptime: TimeInterval
    let interfaces: [String: InterfaceTrafficSampler.Counters]
}

@objc private protocol PacketCounterProtocol {
    func snapshot(reply: @escaping (Data?, String?) -> Void)
}

final class PacketCounterInbox: @unchecked Sendable {
    private let lock = NSLock()
    private var snapshot: PacketCounterSnapshot?

    func store(_ snapshot: PacketCounterSnapshot?) {
        lock.lock()
        self.snapshot = snapshot
        lock.unlock()
    }

    func latest(maximumAge: TimeInterval) -> PacketCounterSnapshot? {
        lock.lock()
        defer { lock.unlock() }
        guard let snapshot else { return nil }
        let age = ProcessInfo.processInfo.systemUptime - snapshot.uptime
        return age >= 0 && age <= maximumAge ? snapshot : nil
    }
}

private final class PacketCaptureRuntime {
    private let queue = DispatchQueue(label: "PulseDeck.packetCapture", qos: .utility)
    private var lastRequest: [UUID: TimeInterval] = [:]
    private var capture: OpaquePointer?
    private var timer: DispatchSourceTimer?
    private var inventory: [String: InterfaceTrafficSampler.Counters] = [:]
    private var rows: [PDPacketTally] = []
    private var loss = PDPacketLoss()
    private var session = UUID()
    private var readError: String?

    func snapshot(for peer: UUID, reply: @escaping (Data?, String?) -> Void) {
        queue.async {
            let now = ProcessInfo.processInfo.systemUptime
            self.lastRequest[peer] = now
            if let error = self.readError {
                self.readError = nil
                reply(nil, error)
                return
            }
            if self.capture == nil, let error = self.start() {
                reply(nil, error)
                return
            }
            self.checkLoss()
            self.updateInventory()
            let snapshot = self.snapshot(at: ProcessInfo.processInfo.systemUptime)
            do {
                reply(try PropertyListEncoder().encode(snapshot), nil)
            } catch {
                reply(nil, error.localizedDescription)
            }
        }
    }

    func disconnect(_ peer: UUID) {
        queue.async {
            self.lastRequest.removeValue(forKey: peer)
            if self.lastRequest.isEmpty { self.stop() }
        }
    }

    private func start() -> String? {
        var message = [CChar](repeating: 0, count: 256)
        guard let capture = pd_packet_capture_open(&message, message.count) else {
            return String(cString: message)
        }
        self.capture = capture
        loss = PDPacketLoss()
        session = UUID()
        updateInventory()
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now(), repeating: .milliseconds(50), leeway: .milliseconds(10))
        timer.setEventHandler { [weak self] in self?.read() }
        self.timer = timer
        timer.resume()
        return nil
    }

    private func stop() {
        timer?.cancel()
        timer = nil
        if let capture { pd_packet_capture_close(capture) }
        capture = nil
        rows.removeAll()
        inventory.removeAll()
    }

    private func read() {
        let cutoff = ProcessInfo.processInfo.systemUptime - 25
        lastRequest = lastRequest.filter { $0.value > cutoff }
        guard !lastRequest.isEmpty else { stop(); return }
        guard let capture else { return }
        for _ in 0..<4 {
            let count = pd_packet_capture_read(capture, &rows, rows.count)
            if count < 0 {
                readError = String(cString: pd_packet_capture_error(capture))
                stop()
            }
            if count < 4096 { break }
        }
    }

    private func checkLoss() {
        guard let capture else { return }
        var current = PDPacketLoss()
        guard pd_packet_capture_loss(capture, &current) else { return }
        if current.dropped != loss.dropped || current.interfaceDropped != loss.interfaceDropped {
            session = UUID()
            for index in rows.indices {
                rows[index].received = 0
                rows[index].sent = 0
            }
        }
        loss = current
    }

    private func updateInventory() {
        let next = InterfaceTrafficSampler.readInterfaces(.routingTable)
        let old = Dictionary(uniqueKeysWithValues: rows.map { (Self.name($0), $0) })
        rows = next.map { name, interface in
            if let previous = inventory[name], previous.index == interface.index,
               previous.isUp == interface.isUp, let row = old[name] { return row }
            var row = PDPacketTally()
            withUnsafeMutableBytes(of: &row.name) { destination in
                for (offset, byte) in name.utf8.prefix(destination.count - 1).enumerated() {
                    destination[offset] = byte
                }
            }
            return row
        }
        inventory = next
    }

    private func snapshot(at uptime: TimeInterval) -> PacketCounterSnapshot {
        let totals = rows.compactMap { row -> (String, InterfaceTrafficSampler.Counters)? in
            let name = Self.name(row)
            guard let interface = inventory[name] else { return nil }
            return (name, .init(index: interface.index, isUp: interface.isUp,
                                countsTowardTotal: interface.countsTowardTotal,
                                receivedBytes: row.received, sentBytes: row.sent))
        }
        return PacketCounterSnapshot(session: session, uptime: uptime, interfaces: Dictionary(uniqueKeysWithValues: totals))
    }

    private static func name(_ row: PDPacketTally) -> String {
        withUnsafeBytes(of: row.name) {
            String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self)
        }
    }
}

private final class PacketCounterPeer: NSObject, PacketCounterProtocol {
    private let id = UUID()
    private let runtime: PacketCaptureRuntime

    init(runtime: PacketCaptureRuntime) {
        self.runtime = runtime
    }

    func snapshot(reply: @escaping (Data?, String?) -> Void) {
        runtime.snapshot(for: id, reply: reply)
    }

    func close() {
        runtime.disconnect(id)
    }
}

final class PacketCounterService: NSObject, NSXPCListenerDelegate {
    static let name = "local.pulsedeck.monitor.network-packets"
    private let runtime = PacketCaptureRuntime()

    private enum StartupError: Error {
        case requiresRoot
    }

    func listener(_ listener: NSXPCListener, shouldAcceptNewConnection connection: NSXPCConnection) -> Bool {
        let peer = PacketCounterPeer(runtime: runtime)
        connection.exportedInterface = NSXPCInterface(with: PacketCounterProtocol.self)
        connection.exportedObject = peer
        connection.invalidationHandler = { peer.close() }
        connection.interruptionHandler = { peer.close() }
        connection.resume()
        return true
    }

    static func run() throws -> Never {
        guard geteuid() == 0 else { throw StartupError.requiresRoot }
        let delegate = PacketCounterService()
        let listener = NSXPCListener(machServiceName: name)
        listener.setConnectionCodeSigningRequirement(try FanService.codeRequirement())
        listener.delegate = delegate
        listener.resume()
        withExtendedLifetime((listener, delegate)) { dispatchMain() }
    }

    static func makeConnection() throws -> NSXPCConnection {
        let connection = NSXPCConnection(machServiceName: name, options: .privileged)
        connection.remoteObjectInterface = NSXPCInterface(with: PacketCounterProtocol.self)
        connection.setCodeSigningRequirement(try FanService.codeRequirement())
        return connection
    }

    static func request(_ connection: NSXPCConnection, reply: @escaping (Data?, String?) -> Void) {
        let remote = connection.remoteObjectProxyWithErrorHandler { reply(nil, $0.localizedDescription) }
        guard let peer = remote as? PacketCounterProtocol else {
            reply(nil, "Could not connect to the packet monitoring service.")
            return
        }
        peer.snapshot(reply: reply)
    }
}
