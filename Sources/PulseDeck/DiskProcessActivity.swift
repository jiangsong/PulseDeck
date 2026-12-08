import SwiftUI

enum DiskProcessOrder: String, CaseIterable {
    static let defaultsKey = "PulseDeck.Storage.diskProcessOrder"

    case automatic = "Automatic"
    case read = "Disk Read"
    case write = "Disk Write"
    case total = "Disk I/O"

    var processSort: ProcessSort {
        switch self {
        case .automatic: return .diskAutomatic
        case .total: return .disk
        case .read: return .diskRead
        case .write: return .diskWrite
        }
    }
}

struct DiskProcessOrderPicker: View {
    let title: LocalizedStringKey
    @AppStorage(DiskProcessOrder.defaultsKey) private var order = DiskProcessOrder.automatic

    var body: some View {
        Picker(title, selection: $order) {
            ForEach(DiskProcessOrder.allCases, id: \.self) { order in
                Text(LocalizedStringKey(order.rawValue)).tag(order)
            }
        }
    }
}

struct DiskProcessActivity: View {
    static let groupingKey = "PulseDeck.Storage.diskProcessGrouping"

    let processes: [ProcessRow]
    let limit: Int
    let openRanking: ((ProcessGrouping, ProcessSort) -> Void)?
    @AppStorage(DiskProcessActivity.groupingKey) private var grouping = ProcessGrouping.applications
    @AppStorage(DiskProcessOrder.defaultsKey) private var order = DiskProcessOrder.automatic

    var body: some View {
        let sort = order.processSort
        let ranked = Self.ranked(processes, grouping: grouping, sort: sort)
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("Disk activity by app or process").font(.headline)
                Spacer()
                if let openRanking {
                    Button("Open process ranking") { openRanking(grouping, sort) }
                }
            }
            HStack {
                Picker("Group disk activity by", selection: $grouping) {
                    ForEach(ProcessGrouping.allCases, id: \.self) { Text(LocalizedStringKey($0.rawValue)).tag($0) }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                DiskProcessOrderPicker(title: "Rank by").fixedSize()
            }
            Text("Process totals across all disks")
                .font(.caption)
                .foregroundStyle(.secondary)
            if ranked.isEmpty {
                Text(Self.hasCounters(processes) ? "No process disk activity in this sample"
                                             : "Process disk counters unavailable")
                    .foregroundStyle(.secondary)
            } else {
                Grid(alignment: .leading, horizontalSpacing: 12, verticalSpacing: 5) {
                    GridRow {
                        Text(grouping == .applications ? "App or process" : "Process")
                            .frame(maxWidth: .infinity, alignment: .leading)
                        Text("Read").gridColumnAlignment(.trailing)
                        Text("Write").gridColumnAlignment(.trailing)
                    }
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                    ForEach(ranked.prefix(limit)) { row in
                        GridRow {
                            HStack(spacing: 6) {
                                ProcessRankingIcon(application: row.application ?? row.total.application)
                                ProcessRankingName(name: row.total.name, help: row.total.name,
                                                   pausedCount: row.pausedCount, memberCount: row.members.count,
                                                   isGrouped: row.application != nil,
                                                   unresponsiveCount: row.unresponsiveCount)
                                if grouping == .processes {
                                    Text(String(row.total.id))
                                        .font(.caption.monospacedDigit())
                                        .foregroundStyle(.secondary)
                                        .accessibilityLabel("PID \(row.total.id)")
                                }
                            }
                            .frame(maxWidth: .infinity, alignment: .leading)
                            reading(row, \.read)
                            reading(row, \.write)
                        }
                    }
                }
                if ranked.prefix(limit).contains(where: { Self.isPartial($0, sort: .disk) }) {
                    Text("* Some processes in this app did not report a rate.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
        }
    }

    private func reading(_ row: RankedProcess, _ direction: KeyPath<ProcessRow, Double?>) -> some View {
        let label = rateLabel(row.total[keyPath: direction])
        let partial = Self.isPartial(row, direction)
        return Text(label + (partial ? "*" : ""))
            .monospacedDigit()
            .accessibilityLabel(partial ? Text("\(label), partial total") : Text(label))
    }

    static func ranked(_ processes: [ProcessRow], grouping: ProcessGrouping, sort: ProcessSort) -> [RankedProcess] {
        RankedProcess.rows(processes, groupApplications: grouping == .applications)
            .filter { ($0.total.read ?? 0) > 0 || ($0.total.write ?? 0) > 0 }
            .sorted { sort.precedes($0.total, $1.total) }
    }

    static func hasCounters(_ processes: [ProcessRow]) -> Bool {
        processes.contains { $0.read != nil || $0.write != nil }
    }

    static func isPartial(_ row: RankedProcess, _ direction: KeyPath<ProcessRow, Double?>) -> Bool {
        row.total[keyPath: direction] != nil && row.members.contains { $0[keyPath: direction] == nil }
    }

    static func isPartial(_ row: RankedProcess, sort: ProcessSort) -> Bool {
        switch sort {
        case .disk, .diskAutomatic: return isPartial(row, \.read) || isPartial(row, \.write)
        case .diskRead: return isPartial(row, \.read)
        case .diskWrite: return isPartial(row, \.write)
        default: return false
        }
    }
}
