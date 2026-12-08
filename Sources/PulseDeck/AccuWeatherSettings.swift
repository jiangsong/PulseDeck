import AppKit
import SwiftUI

struct AccuWeatherSettings: View {
    private var panelSource = WeatherPanelSourcePreference()
    @AppStorage(AccuWeather.menuEnabledKey) private var menuEnabled = false
    @AppStorage(WeatherProvider.defaultsKey) private var weatherProvider = WeatherProvider.automatic
    @State private var key = ""
    @State private var message: String?

    var body: some View {
        DisclosureGroup("AccuWeather") {
            VStack(alignment: .leading, spacing: 8) {
                Toggle("Override the Weather panel source with AccuWeather", isOn: panelSource.enabled(for: .accuWeather))
                Toggle("Override the menu bar source with AccuWeather", isOn: $menuEnabled)
                SecureField("AccuWeather API key", text: $key)
                HStack {
                    Button("Save to Keychain", action: save)
                        .disabled(key.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    Button("Remove saved credentials", action: remove)
                }
                if let message {
                    Text(message).foregroundStyle(.secondary)
                }
            }
            .padding(.top, 6)
        }
    }

    private func save() {
        do {
            try AccuWeather.saveKey(key)
            key = ""
            message = String(localized: "AccuWeather API key saved. Refresh the Weather panel to use it.")
        } catch {
            message = error.localizedDescription
        }
    }

    private func remove() {
        do {
            try AccuWeather.removeKey()
            if panelSource.selection == .accuWeather { panelSource.selection = .shared }
            if weatherProvider == .accuWeather { weatherProvider = .openMeteo }
            menuEnabled = false
            key = ""
            message = String(localized: "AccuWeather API key removed.")
        } catch {
            message = error.localizedDescription
        }
    }
}

struct AccuWeatherAttribution: View {
    static let logo = AccuWeather.logoURL.flatMap(NSImage.init(contentsOf:))

    var inMenuBar = false

    var body: some View {
        Link(destination: AccuWeather.attributionURL) {
            if let logo = Self.logo {
                Image(nsImage: logo).resizable().scaledToFit().frame(width: 110)
                    .padding(.horizontal, 8)
                    .padding(.vertical, inMenuBar ? 2 : 8)
                    .background(Color.black, in: RoundedRectangle(cornerRadius: 5))
            } else {
                Text("AccuWeather")
            }
        }
        .accessibilityLabel("AccuWeather")
    }
}
