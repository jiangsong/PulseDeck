import Foundation

enum NetworkPanelRateFormat: String, CaseIterable {
    static let defaultsKey = "PulseDeck.Panel.Network.rateFormat"

    case adaptiveBytes = "KB/s, MB/s"
    case megabytes = "MB/s"
    case adaptiveBits = "Kb/s, Mb/s"
    case megabits = "Mb/s"

    var withOptionHeld: Self {
        switch self {
        case .adaptiveBytes: .adaptiveBits
        case .adaptiveBits: .adaptiveBytes
        case .megabytes, .megabits: .megabits
        }
    }

    func label(_ bytesPerSecond: Double?) -> String {
        guard let bytesPerSecond, bytesPerSecond.isFinite, bytesPerSecond >= 0 else { return "—" }
        let usesBits = self == .adaptiveBits || self == .megabits
        let rate = usesBits ? bytesPerSecond * 8 : bytesPerSecond
        guard rate.isFinite else { return "—" }

        let scale: Double
        let prefix: String
        let decimals: Int
        if rate >= 1_000_000_000 {
            (scale, prefix, decimals) = (1_073_741_824, "G", 1)
        } else if self == .megabytes || self == .megabits || rate >= 1_000_000 {
            (scale, prefix, decimals) = (1_048_576, "M", rate < 100 * 1_048_576 ? 1 : 0)
        } else {
            (scale, prefix, decimals) = (1_024, "K", 0)
        }
        let number = (rate / scale).formatted(.number.precision(.fractionLength(decimals)))
        return number + " " + prefix + (usesBits ? "b/s" : "B/s")
    }
}
