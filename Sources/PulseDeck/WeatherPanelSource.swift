import SwiftUI

enum WeatherPanelSource: String, CaseIterable, Identifiable {
    case shared, accuWeather, willyWeather

    static let defaultsKey = "PulseDeck.Weather.panelSource"

    var id: Self { self }

    var label: LocalizedStringKey {
        switch self {
        case .shared: "Use shared weather provider"
        case .accuWeather: "AccuWeather"
        case .willyWeather: "WillyWeather (Australia)"
        }
    }

    static func resolve(_ raw: String?, legacyAccuWeather: Bool) -> Self {
        raw.flatMap(Self.init(rawValue:)) ?? (legacyAccuWeather ? .accuWeather : .shared)
    }
}

struct WeatherPanelSourcePreference: DynamicProperty {
    @AppStorage(WeatherPanelSource.defaultsKey) private var raw: String?
    @AppStorage(AccuWeather.panelEnabledKey) private var legacyAccuWeather = false

    var selection: WeatherPanelSource {
        get { WeatherPanelSource.resolve(raw, legacyAccuWeather: legacyAccuWeather) }
        nonmutating set {
            raw = newValue.rawValue
            legacyAccuWeather = newValue == .accuWeather
        }
    }

    var binding: Binding<WeatherPanelSource> {
        Binding(get: { selection }, set: { selection = $0 })
    }

    func enabled(for source: WeatherPanelSource) -> Binding<Bool> {
        Binding(get: { selection == source }, set: { enabled in
            if enabled { selection = source }
            else if selection == source { selection = .shared }
        })
    }
}
