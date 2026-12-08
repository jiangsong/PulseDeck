import Foundation

enum NetworkBandwidthLayout: String, CaseIterable {
    static let defaultsKey = "PulseDeck.Panel.Network.bandwidthLayout"

    case centered = "Centered"
    case opposed = "Opposed"
    case stacked = "Stacked"

    struct Band {
        let baseline: Double
        let span: Double

        func position(rate: Double, maximum: Double) -> Double {
            baseline + span * pow(min(rate / maximum, 1), 0.75)
        }
    }

    func band(for direction: TransferHistoryMetric.Network) -> Band {
        switch (self, direction) {
        case (.centered, .receive): Band(baseline: 1, span: -1)
        case (.centered, .send): Band(baseline: 1, span: 1)
        case (.opposed, .receive), (.stacked, .receive): Band(baseline: 0, span: 1)
        case (.opposed, .send): Band(baseline: 2, span: -1)
        case (.stacked, .send): Band(baseline: 1, span: 1)
        }
    }

    static func scale(for history: HistoryHoverSeries) -> Double? {
        let peak = max(history.marks.lazy.map(\.value).max() ?? 0, history.archivedPeaks.lazy.map(\.value).max() ?? 0)
        guard !history.marks.isEmpty || !history.archivedPeaks.isEmpty else { return nil }
        return max(1024, peak)
    }
}
