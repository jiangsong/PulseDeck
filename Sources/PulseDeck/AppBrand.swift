import Foundation

enum AppBrand {
    static let displayName = "PulseDeck"
    static let alertsDisplayName = "PulseDeck Alerts"
    static let bundleFileName = "PulseDeck.app"
    static let legacyBundleFileName = "PulseDeck.app"
    static let symbol = "square.grid.2x2.fill"
    static let primaryURLScheme = "pulsedeck"
    static let supportedURLSchemes: Set<String> = ["pulsedeck"]

    static func supports(urlScheme: String?) -> Bool {
        guard let scheme = urlScheme?.lowercased() else { return false }
        return supportedURLSchemes.contains(scheme)
    }
}
