import AppKit
import ServiceManagement
import SwiftUI
import UniformTypeIdentifiers

struct DiagnosticReport: Codable, Sendable {
    struct Telemetry: Codable, Sendable {
        let intervalSeconds: Int
        let paused: Bool
        let smartMonitoringEnabled: Bool
        let lastSample: Coverage?
    }

    struct Coverage: Codable, Sendable {
        let timestamp: Date
        let hasCPU: Bool
        let hasGPU: Bool
        let hasMemory: Bool
        let hasDiskActivity: Bool
        let hasNetworkActivity: Bool
        let coreCount: Int
        let sensorCount: Int
        let volumeCount: Int
        let processCount: Int
        let processesWithCPU: Int
        let processesWithDiskActivity: Int

        init(_ sample: Snapshot) {
            timestamp = sample.date
            hasCPU = sample.cpu != nil
            hasGPU = sample.gpu != nil
            hasMemory = sample.memory != nil
            hasDiskActivity = sample.read != nil || sample.write != nil
            hasNetworkActivity = sample.download != nil || sample.upload != nil
            coreCount = sample.cores.count
            sensorCount = sample.sensors.count
            volumeCount = sample.volumes.count
            processCount = sample.processes.count
            processesWithCPU = sample.processes.count { $0.cpu != nil }
            processesWithDiskActivity = sample.processes.count { $0.read != nil || $0.write != nil }
        }
    }

    enum Registration: String, Codable, Sendable {
        case enabled, notRegistered, requiresApproval, notFound, unsupported, unknown

        init(_ status: SMAppService.Status) {
            switch status {
            case .enabled: self = .enabled
            case .notRegistered: self = .notRegistered
            case .requiresApproval: self = .requiresApproval
            case .notFound: self = .notFound
            @unknown default: self = .unknown
            }
        }
    }

    struct Service: Codable, Sendable {
        let registration: Registration
        let active: Bool
        let hasStatusMessage: Bool
    }

    struct Services: Codable, Sendable {
        let processDisk: Service
        let packetCounters: Service
        let fanControl: Service
    }

    let schemaVersion: Int
    let exportedAt: Date
    let appVersion: String?
    let appBuild: String?
    let macOSVersion: String
    let binaryArchitecture: String
    let telemetry: Telemetry
    let services: Services

    @MainActor static func capture(from monitor: Monitor) -> Self {
        monitor.processDisk.refreshRegistration()
        monitor.packetCounters.refreshRegistration()
        monitor.fanService.refreshRegistration()

        #if arch(arm64)
        let architecture = "arm64"
        #elseif arch(x86_64)
        let architecture = "x86_64"
        #else
        let architecture = "unknown"
        #endif

        return Self(
            schemaVersion: 1,
            exportedAt: Date(),
            appVersion: Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String,
            appBuild: Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String,
            macOSVersion: ProcessInfo.processInfo.operatingSystemVersionString,
            binaryArchitecture: architecture,
            telemetry: Telemetry(intervalSeconds: monitor.interval.rawValue, paused: monitor.isPaused,
                                 smartMonitoringEnabled: monitor.smartMonitoringEnabled,
                                 lastSample: monitor.sample.map(Coverage.init)),
            services: Services(
                processDisk: Service(registration: Registration(monitor.processDisk.registration),
                                     active: monitor.processDisk.inbox.latest() != nil,
                                     hasStatusMessage: monitor.processDisk.message != nil),
                packetCounters: Service(registration: Registration(monitor.packetCounters.registration),
                                        active: monitor.packetCounters.collecting,
                                        hasStatusMessage: monitor.packetCounters.message != nil),
                fanControl: Service(registration: FanService.supportsFanControl ? Registration(monitor.fanService.registration) : .unsupported,
                                    active: monitor.fanService.active,
                                    hasStatusMessage: monitor.fanService.message != nil)
            )
        )
    }

    func write(to url: URL) throws {
        try Self.write(self, to: url)
    }

    static func write(_ value: some Encodable, to url: URL) throws {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try encoder.encode(value).write(to: url, options: .atomic)
    }
}

@MainActor struct DiagnosticReportControl: View {
    let monitor: Monitor

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Button("Prepare Diagnostic Report…") { DiagnosticPackageWindow.shared.show(monitor: monitor) }
            Button("Export Diagnostics…", action: export)
        }
    }

    private func export() {
        let panel = NSSavePanel()
        panel.title = "Export PulseDeck Diagnostics"
        panel.allowedContentTypes = [.json]
        panel.nameFieldStringValue = "PulseDeck Diagnostics.json"
        NSApp.activate(ignoringOtherApps: true)
        panel.begin { response in
            guard response == .OK, let url = panel.url else { return }
            do {
                try DiagnosticReport.capture(from: monitor).write(to: url)
            } catch {
                NSAlert(error: error).runModal()
            }
        }
    }
}
