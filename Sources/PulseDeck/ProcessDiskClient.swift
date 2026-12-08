import ServiceManagement
import SwiftUI

final class ProcessDiskInbox: @unchecked Sendable {
    private let lock = NSLock()
    private var snapshot: ProcessDiskSnapshot?

    func store(_ snapshot: ProcessDiskSnapshot?) {
        lock.lock()
        self.snapshot = snapshot
        lock.unlock()
    }

    func latest() -> ProcessDiskSnapshot? {
        lock.lock()
        defer { lock.unlock() }
        guard let snapshot, ProcessInfo.processInfo.systemUptime - snapshot.uptime <= 15 else { return nil }
        return snapshot
    }
}

@MainActor final class ProcessDiskClient: ObservableObject {
    let inbox = ProcessDiskInbox()
    private let service = SMAppService.daemon(plistName: ProcessDiskService.name + ".plist")
    private var connection: NSXPCConnection?
    private var connectionID: UUID?
    private var requestID: UUID?
    private var timeout: Task<Void, Never>?

    @Published private(set) var registration: SMAppService.Status = .notRegistered
    @Published private(set) var message: String?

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

    func update() {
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
                self.fail()
            }
            ProcessDiskService.request(connection) { [weak self] data in
                Task { @MainActor in self?.receive(data, id: id) }
            }
        } catch {
            fail()
        }
    }

    func stop() {
        requestID = nil
        timeout?.cancel()
        timeout = nil
        connectionID = nil
        connection?.invalidate()
        connection = nil
        inbox.store(nil)
    }

    private func connect() throws {
        let connection = try ProcessDiskService.makeConnection()
        let id = UUID()
        let disconnected: @Sendable () -> Void = { [weak self] in
            Task { @MainActor in
                guard let self, self.connectionID == id else { return }
                self.fail()
            }
        }
        connection.interruptionHandler = disconnected
        connection.invalidationHandler = disconnected
        connectionID = id
        self.connection = connection
        connection.resume()
    }

    private func receive(_ data: Data?, id: UUID) {
        guard requestID == id else { return }
        guard let data, let snapshot = try? PropertyListDecoder().decode(ProcessDiskSnapshot.self, from: data)
        else { fail(); return }
        requestID = nil
        timeout?.cancel()
        timeout = nil
        inbox.store(snapshot)
        setMessage(nil)
    }

    private func fail() {
        stop()
        setMessage("Could not read system process disk activity from the background item.")
    }

    private func setMessage(_ text: String?) {
        if message != text { message = text }
    }
}

struct ProcessDiskSettings: View {
    @ObservedObject var client: ProcessDiskClient

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            switch client.registration.registrationStatus(bundledDaemon: ProcessDiskService.name) {
            case .notRegistered:
                Button("Enable System Process Disk Monitoring") { client.changeRegistration(enable: true) }
                Text("Allow PulseDeck to show disk reads and writes for processes owned by macOS or other users.")
            case .requiresApproval:
                Button("Open Login Items & Extensions") { SMAppService.openSystemSettingsLoginItems() }
                Text("Allow the PulseDeck background item to read system process disk activity.")
                Button("Cancel Request") { client.changeRegistration(enable: false) }
            case .enabled:
                Button("Disable System Process Disk Monitoring") { client.changeRegistration(enable: false) }
            default:
                Text("System process disk monitoring is unavailable in this installation.")
            }
            if let message = client.message { Text(message) }
        }
        .font(.caption)
        .foregroundStyle(.secondary)
        .onAppear { client.refreshRegistration() }
    }
}
