import SwiftUI

enum ProcessPowerRankingLimit: Int, CaseIterable {
    static let preferenceKey = "PulseDeck.Power.cpuPowerRankingLimit"

    case three = 3, five = 5, eight = 8, ten = 10, fifteen = 15
}

struct ProcessPowerSection: View {
    enum Metric { case energyImpact, watts }

    let apps: [RankedProcess]
    let metric: Metric
    var wattsLimit: ProcessPowerRankingLimit = .five

    var body: some View {
        switch metric {
        case .energyImpact:
            ranking(apps, title: "Energy impact by app", sort: .energyImpact, value: \.energyImpact,
                    unavailable: "Per-process energy impact is unavailable",
                    caption: "Relative score based on CPU activity and package idle wakeups",
                    limit: 6, format: processEnergyImpactLabel)
        case .watts:
            ranking(apps, title: "CPU power by app", sort: .cpuPower, value: \.cpuPowerWatts,
                    unavailable: "Per-process CPU power is unavailable",
                    caption: "Average over the latest sample interval", limit: wattsLimit.rawValue,
                    format: processPowerLabel)
        }
    }

    private func ranking(
        _ apps: [RankedProcess], title: LocalizedStringKey, sort: ProcessSort,
        value: KeyPath<ProcessRow, Double?>, unavailable: LocalizedStringKey,
        caption: LocalizedStringKey, limit: Int, format: @escaping (Double?) -> String
    ) -> some View {
        let leaders = apps.filter { ($0.total[keyPath: value] ?? 0) > 0 }
            .sorted { sort.precedes($0.total, $1.total) }
        return VStack(alignment: .leading, spacing: 5) {
            Text(title).font(.headline)
            if leaders.isEmpty {
                let hasReadings = apps.contains { $0.total[keyPath: value] != nil }
                Text(hasReadings ? "No activity recorded in this interval" : unavailable).foregroundStyle(.secondary)
            } else {
                ForEach(leaders.prefix(limit)) { row in
                    HStack {
                        Text(row.total.name).lineLimit(1)
                        Spacer()
                        Text(format(row.total[keyPath: value])).monospacedDigit()
                    }
                }
                Text(caption).font(.caption).foregroundStyle(.secondary)
            }
        }
    }
}

func processEnergyImpactLabel(_ value: Double?) -> String {
    value?.formatted(.number.precision(.fractionLength(0...2))) ?? "—"
}

func processPowerLabel(_ watts: Double?) -> String {
    guard let watts else { return "—" }
    if watts < 1 {
        return (watts * 1_000).formatted(.number.precision(.fractionLength(0...1))) + " mW"
    }
    return watts.formatted(.number.precision(.fractionLength(0...2))) + " W"
}
