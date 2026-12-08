import AppKit
import ServiceManagement
import SwiftUI

@MainActor final class LaunchAtLogin: ObservableObject {
    private let service = SMAppService.mainApp
    @Published private(set) var status: SMAppService.Status = .notRegistered
    @Published private(set) var errorMessage: String?

    var isRequested: Bool { status == .enabled || status == .requiresApproval }

    func refresh() {
        let current = service.status
        guard current != status else { return }
        status = current
        errorMessage = nil
    }

    func setRequested(_ requested: Bool) {
        refresh()
        guard requested != isRequested else { return }
        errorMessage = nil
        do {
            if requested {
                try service.register()
            } else {
                try service.unregister()
            }
            refresh()
        } catch {
            refresh()
            if requested != isRequested { errorMessage = error.localizedDescription }
        }
    }
}

struct LaunchAtLoginSetting: View {
    @StateObject private var login = LaunchAtLogin()

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Toggle("Open at login", isOn: Binding(get: { login.isRequested }, set: login.setRequested))
            if login.status == .requiresApproval {
                Text("Allow PulseDeck in Login Items to start it automatically.")
                    .font(.caption).foregroundStyle(.secondary)
                Button("Open Login Items Settings") { SMAppService.openSystemSettingsLoginItems() }
            }
            if let error = login.errorMessage {
                Text(error).font(.caption).foregroundStyle(.red)
            }
        }
        .onAppear(perform: login.refresh)
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            login.refresh()
        }
    }
}
