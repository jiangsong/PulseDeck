import SwiftUI

enum FanPowerAction: String, CaseIterable, Codable {
    case unchanged, system, manual, curve

    var mode: FanControlMode? {
        switch self {
        case .unchanged: return nil
        case .system: return .system
        case .manual: return .manual
        case .curve: return .curve
        }
    }

    var title: String { mode?.title ?? "Keep current mode" }
}

struct FanPowerPolicy: Equatable, RawRepresentable {
    static let defaultsKey = "PulseDeck.FanPowerPolicy"

    private struct Actions: Codable, Equatable {
        var adapter = FanPowerAction.unchanged
        var battery = FanPowerAction.unchanged
        var ups = FanPowerAction.unchanged
    }

    private var actions = Actions()

    init() {}

    init?(rawValue: String) {
        guard let decoded = try? JSONDecoder().decode(Actions.self, from: Data(rawValue.utf8)) else { return nil }
        actions = decoded
    }

    var rawValue: String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        return (try? encoder.encode(actions)).map { String(decoding: $0, as: UTF8.self) } ?? ""
    }

    var isConfigured: Bool { actions != Actions() }
    var usesManualSpeeds: Bool { [actions.adapter, actions.battery, actions.ups].contains(.manual) }

    subscript(source: PowerSource) -> FanPowerAction {
        get { actions[keyPath: Self.keyPath(for: source)] }
        set { actions[keyPath: Self.keyPath(for: source)] = newValue }
    }

    private static func keyPath(for source: PowerSource) -> WritableKeyPath<Actions, FanPowerAction> {
        switch source {
        case .adapter: return \.adapter
        case .battery: return \.battery
        case .ups: return \.ups
        }
    }
}

struct FanPowerTransitions {
    private var observed: (source: PowerSource, action: FanPowerAction)?

    mutating func observe(_ source: PowerSource?, policy: FanPowerPolicy, apply: (FanControlMode) -> Bool) {
        guard policy.isConfigured else {
            observed = nil
            return
        }
        guard let source else { return }
        let action = policy[source]
        guard observed?.source != source || observed?.action != action else { return }
        if let mode = action.mode, !apply(mode) { return }
        observed = (source, action)
    }
}

struct FanPowerSettings: View {
    @AppStorage(FanPowerPolicy.defaultsKey) private var policy = FanPowerPolicy()

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            actionPicker(.adapter)
            actionPicker(.battery)
            actionPicker(.ups)
            Text("Rules apply when PulseDeck detects a power source or when you edit its rule. Automatic switching requires the enabled fan service on a supported Mac.")
                .font(.caption)
                .foregroundStyle(.secondary)
            if policy.usesManualSpeeds {
                Text("Apply manual speeds in Fan control first. Rules reuse those speeds until PulseDeck quits.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
    }

    private func actionPicker(_ source: PowerSource) -> some View {
        let action = Binding(get: { policy[source] }, set: { policy[source] = $0 })
        return Picker(source.rawValue, selection: action) {
            ForEach(FanPowerAction.allCases, id: \.self) { action in
                Text(action.title).tag(action)
            }
        }
    }
}
