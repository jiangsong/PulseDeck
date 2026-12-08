#if PULSEDECK_SPARKLE
import Sparkle
import SwiftUI

@MainActor final class SparkleReleaseUpdates: ObservableObject {
    static let shared = SparkleReleaseUpdates()

    private let controller: SPUStandardUpdaterController
    var updater: SPUUpdater { controller.updater }

    @Published private(set) var canCheck = false
    @Published private(set) var automaticChecks = false
    @Published private(set) var automaticInstallation = false
    @Published private(set) var allowsAutomaticInstallation = false
    private var observations: [NSKeyValueObservation] = []

    private init() {
        controller = SPUStandardUpdaterController(startingUpdater: true, updaterDelegate: nil, userDriverDelegate: nil)
        refresh()
        observations = [
            observe(\.canCheckForUpdates),
            observe(\.automaticallyChecksForUpdates),
            observe(\.automaticallyDownloadsUpdates),
            observe(\.allowsAutomaticUpdates)
        ]
    }

    private func observe<Value>(_ keyPath: KeyPath<SPUUpdater, Value>) -> NSKeyValueObservation {
        updater.observe(keyPath, options: [.new]) { [weak self] _, _ in
            Task { @MainActor in self?.refresh() }
        }
    }

    private func refresh() {
        canCheck = updater.canCheckForUpdates
        automaticChecks = updater.automaticallyChecksForUpdates
        automaticInstallation = updater.automaticallyDownloadsUpdates
        allowsAutomaticInstallation = updater.allowsAutomaticUpdates
    }

    func setAutomaticChecks(_ enabled: Bool) {
        updater.automaticallyChecksForUpdates = enabled
        refresh()
    }

    func setAutomaticInstallation(_ enabled: Bool) {
        updater.automaticallyDownloadsUpdates = enabled
        refresh()
    }
}

struct SparkleReleaseUpdateSetting: View {
    @ObservedObject var updates = SparkleReleaseUpdates.shared

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Button("Check for Updates") { updates.updater.checkForUpdates() }
                .disabled(!updates.canCheck)
            Toggle("Automatically check for updates", isOn: Binding(
                get: { updates.automaticChecks }, set: updates.setAutomaticChecks
            ))
            Toggle("Automatically install updates", isOn: Binding(
                get: { updates.automaticInstallation }, set: updates.setAutomaticInstallation
            ))
            .disabled(!updates.allowsAutomaticInstallation)
        }
    }
}
#endif
