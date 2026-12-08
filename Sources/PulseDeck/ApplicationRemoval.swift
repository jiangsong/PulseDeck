import AppKit
import ServiceManagement

@MainActor
enum ApplicationRemoval {
    struct Failure: LocalizedError {
        let detail: String
        var errorDescription: String? { detail }
    }

    struct Service {
        let name: String
        let status: () -> SMAppService.Status
        let unregister: () throws -> Void

        init(_ name: String, _ service: SMAppService) {
            self.init(name, status: { service.status }, unregister: { try service.unregister() })
        }

        init(_ name: String, status: @escaping () -> SMAppService.Status, unregister: @escaping () throws -> Void) {
            self.name = name
            self.status = status
            self.unregister = unregister
        }

        func removeRegistration() throws {
            guard !isAbsent else { return }
            do {
                try unregister()
            } catch {
                if !isAbsent {
                    throw Failure(detail: "\(name): \(error.localizedDescription)")
                }
            }
            guard isAbsent else {
                throw Failure(detail: String(localized: "macOS still reports an active registration for \(name)."))
            }
        }

        private var isAbsent: Bool {
            let current = status()
            return current == .notRegistered || current == .notFound
        }
    }

    static func uninstall(_ bundle: Bundle, identifier: String, services: [Service],
                          restoreFans: () async throws -> Void) async throws -> URL? {
        let url = bundle.bundleURL.resolvingSymlinksInPath()
        guard bundle.bundleIdentifier == identifier, url.pathExtension == "app",
              !url.pathComponents.contains("AppTranslocation"),
              FileManager.default.isWritableFile(atPath: url.deletingLastPathComponent().path) else {
            throw Failure(detail: String(localized: "PulseDeck needs a writable application location before it can be moved to the Trash."))
        }
        let original = try fileIdentity(at: url)
        try await restoreFans()
        try checkIdentity()
        for service in services { try service.removeRegistration() }
        try checkIdentity()

        var destination: NSURL?
        try FileManager.default.trashItem(at: url, resultingItemURL: &destination)
        return destination as URL?

        func checkIdentity() throws {
            guard let current = try? fileIdentity(at: url), current == original else {
                throw Failure(detail: String(localized: "The PulseDeck copy at this location changed. Open it again before uninstalling."))
            }
        }
    }

    private static func fileIdentity(at url: URL) throws -> (device: NSNumber, inode: NSNumber) {
        let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
        guard attributes[.type] as? FileAttributeType == .typeDirectory,
              let device = attributes[.systemNumber] as? NSNumber,
              let inode = attributes[.systemFileNumber] as? NSNumber else {
            throw Failure(detail: String(localized: "PulseDeck could not verify the application at this location."))
        }
        return (device, inode)
    }
}

@MainActor
final class ApplicationRemovalWindow {
    static let shared = ApplicationRemovalWindow()
    private var isRemoving = false

    static func confirmation(for location: URL) -> NSAlert {
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = String(localized: "Uninstall PulseDeck?")
        alert.informativeText = String(localized: "PulseDeck will unregister its background services, move this copy to the Trash, and quit. Settings and measurement history will be kept.") +
            "\n\n" + location.path
        alert.addButton(withTitle: String(localized: "Cancel")).keyEquivalent = "\u{1b}"
        let remove = alert.addButton(withTitle: String(localized: "Move to Trash"))
        remove.hasDestructiveAction = true
        return alert
    }

    func show(restoreFans: @escaping () async throws -> Void, finish: @escaping () -> Void) {
        let bundle = Bundle.main
        guard !isRemoving, let identifier = bundle.bundleIdentifier else { return }
        isRemoving = true
        let alert = Self.confirmation(for: bundle.bundleURL)
        NSApp.activate(ignoringOtherApps: true)
        guard alert.runModal() == .alertSecondButtonReturn else {
            isRemoving = false
            return
        }
        Task {
            defer { isRemoving = false }
            do {
                let services: [ApplicationRemoval.Service] = [
                    .init(String(localized: "Fan service"), .daemon(plistName: FanService.name + ".plist")),
                    .init(String(localized: "Process disk service"), .daemon(plistName: ProcessDiskService.name + ".plist")),
                    .init(String(localized: "Packet counter service"), .daemon(plistName: PacketCounterService.name + ".plist")),
                    .init(String(localized: "Launch at Login"), .mainApp)
                ]
                _ = try await ApplicationRemoval.uninstall(bundle, identifier: identifier, services: services) {
                    guard NSRunningApplication.runningApplications(withBundleIdentifier: identifier)
                        .allSatisfy({ $0.processIdentifier == ProcessInfo.processInfo.processIdentifier }) else {
                        throw ApplicationRemoval.Failure(detail: String(localized: "Quit other running copies of PulseDeck and try again."))
                    }
                    try await restoreFans()
                }
                finish()
            } catch {
                let failure = NSAlert()
                failure.alertStyle = .warning
                failure.messageText = String(localized: "PulseDeck could not be uninstalled")
                failure.informativeText = error.localizedDescription
                failure.runModal()
            }
        }
    }
}
