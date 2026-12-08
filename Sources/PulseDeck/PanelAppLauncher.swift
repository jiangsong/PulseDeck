import AppKit
import SwiftUI
import UniformTypeIdentifiers

enum LauncherSection: String, CaseIterable {
    case combined = "Combined"
    case cpu = "Activity · CPU and GPU"
    case memory = "Activity · Memory"
    case disks = "Hardware · Storage"
    case sensors = "Hardware · Sensors"
    case network = "Network"
    case battery = "Power"
    case clocks = "Places · Clocks"
    case weather = "Places · Weather & Sky"
    case astronomy = "Places · Astronomy"
}

enum SystemSettingsDestination: String, CaseIterable, Codable {
    case appearance, battery, bluetooth, dateAndTime, displays, keyboard, mouse
    case network, sharing, sound, storage, timeMachine, wifi

    var title: LocalizedStringKey {
        switch self {
        case .appearance: "Appearance"
        case .battery: "Battery"
        case .bluetooth: "Bluetooth"
        case .dateAndTime: "Date & Time"
        case .displays: "Displays"
        case .keyboard: "Keyboard"
        case .mouse: "Mouse"
        case .network: "Network"
        case .sharing: "Sharing"
        case .sound: "Sound"
        case .storage: "Storage"
        case .timeMachine: "Time Machine"
        case .wifi: "Wi-Fi"
        }
    }

    var url: URL {
        let identifier: String
        switch self {
        case .appearance: identifier = "com.apple.Appearance-Settings.extension"
        case .battery: identifier = "com.apple.Battery-Settings.extension"
        case .bluetooth: identifier = "com.apple.BluetoothSettings"
        case .dateAndTime: identifier = "com.apple.Date-Time-Settings.extension"
        case .displays: identifier = "com.apple.Displays-Settings.extension"
        case .keyboard: identifier = "com.apple.Keyboard-Settings.extension"
        case .mouse: identifier = "com.apple.Mouse-Settings.extension"
        case .network: identifier = "com.apple.Network-Settings.extension"
        case .sharing: identifier = "com.apple.Sharing-Settings.extension"
        case .sound: identifier = "com.apple.Sound-Settings.extension"
        case .storage: identifier = "com.apple.settings.Storage"
        case .timeMachine: identifier = "com.apple.Time-Machine-Settings.extension"
        case .wifi: identifier = "com.apple.wifi-settings-extension"
        }
        return URL(string: "x-apple.systempreferences:\(identifier)")!
    }
}

struct PanelSettingsLaunchers: RawRepresentable {
    static let defaultsKey = "PulseDeck.PanelSettingsLaunchers"
    private var destinations: [String: SystemSettingsDestination] = [:]

    init() {}

    init?(rawValue: String) {
        guard let decoded = try? JSONDecoder().decode([String: SystemSettingsDestination].self, from: Data(rawValue.utf8)),
              decoded.keys.allSatisfy({ LauncherSection(rawValue: $0) != nil }) else { return nil }
        destinations = decoded
    }

    var rawValue: String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        guard let data = try? encoder.encode(destinations) else { return "{}" }
        return String(decoding: data, as: UTF8.self)
    }

    subscript(_ section: LauncherSection) -> SystemSettingsDestination? {
        get { destinations[section.rawValue] }
        set { destinations[section.rawValue] = newValue }
    }
}

struct LauncherApplication: Codable, Equatable {
    let bundleID: String
    let path: String
    let name: String

    init?(url: URL) {
        guard url.isFileURL, url.pathExtension.lowercased() == "app",
              let data = try? Data(contentsOf: url.appendingPathComponent("Contents/Info.plist")),
              let properties = (try? PropertyListSerialization.propertyList(from: data, format: nil)) as? [String: Any],
              let bundleID = properties["CFBundleIdentifier"] as? String, !bundleID.isEmpty,
              let executable = properties["CFBundleExecutable"] as? String, !executable.isEmpty,
              !executable.contains("/"), executable != ".", executable != "..",
              FileManager.default.isExecutableFile(atPath: url.appendingPathComponent("Contents/MacOS")
                  .appendingPathComponent(executable).path) else { return nil }
        if let packageType = properties["CFBundlePackageType"] as? String, packageType != "APPL" { return nil }
        self.bundleID = bundleID
        self.path = url.path
        self.name = url.deletingPathExtension().lastPathComponent
    }

    var isValid: Bool {
        !bundleID.isEmpty && !name.isEmpty && path.hasPrefix("/") &&
            URL(fileURLWithPath: path).pathExtension.lowercased() == "app"
    }

    func installedURL(locate: (String) -> URL?) -> URL? {
        let selectedURL = URL(fileURLWithPath: path, isDirectory: true)
        if Self(url: selectedURL)?.bundleID == bundleID { return selectedURL }
        if let found = locate(bundleID), Self(url: found)?.bundleID == bundleID { return found }
        return nil
    }
}

struct PanelAppLaunchers: RawRepresentable {
    static let defaultsKey = "PulseDeck.PanelAppLaunchers"
    private var applications: [String: LauncherApplication] = [:]

    init() {}

    init?(rawValue: String) {
        guard let decoded = try? JSONDecoder().decode([String: LauncherApplication].self, from: Data(rawValue.utf8)),
              decoded.allSatisfy({ LauncherSection(rawValue: $0.key) != nil && $0.value.isValid }) else { return nil }
        applications = decoded
    }

    var rawValue: String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        guard let data = try? encoder.encode(applications) else { return "{}" }
        return String(decoding: data, as: UTF8.self)
    }

    subscript(_ section: LauncherSection) -> LauncherApplication? {
        get { applications[section.rawValue] }
        set { applications[section.rawValue] = newValue }
    }
}

@MainActor
struct PanelAppLauncherRow: View {
    let application: LauncherApplication

    var body: some View {
        Button(action: open) {
            Label("Open \(application.name)", systemImage: "arrow.up.forward.app")
        }
        .controlSize(.small)
    }

    private func open() {
        let workspace = NSWorkspace.shared
        guard let url = application.installedURL(locate: workspace.urlForApplication(withBundleIdentifier:)) else {
            showLauncherError("Couldn’t find \(application.name).",
                              detail: "Choose its current location in Settings → App launchers.")
            return
        }
        Task {
            do { _ = try await workspace.openApplication(at: url, configuration: .init()) }
            catch { showLauncherError("Couldn’t open \(application.name).", detail: error.localizedDescription) }
        }
    }
}

@MainActor
struct PanelSettingsLauncherRow: View {
    let destination: SystemSettingsDestination

    var body: some View {
        Button(action: open) {
            Label(destination.title, systemImage: "gear")
        }
        .controlSize(.small)
        .help("Open in System Settings")
    }

    private func open() {
        guard !NSWorkspace.shared.open(destination.url) else { return }
        showLauncherError(String(localized: "Couldn’t open System Settings."),
                          detail: String(localized: "Open System Settings from the Apple menu."))
    }
}

@MainActor
struct PanelAppLauncherSettings: View {
    @AppStorage(PanelAppLaunchers.defaultsKey) private var launchers = PanelAppLaunchers()
    @AppStorage(PanelSettingsLaunchers.defaultsKey) private var settingsLaunchers = PanelSettingsLaunchers()
    @State private var section = LauncherSection.combined

    var body: some View {
        DisclosureGroup("App launchers") {
            VStack(alignment: .leading, spacing: 8) {
                Picker("Panel", selection: $section) {
                    ForEach(LauncherSection.allCases, id: \.self) { section in
                        Text(section.rawValue).tag(section)
                    }
                }
                HStack {
                    if let application = launchers[section] {
                        Text(application.name).lineLimit(1).help(application.path)
                        Spacer()
                        Button("Remove") { launchers[section] = nil }
                    } else {
                        Text("No application selected").foregroundStyle(.secondary)
                        Spacer()
                    }
                    Button("Choose App…") { choose(for: section) }
                }
                Picker("System Settings Shortcut", selection: Binding(
                    get: { settingsLaunchers[section] },
                    set: { settingsLaunchers[section] = $0 }
                )) {
                    Text("None").tag(nil as SystemSettingsDestination?)
                    ForEach(SystemSettingsDestination.allCases, id: \.self) { destination in
                        Text(destination.title).tag(Optional(destination))
                    }
                }
            }
            .padding(.top, 6)
        }
    }

    private func choose(for section: LauncherSection) {
        let panel = NSOpenPanel()
        panel.title = "Choose an App for \(section.rawValue)"
        panel.prompt = "Choose"
        panel.allowedContentTypes = [.applicationBundle]
        panel.directoryURL = URL(fileURLWithPath: "/Applications", isDirectory: true)
        NSApp.activate(ignoringOtherApps: true)
        panel.begin { response in
            guard response == .OK, let url = panel.url else { return }
            guard let application = LauncherApplication(url: url) else {
                showLauncherError("Couldn’t use this application.", detail: "Choose an installed macOS app.")
                return
            }
            launchers[section] = application
        }
    }
}

@MainActor
private func showLauncherError(_ message: String, detail: String) {
    let alert = NSAlert()
    alert.messageText = message
    alert.informativeText = detail
    NSApp.activate(ignoringOtherApps: true)
    alert.runModal()
}
