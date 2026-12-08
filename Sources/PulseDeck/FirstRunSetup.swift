import AppKit
import SwiftUI

@MainActor final class FirstRunSetup {
    static let shared = FirstRunSetup()
    static let offeredKey = "PulseDeck.Setup.offered"

    private var window: NSWindow?

    static func shouldOffer(defaults: UserDefaults = .standard,
                            domain: String? = Bundle.main.bundleIdentifier,
                            historyDirectory: URL = HistoryDisk.defaultDirectory) -> Bool {
        guard !defaults.bool(forKey: offeredKey) else { return false }
        if let domain, let preferences = defaults.persistentDomain(forName: domain),
           SettingsBackup.containsAppPreferences(preferences) {
            return false
        }
        return !HistoryDisk(directory: historyDirectory).hasStoredHistory
    }

    func show(monitor: Monitor, firstRun: Bool = false) {
        if window?.isVisible != true {
            let view = SetupView(monitor: monitor, firstRun: firstRun) { [weak self] in
                self?.window?.close()
            }
            let panel = NSWindow(contentViewController: NSHostingController(rootView: view))
            panel.title = NSLocalizedString("PulseDeck Setup", comment: "")
            panel.styleMask = [.titled, .closable]
            panel.isReleasedWhenClosed = false
            panel.setContentSize(NSSize(width: 560, height: 540))
            panel.center()
            window = panel
        }
        if firstRun { UserDefaults.standard.set(true, forKey: Self.offeredKey) }
        NSApp.activate(ignoringOtherApps: true)
        window?.makeKeyAndOrderFront(nil)
    }
}

@MainActor struct SetupChoices {
    var primary: String
    var combined: String
    var separate: Set<MenuMetric>
    var sensorDetail: SensorDetailLevel
    var showScreenshotIcon: Bool
    var persistPinnedImages: Bool

    init(layout: MenuLayout, sensorDetail: SensorDetailLevel,
         screenshotPrefs: ScreenshotPreferences = .load()) {
        primary = layout.primary
        combined = layout.combined
        separate = Set(MenuMetric.allCases.filter { layout.visibility($0).wrappedValue })
        self.sensorDetail = sensorDetail
        self.showScreenshotIcon = screenshotPrefs.showScreenshotMenuBarItem
        self.persistPinnedImages = screenshotPrefs.persistPinnedImages
    }

    func apply(to layout: MenuLayout, sensorDetail: Binding<SensorDetailLevel>,
               defaults: UserDefaults = .standard) {
        if layout.combined != combined { layout.combined = combined }
        if layout.primary != primary { layout.primary = primary }
        for metric in MenuMetric.allCases {
            let visibility = layout.visibility(metric)
            let show = separate.contains(metric)
            if visibility.wrappedValue != show { visibility.wrappedValue = show }
        }
        if sensorDetail.wrappedValue != self.sensorDetail { sensorDetail.wrappedValue = self.sensorDetail }
        var prefs = ScreenshotPreferences.load(from: defaults)
        if prefs.showScreenshotMenuBarItem != showScreenshotIcon || prefs.persistPinnedImages != persistPinnedImages {
            prefs.showScreenshotMenuBarItem = showScreenshotIcon
            prefs.persistPinnedImages = persistPinnedImages
            prefs.save(to: defaults)
        }
    }
}

private struct SetupView: View {
    @ObservedObject var monitor: Monitor
    let firstRun: Bool
    let close: () -> Void

    private let layout = MenuLayout()
    @AppStorage(SensorDetailLevel.defaultsKey) private var sensorDetail = SensorDetailLevel.detailed
    @State private var choices: SetupChoices?
    @State private var integrations = false

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading, spacing: 6) {
                if integrations {
                    Text("Login and system services").font(.title2.bold())
                    Text("Optional macOS services can be enabled here and take effect immediately.").foregroundStyle(.secondary)
                } else {
                    Text("Set up your PulseDeck workbench").font(.title2.bold())
                    Text("Configure system telemetry, screenshot & pinning tools, space management, and world clocks.")
                        .foregroundStyle(.secondary)
                }
            }
            .padding(24)

            Divider()
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    if integrations {
                        Button("Install PulseDeck…") { ApplicationInstallationWindow.shared.show() }
                        LaunchAtLoginSetting()
                        Divider()
                        DisclosureGroup("System process disk activity") {
                            ProcessDiskSettings(client: monitor.processDisk).padding(.top, 6)
                        }
                        if FanService.supportsFanControl {
                            DisclosureGroup("Fan control") {
                                FanServiceRegistration(client: monitor.fanService, isPaused: monitor.isPaused)
                                    .padding(.top, 6)
                            }
                        }
                    } else if let draft = Binding($choices) {
                        appearance(draft)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(24)
            }
            Divider()

            HStack {
                Button(firstRun ? "Skip Setup" : "Cancel", action: close)
                Spacer()
                if integrations {
                    Button("Back") { integrations = false }
                    Button("Done") {
                        choices?.apply(to: layout, sensorDetail: $sensorDetail)
                        close()
                    }
                    .keyboardShortcut(.defaultAction)
                } else {
                    Button("Continue") { integrations = true }
                        .keyboardShortcut(.defaultAction)
                }
            }
            .padding(16)
        }
        .frame(width: 560, height: 540, alignment: .topLeading)
        .onAppear {
            if choices == nil { choices = SetupChoices(layout: layout, sensorDetail: sensorDetail) }
        }
    }

    private func appearance(_ draft: Binding<SetupChoices>) -> some View {
        VStack(alignment: .leading, spacing: 14) {
            // Workbench Modules overview
            VStack(alignment: .leading, spacing: 8) {
                Text("Screenshot, Pinning & OCR").font(.headline)
                Toggle("Show Screenshot icon in menu bar", isOn: draft.showScreenshotIcon)
                Toggle("Keep pinned images across restarts", isOn: draft.persistPinnedImages)
                Text("Default shortcuts: F1 to capture · F3 to pin clipboard · ⇧F3 to toggle pins.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Divider()

            Text("System Telemetry Menu Bar").font(.headline)
            Picker("Main menu bar item", selection: draft.primary) {
                Text("Overview").tag(MenuLayout.overviewItem)
                Text("Overview with CPU Percentage").tag(MenuLayout.overviewCPUItem)
                ForEach(MenuMetric.allCases) { Text(LocalizedStringKey($0.rawValue)).tag($0.rawValue) }
                Text("Combined").tag("Combined")
            }
            if draft.wrappedValue.primary == "Combined" {
                VStack(alignment: .leading, spacing: 6) {
                    Text("Combined menu bar metrics").font(.headline)
                    MetricOrderEditor(stored: draft.combined, addLabel: "Add menu bar item", allowsSpacers: true)
                }
            }
            Text("Additional menu bar readouts").font(.headline)
            LazyVGrid(columns: [GridItem(.flexible(), alignment: .leading), GridItem(.flexible(), alignment: .leading)],
                      alignment: .leading, spacing: 9) {
                ForEach(MenuMetric.allCases) { metric in
                    Toggle(LocalizedStringKey(metric.rawValue), isOn: Binding(
                        get: { draft.wrappedValue.separate.contains(metric) },
                        set: { show in
                            if show { draft.wrappedValue.separate.insert(metric) }
                            else { draft.wrappedValue.separate.remove(metric) }
                        }
                    ))
                    .disabled(MenuLayout.primaryShows(metric, primary: draft.wrappedValue.primary,
                                                      combined: draft.wrappedValue.combined))
                }
            }
            Divider()
            Picker("Sensor detail", selection: draft.sensorDetail) {
                ForEach(SensorDetailLevel.allCases) { Text(LocalizedStringKey($0.rawValue)).tag($0) }
            }
        }
    }
}
