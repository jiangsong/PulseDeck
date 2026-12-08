import ServiceManagement
import SwiftUI

@MainActor final class PacketCounterClient: ObservableObject {
    let inbox = PacketCounterInbox()
    private let service = SMAppService.daemon(plistName: PacketCounterService.name + ".plist")
    private var connection: NSXPCConnection?
    private var connectionID: UUID?
    private var requestID: UUID?
    private var timeout: Task<Void, Never>?

    @Published private(set) var registration: SMAppService.Status = .notRegistered
    @Published private(set) var message: String?
    @Published private(set) var collecting = false

    func refreshRegistration() {
        let status = service.status
        if registration != status { registration = status }
    }

    func changeRegistration(enable: Bool) {
        do {
            if enable {
                try service.register()
            } else {
                stop()
                try service.unregister()
            }
            setMessage(nil)
        } catch {
            setMessage(error.localizedDescription)
        }
        refreshRegistration()
    }

    func update(active: Bool) {
        guard active else { stop(); return }
        refreshRegistration()
        guard registration == .enabled else { stop(); return }
        guard requestID == nil else { return }
        do {
            if connection == nil { try connect() }
            guard let connection else { return }
            let id = UUID()
            requestID = id
            timeout = Task { [weak self] in
                do { try await Task.sleep(for: .seconds(2)) } catch { return }
                guard let self, self.requestID == id else { return }
                self.stop()
                self.setMessage("The packet monitoring service did not respond.")
            }
            PacketCounterService.request(connection) { [weak self] data, error in
                Task { @MainActor in
                    self?.receive(data, error: error, id: id)
                }
            }
        } catch {
            stop()
            setMessage(error.localizedDescription)
        }
    }

    func stop() {
        requestID = nil
        timeout?.cancel()
        timeout = nil
        connectionID = nil
        connection?.invalidate()
        connection = nil
        if collecting { collecting = false }
        inbox.store(nil)
    }

    private func connect() throws {
        let connection = try PacketCounterService.makeConnection()
        let id = UUID()
        let disconnected: @Sendable () -> Void = { [weak self] in
            Task { @MainActor in
                guard let self, self.connectionID == id else { return }
                self.stop()
                self.setMessage("The packet monitoring service disconnected.")
            }
        }
        connection.interruptionHandler = disconnected
        connection.invalidationHandler = disconnected
        self.connection = connection
        connectionID = id
        connection.resume()
    }

    private func receive(_ data: Data?, error: String?, id: UUID) {
        guard requestID == id else { return }
        requestID = nil
        timeout?.cancel()
        timeout = nil
        let snapshot = data.flatMap { try? PropertyListDecoder().decode(PacketCounterSnapshot.self, from: $0) }
        inbox.store(snapshot)
        let available = snapshot != nil
        if collecting != available { collecting = available }
        setMessage(available ? nil : error ?? "The packet monitoring service returned an unreadable sample.")
    }

    private func setMessage(_ value: String?) {
        if message != value { message = value }
    }
}

struct PacketCounterSettings: View {
    @ObservedObject var client: PacketCounterClient
    let paused: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            switch client.registration.registrationStatus(bundledDaemon: PacketCounterService.name) {
            case .notRegistered:
                Button("Enable Packet Monitoring") { client.changeRegistration(enable: true) }
                Text("macOS requires approval for system-wide packet counters.")
            case .requiresApproval:
                Button("Open Login Items & Extensions") { SMAppService.openSystemSettingsLoginItems() }
                Text("Allow the PulseDeck background item to start packet monitoring.")
            case .enabled:
                Button("Disable Packet Monitoring") { client.changeRegistration(enable: false) }
                if paused {
                    Text("Monitoring is paused.")
                } else if client.collecting {
                    Text("Counting packet lengths by interface and direction.")
                } else if client.message == nil {
                    Text("Waiting for the packet monitoring service.")
                }
            default:
                Text("The packet monitoring service is unavailable in this installation.")
            }
            if !paused && !client.collecting {
                Text("Using per-interface counters until packet monitoring is available.")
            }
            if let message = client.message { Text(message) }
        }
        .font(.caption)
        .foregroundStyle(.secondary)
        .onAppear { client.refreshRegistration() }
    }
}
