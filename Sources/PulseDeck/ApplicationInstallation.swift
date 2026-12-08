import AppKit
import Security
import SwiftUI

enum ApplicationInstallation {
    enum Location: String, CaseIterable, Identifiable, Sendable {
        case personal = "Applications for this user"
        case shared = "Applications for all users"

        var id: Self { self }

        var directory: URL {
            switch self {
            case .personal:
                FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Applications", isDirectory: true)
            case .shared:
                URL(fileURLWithPath: "/Applications", isDirectory: true)
            }
        }
    }

    enum InstallError: LocalizedError {
        case invalidBundle, destinationOccupied, wrongExistingApp, appInUse

        var errorDescription: String? {
            switch self {
            case .invalidBundle:
                String(localized: "The PulseDeck application signature could not be verified.")
            case .destinationOccupied:
                String(localized: "An item named PulseDeck.app already exists in this folder.")
            case .wrongExistingApp:
                String(localized: "This folder does not contain a PulseDeck copy with a matching signing identity.")
            case .appInUse:
                String(localized: "Quit the copy in this folder, then run Reinstall from a separate, clean copy of PulseDeck.")
            }
        }
    }

    static func install(source: URL, identifier: String, in location: Location) throws -> URL {
        try install(source: source, identifier: identifier, in: location.directory,
                    createDirectory: location == .personal)
    }

    static func install(source: URL, identifier: String, in directory: URL, createDirectory: Bool) throws -> URL {
        try place(source: source, identifier: identifier, directory: directory, createDirectory: createDirectory,
                  replacing: false).app
    }

    struct Placement: Sendable {
        let app: URL
        let previous: URL?
    }

    static func reinstall(source: URL, identifier: String, in directory: URL) throws -> Placement {
        try place(source: source, identifier: identifier, directory: directory, createDirectory: false, replacing: true)
    }

    private static func place(source: URL, identifier: String, directory: URL,
                              createDirectory: Bool, replacing: Bool) throws -> Placement {
        _ = try validate(source, identifier: identifier)

        let files = FileManager.default
        if createDirectory { try files.createDirectory(at: directory, withIntermediateDirectories: true) }
        let installedApp = directory.appendingPathComponent(AppBrand.bundleFileName, isDirectory: true)
        if replacing { try requireStopped(installedApp, source: source, identifier: identifier) }
        let staging = directory.appendingPathComponent(".PulseDeck-\(UUID().uuidString)", isDirectory: true)
        try files.createDirectory(at: staging, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        var retainedBackup = false
        defer { if !retainedBackup { try? files.removeItem(at: staging) } }

        let stagedApp = staging.appendingPathComponent(installedApp.lastPathComponent, isDirectory: true)
        try files.copyItem(at: source, to: stagedApp)
        let stagedCode = try validate(stagedApp, identifier: identifier)
        if replacing {
            try replace(installedApp, with: stagedApp, stagedCode: stagedCode, source: source, identifier: identifier)
            retainedBackup = true
            return Placement(app: installedApp, previous: stagedApp)
        }
        try rename(stagedApp, to: installedApp, flags: UInt32(RENAME_EXCL))
        return Placement(app: installedApp, previous: nil)
    }

    private static func replace(_ installed: URL, with staged: URL, stagedCode: SecStaticCode,
                                source: URL, identifier: String) throws {
        let directory = installed.deletingLastPathComponent()
        let descriptor = open(directory.path, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        guard descriptor >= 0 else { throw posixError(errno, path: directory.path) }
        defer { close(descriptor) }
        guard flock(descriptor, LOCK_EX) == 0 else { throw posixError(errno, path: directory.path) }

        // Bundle resources can be damaged while the executable still proves the installed copy's identity.
        var requirement: SecRequirement?
        let installedFlags = SecCSFlags(rawValue: kSecCSCheckAllArchitectures | kSecCSDoNotValidateResources)
        guard let values = try? installed.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey]),
              values.isDirectory == true, values.isSymbolicLink == false,
              Bundle(url: installed)?.bundleIdentifier == identifier,
              let installedCode = staticCode(at: installed),
              SecCodeCopyDesignatedRequirement(stagedCode, [], &requirement) == errSecSuccess, let requirement,
              SecStaticCodeCheckValidity(installedCode, installedFlags, requirement) == errSecSuccess else {
            throw InstallError.wrongExistingApp
        }
        try requireStopped(installed, source: source, identifier: identifier)
        try rename(staged, to: installed, flags: UInt32(RENAME_SWAP))
    }

    private static func requireStopped(_ installed: URL, source: URL, identifier: String) throws {
        let target = installed.resolvingSymlinksInPath().path
        let running = NSRunningApplication.runningApplications(withBundleIdentifier: identifier)
        if source.resolvingSymlinksInPath().path == target || running.contains(where: {
            $0.bundleURL?.resolvingSymlinksInPath().path == target
        }) {
            throw InstallError.appInUse
        }
    }

    private static func rename(_ source: URL, to target: URL, flags: UInt32) throws {
        let result = renamex_np(source.path, target.path, flags)
        if result != 0 {
            let failure = errno
            if failure == EEXIST { throw InstallError.destinationOccupied }
            throw posixError(failure, path: target.path)
        }
    }

    private static func posixError(_ code: Int32, path: String) -> NSError {
        NSError(domain: NSPOSIXErrorDomain, code: Int(code), userInfo: [NSFilePathErrorKey: path])
    }

    private static func staticCode(at bundle: URL) -> SecStaticCode? {
        var code: SecStaticCode?
        guard SecStaticCodeCreateWithPath(bundle as CFURL, [], &code) == errSecSuccess else { return nil }
        return code
    }

    private static func validate(_ bundle: URL, identifier: String) throws -> SecStaticCode {
        let flags = SecCSFlags(rawValue: kSecCSStrictValidate | kSecCSCheckAllArchitectures | kSecCSCheckNestedCode)
        guard Bundle(url: bundle)?.bundleIdentifier == identifier,
              let code = staticCode(at: bundle),
              SecStaticCodeCheckValidity(code, flags, nil) == errSecSuccess else {
            throw InstallError.invalidBundle
        }
        return code
    }
}

@MainActor final class ApplicationInstallationWindow {
    static let shared = ApplicationInstallationWindow()
    private var windows: [Bool: NSWindow] = [:]

    func show(reinstall: Bool = false) {
        if windows[reinstall] == nil {
            let view = InstallationView(source: Bundle.main.bundleURL, identifier: Bundle.main.bundleIdentifier,
                                        reinstall: reinstall)
            let panel = NSWindow(contentViewController: NSHostingController(rootView: view))
            panel.title = reinstall ? String(localized: "Reinstall PulseDeck") : String(localized: "Install PulseDeck")
            panel.styleMask = [.titled, .closable]
            panel.isReleasedWhenClosed = false
            panel.center()
            windows[reinstall] = panel
        }
        NSApp.activate(ignoringOtherApps: true)
        windows[reinstall]?.makeKeyAndOrderFront(nil)
    }
}

struct InstallationView: View {
    let source: URL
    let identifier: String?
    var reinstall = false
    @State private var location = ApplicationInstallation.Location.personal
    @State private var installing = false
    @State private var installed: URL?
    @State private var previous: URL?
    @State private var confirmReinstall = false
    @State private var failure: String?

    private var current: URL? {
        ApplicationInstallation.Location.allCases.lazy.map(\.directory).first { directory in
            directory.resolvingSymlinksInPath() == source.deletingLastPathComponent().resolvingSymlinksInPath()
        }.map { _ in source }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            if let existing = installed ?? (reinstall ? nil : current) {
                Text(reinstall ? "PulseDeck was reinstalled." : "PulseDeck is in Applications.").font(.headline)
                Text(existing.path(percentEncoded: false)).foregroundStyle(.secondary).textSelection(.enabled)
                HStack {
                    Button("Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting([existing]) }
                    if let previous {
                        Button("Open Backup Folder") { NSWorkspace.shared.open(previous.deletingLastPathComponent()) }
                    }
                }
            } else {
                Text("Choose an Applications folder").font(.headline)
                if reinstall {
                    Text("Run this from a clean copy. Reinstall replaces the app and keeps your settings and history.")
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Picker("Install location", selection: $location) {
                    ForEach(ApplicationInstallation.Location.allCases) { option in
                        Text(LocalizedStringKey(option.rawValue)).tag(option)
                    }
                }
                .disabled(installing)
                Text(location.directory.path(percentEncoded: false)).foregroundStyle(.secondary)
                if let failure {
                    Text(failure).foregroundStyle(.red).fixedSize(horizontal: false, vertical: true)
                }
                HStack {
                    Spacer()
                    if installing { ProgressView().controlSize(.small) }
                    Button(reinstall ? "Reinstall…" : "Install") {
                        if reinstall { confirmReinstall = true }
                        else { install() }
                    }
                        .keyboardShortcut(.defaultAction)
                        .disabled(installing)
                }
            }
        }
        .frame(width: 405, alignment: .leading)
        .padding(22)
        .confirmationDialog("Replace the installed copy of PulseDeck?", isPresented: $confirmReinstall,
                            titleVisibility: .visible) {
            Button("Reinstall", action: install)
            Button("Cancel", role: .cancel) {}
        } message: {
            Text(location.directory.appendingPathComponent("PulseDeck.app").path)
        }
    }

    private func install() {
        guard let identifier else {
            failure = ApplicationInstallation.InstallError.invalidBundle.localizedDescription
            return
        }
        let location = location
        let source = source
        let reinstall = reinstall
        installing = true
        failure = nil
        Task {
            defer { installing = false }
            do {
                let placement = try await Task.detached(priority: .utility) {
                    if reinstall {
                        return try ApplicationInstallation.reinstall(source: source, identifier: identifier, in: location.directory)
                    }
                    let app = try ApplicationInstallation.install(source: source, identifier: identifier, in: location)
                    return ApplicationInstallation.Placement(app: app, previous: nil)
                }.value
                installed = placement.app
                previous = placement.previous
            } catch {
                failure = error.localizedDescription
            }
        }
    }
}
