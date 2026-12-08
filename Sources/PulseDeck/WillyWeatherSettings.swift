import AppKit
import SwiftUI

struct WillyWeatherSettings: View {
    private var panelSource = WeatherPanelSourcePreference()
    @AppStorage(WeatherProvider.defaultsKey) private var weatherProvider = WeatherProvider.automatic
    @State private var key = ""
    @State private var message: String?

    var body: some View {
        DisclosureGroup("WillyWeather (Australia)") {
            VStack(alignment: .leading, spacing: 8) {
                Toggle("Use WillyWeather in the Weather panel", isOn: panelSource.enabled(for: .willyWeather))
                    .disabled(!WillyWeatherAttribution.isAvailable && panelSource.selection != .willyWeather)
                if WillyWeatherAttribution.isAvailable {
                    SecureField("WillyWeather API key", text: $key)
                    HStack {
                        Button("Save to Keychain", action: save)
                            .disabled(key.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                        Button("Remove saved credentials", action: remove)
                    }
                } else {
                    Text("This installation needs the WillyWeather and Bureau of Meteorology attribution images.")
                        .foregroundStyle(.secondary)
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
            try WillyWeather.saveKey(key)
            key = ""
            message = String(localized: "WillyWeather API key saved.")
        } catch {
            message = error.localizedDescription
        }
    }

    private func remove() {
        do {
            try WillyWeather.removeKey()
            if panelSource.selection == .willyWeather { panelSource.selection = .shared }
            if weatherProvider == .willyWeather { weatherProvider = .automatic }
            key = ""
            message = String(localized: "WillyWeather API key removed.")
        } catch {
            message = error.localizedDescription
        }
    }
}

struct WillyWeatherAttribution: View {
    private static let willyWeather = image("WillyWeather")
    private static let bureau = image("BureauOfMeteorology")
    private static let willyWeatherURL = URL(string: "https://www.willyweather.com.au/info/api.html")!
    var inMenuBar = false

    static var isAvailable: Bool { WillyWeather.hasAttribution }

    private static func image(_ name: String) -> NSImage? {
        WillyWeather.attributionAsset(name).flatMap(NSImage.init(contentsOf:))
    }

    var body: some View {
        if let willyWeather = Self.willyWeather, let bureau = Self.bureau {
            if inMenuBar {
                HStack(spacing: 4) {
                    willyWeatherMark(willyWeather)
                    bureauMark(bureau)
                }
            } else {
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 0) {
                        willyWeatherMark(willyWeather)
                        bureauMark(bureau)
                    }
                    VStack(alignment: .leading, spacing: 0) {
                        willyWeatherMark(willyWeather)
                        bureauMark(bureau)
                    }
                }
            }
        }
    }

    private func willyWeatherMark(_ image: NSImage) -> some View {
        Link(destination: Self.willyWeatherURL) {
            HStack {
                Image(nsImage: image).resizable().scaledToFit()
                    .frame(width: inMenuBar ? 32 : 65, height: inMenuBar ? 14 : 20)
                Text("WillyWeather")
                    .font(inMenuBar ? .caption : .body)
            }
            .padding(inMenuBar ? 2 : 6)
            .background(.black, in: RoundedRectangle(cornerRadius: 5))
            .foregroundStyle(.white)
        }
        .accessibilityLabel("WillyWeather")
    }

    private func bureauMark(_ image: NSImage) -> some View {
        Link(destination: WillyWeather.bureauURL) {
            Image(nsImage: image).resizable().scaledToFit()
                .frame(width: inMenuBar ? 75 : 125, height: inMenuBar ? 16 : 24)
                .padding(inMenuBar ? 2 : 18)
                .background(.white)
        }
        .accessibilityLabel("Bureau of Meteorology")
    }
}
