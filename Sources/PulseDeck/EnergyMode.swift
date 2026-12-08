import Foundation
import SwiftUI

enum EnergyMode: Int, CaseIterable, Identifiable {
    case automatic = 0, lowPower = 1, highPower = 2

    var id: Self { self }

    var label: String {
        switch self {
        case .automatic: return "Automatic"
        case .lowPower: return "Low Power"
        case .highPower: return "High Power"
        }
    }
}

struct EnergyProfile {
    let source: PowerSource
    let mode: EnergyMode
    let modes: [EnergyMode]
    let setting: String

    init?(source: PowerSource, capabilities: String, configuration: String) {
        guard let header = Self.header(for: source),
              capabilities.split(whereSeparator: \.isNewline).first == "Capabilities for \(header):",
              let entry = Self.configuredMode(in: configuration, for: source) else { return nil }
        let keys = Set(capabilities.split(whereSeparator: \.isNewline).dropFirst()
            .map { $0.trimmingCharacters(in: .whitespaces) })
        let supportsHigh = entry.setting == "powermode" && (keys.contains("highpowermode") || keys.contains("powermode"))
        let supportsLow = keys.contains("lowpowermode") || keys.contains("powermode")
        guard supportsLow || supportsHigh else { return nil }
        self.source = source
        mode = entry.mode
        setting = entry.setting
        modes = EnergyMode.allCases.filter {
            switch $0 {
            case .automatic: return true
            case .lowPower: return supportsLow
            case .highPower: return supportsHigh
            }
        }
        guard modes.contains(mode) else { return nil }
    }

    static func configuredMode(in configuration: String, for source: PowerSource) -> (mode: EnergyMode, setting: String)? {
        guard let header = header(for: source) else { return nil }
        var isSelectedSource = false
        for line in configuration.split(whereSeparator: \.isNewline) {
            if line.first?.isWhitespace != true {
                isSelectedSource = line == header + ":"
                continue
            }
            guard isSelectedSource else { continue }
            let fields = line.split(whereSeparator: \.isWhitespace)
            guard fields.count == 2, fields[0] == "powermode" || fields[0] == "lowpowermode",
                  let value = Int(fields[1]), let mode = EnergyMode(rawValue: value),
                  fields[0] == "powermode" || mode != .highPower else { continue }
            return (mode, String(fields[0]))
        }
        return nil
    }

    private static func header(for source: PowerSource) -> String? {
        switch source {
        case .adapter: return "AC Power"
        case .battery: return "Battery Power"
        case .ups: return nil
        }
    }

    func changeArguments(to mode: EnergyMode) -> [String]? {
        guard modes.contains(mode), mode != self.mode else { return nil }
        return [source == .battery ? "-b" : "-c", setting, String(mode.rawValue)]
    }
}

enum EnergyModeError: LocalizedError {
    case sourceUnavailable, cancelled, commandFailed, changeUnconfirmed

    var errorDescription: String? {
        switch self {
        case .sourceUnavailable: return "Check the current power source and try again."
        case .cancelled: return nil
        case .commandFailed: return "macOS could not change the energy mode. Check administrator access and try again."
        case .changeUnconfirmed: return "macOS did not report the requested energy mode."
        }
    }
}

enum EnergyModeSystem {
    static func read(_ source: PowerSource) -> EnergyProfile? {
        guard source != .ups,
              let capabilities = try? pmset(["-g", "cap"]), capabilities.status == 0,
              let configuration = try? pmset(["-g", "custom"]), configuration.status == 0 else { return nil }
        return EnergyProfile(source: source, capabilities: capabilities.text, configuration: configuration.text)
    }

    static func change(_ mode: EnergyMode, source: PowerSource) throws {
        try change(mode, source: source, read: read, authorize: authorizedChange, configuredMode: { source in
            guard let output = try? pmset(["-g", "custom"]), output.status == 0 else { return nil }
            return EnergyProfile.configuredMode(in: output.text, for: source)?.mode
        })
    }

    static func change(_ mode: EnergyMode, source: PowerSource, read: (PowerSource) -> EnergyProfile?,
                       authorize: ([String]) throws -> Void, configuredMode: (PowerSource) -> EnergyMode?) throws {
        guard let profile = read(source), profile.source == source, profile.modes.contains(mode) else {
            throw EnergyModeError.sourceUnavailable
        }
        guard let arguments = profile.changeArguments(to: mode) else { return }
        try authorize(arguments)
        guard configuredMode(source) == mode else { throw EnergyModeError.changeUnconfirmed }
    }

    private static func authorizedChange(_ arguments: [String]) throws {
        // All arguments come from the detected profile and the fixed mode enumeration.
        let command = "LC_ALL=C /usr/bin/pmset " + arguments.joined(separator: " ")
        let script = "do shell script \"\(command)\" with administrator privileges"
        let result = try run("/usr/bin/osascript", ["-e", script])
        if result.text.contains("(-128)") { throw EnergyModeError.cancelled }
        guard result.status == 0 else { throw EnergyModeError.commandFailed }
    }

    private static func pmset(_ arguments: [String]) throws -> (status: Int32, text: String) {
        try run("/usr/bin/pmset", arguments)
    }

    private static func run(_ executable: String, _ arguments: [String]) throws -> (status: Int32, text: String) {
        let process = Process()
        let output = Pipe()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        process.environment = ProcessInfo.processInfo.environment.merging(["LC_ALL": "C"]) { _, value in value }
        process.standardOutput = output
        process.standardError = output
        try process.run()
        let data = output.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return (process.terminationStatus, String(decoding: data, as: UTF8.self))
    }
}

@MainActor final class EnergyModeControl: ObservableObject {
    @Published private(set) var profile: EnergyProfile?
    @Published private(set) var applying = false
    @Published private(set) var message: String?
    private var revision = 0

    func refresh(_ source: PowerSource) async {
        guard !applying else { return }
        revision += 1
        let request = revision
        let result = await Task.detached(priority: .utility) { EnergyModeSystem.read(source) }.value
        guard !Task.isCancelled, revision == request else { return }
        profile = result
    }

    func select(_ mode: EnergyMode, for source: PowerSource) {
        guard !applying, let profile, profile.source == source, profile.changeArguments(to: mode) != nil else { return }
        applying = true
        message = nil
        revision += 1
        Task {
            let result = await Task.detached(priority: .userInitiated) {
                do {
                    try EnergyModeSystem.change(mode, source: source)
                    return nil as String?
                } catch EnergyModeError.cancelled {
                    return nil
                } catch {
                    return error.localizedDescription
                }
            }.value
            message = result
            applying = false
            await refresh(source)
        }
    }
}

struct EnergyModeRow: View {
    @ObservedObject var control: EnergyModeControl
    let source: PowerSource?
    let lowPower: Bool?
    let paused: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            if let source, let profile = control.profile, profile.source == source {
                Picker("Energy mode", selection: Binding(get: { profile.mode }, set: { control.select($0, for: source) })) {
                    ForEach(profile.modes) { mode in
                        Text(mode.label).tag(mode)
                    }
                }
                .pickerStyle(.menu)
                .disabled(control.applying)
                .accessibilityHint("Changes the setting for " + source.rawValue)
            } else {
                LabeledContent("Energy mode", value: lowPower == true ? EnergyMode.lowPower.label : "Unavailable")
            }
            if control.applying {
                ProgressView("Changing energy mode…").controlSize(.small)
            }
            if let message = control.message {
                Text(message).font(.caption).foregroundStyle(.secondary)
            }
        }
        .task(id: RefreshKey(source: source, paused: paused)) {
            guard let source, source != .ups else { return }
            await control.refresh(source)
            guard !paused else { return }
            while !Task.isCancelled {
                do { try await Task.sleep(for: .seconds(5)) } catch { return }
                await control.refresh(source)
            }
        }
    }

    private struct RefreshKey: Hashable {
        let source: PowerSource?
        let paused: Bool
    }
}
