import AppKit
import SwiftUI

enum AppLanguage: String, CaseIterable, Identifiable, Equatable {
    case system = "system"
    case english = "en"
    case simplifiedChinese = "zh-Hans"
    case traditionalChinese = "zh-Hant"
    case japanese = "ja"
    case german = "de"
    case french = "fr"

    static let defaultsKey = "AppleLanguages"
    static let selectionKey = "PulseDeck.AppLanguage"

    var id: String { rawValue }

    var nativeName: String {
        switch self {
        case .system: return String(localized: "System Default")
        case .english: return "English"
        case .simplifiedChinese: return "简体中文"
        case .traditionalChinese: return "繁體中文"
        case .japanese: return "日本語"
        case .german: return "Deutsch"
        case .french: return "Français"
        }
    }

    static func current(in defaults: UserDefaults = .standard) -> AppLanguage {
        if let raw = defaults.string(forKey: selectionKey), let matched = AppLanguage(rawValue: raw) {
            return matched
        }
        return .system
    }

    func apply(to defaults: UserDefaults = .standard) {
        if self == .system {
            defaults.removeObject(forKey: Self.selectionKey)
            defaults.removeObject(forKey: Self.defaultsKey)
        } else {
            defaults.set(rawValue, forKey: Self.selectionKey)
            defaults.set([rawValue], forKey: Self.defaultsKey)
        }
    }

    @MainActor static func relaunch() {
        let bundlePath = Bundle.main.bundleURL.path
        let escaped = bundlePath.replacingOccurrences(of: "'", with: "'\\''")
        let task = Process()
        task.executableURL = URL(fileURLWithPath: "/bin/sh")
        task.arguments = ["-c", "sleep 0.4; /usr/bin/open -n '\(escaped)' --args --show-overview"]
        try? task.run()
        NSApp.terminate(nil)
    }
}

@MainActor struct AppLanguageSetting: View {
    @State private var selected = AppLanguage.current()
    @State private var initial = AppLanguage.current()

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Picker("Application language", selection: $selected) {
                ForEach(AppLanguage.allCases) { language in
                    Text(language.nativeName).tag(language)
                }
            }
            .onChange(of: selected) { newValue in
                newValue.apply()
            }
            if selected != initial {
                HStack(spacing: 8) {
                    Text("Restart PulseDeck to apply language changes.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Spacer()
                    Button("Relaunch Now") {
                        AppLanguage.relaunch()
                    }
                    .controlSize(.small)
                }
            }
        }
        .onAppear {
            selected = AppLanguage.current()
        }
    }
}
