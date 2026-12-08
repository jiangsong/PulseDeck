import Foundation
import SwiftUI
import Telemetry

enum NetworkSamplingMethod: String, CaseIterable {
    case routingTable = "Routing table"
    case interfaceMIB = "Per-interface counters"
    case packets = "Packet metadata (PKTAP)"

    static let defaultsKey = "PulseDeck.Network.samplingMethod"
    static let defaultMethod: Self = .interfaceMIB

    init(defaults: UserDefaults) {
        self = defaults.string(forKey: Self.defaultsKey).flatMap(Self.init(rawValue:)) ?? Self.defaultMethod
    }
}

struct NetworkThroughput: Codable {
    var receive: Double?
    var send: Double?

    var hasReading: Bool { receive != nil || send != nil }
}

enum NetworkMenuSource {
    static let defaultsKey = "PulseDeck.MenuBar.Network.activitySource"
    static let primary = "@primary"

    static func resolved(_ source: String, routes: [NetworkDefaultRoute]) -> String? {
        guard source == primary else { return source }
        return routes.first { $0.family == .ipv4 }?.interface
            ?? routes.first { $0.family == .ipv6 }?.interface
    }
}

struct NetworkInterface: Codable, Identifiable {
    var id: String { name }
    let name: String
    let isUp: Bool
    let throughput: NetworkThroughput
    var intervalBytes: NetworkByteCounts? = nil
    var countsTowardTotal: Bool? = nil
}

struct NetworkByteCounts: Codable, Equatable {
    var receive: UInt64?
    var send: UInt64?

    mutating func add(_ interval: Self) {
        if let bytes = interval.receive { receive = Self.sum(receive ?? 0, bytes) }
        if let bytes = interval.send { send = Self.sum(send ?? 0, bytes) }
    }

    private static func sum(_ total: UInt64, _ bytes: UInt64) -> UInt64 {
        let (value, overflow) = total.addingReportingOverflow(bytes)
        return overflow ? .max : value
    }
}

struct NetworkUsage: Codable, Equatable {
    static let defaultsKey = "PulseDeck.Network.usage"

    struct Total: Codable, Equatable {
        var bytes = NetworkByteCounts()
        let since: Date
    }

    private var totals: [String: Total] = [:]

    subscript(interface: String) -> Total? { totals[interface] }
    var interfaceNames: Set<String> { Set(totals.keys.filter { !$0.isEmpty }) }

    mutating func record(_ interfaces: [NetworkInterface], at date: Date) {
        for interface in interfaces {
            guard let delta = interface.intervalBytes else { continue }
            add(delta, to: interface.name, at: date)
            if interface.countsTowardTotal == true { add(delta, to: "", at: date) }
        }
    }

    mutating func reset(_ interface: String, at date: Date) {
        totals[interface] = Total(bytes: NetworkByteCounts(receive: 0, send: 0), since: date)
    }

    private mutating func add(_ delta: NetworkByteCounts, to scope: String, at date: Date) {
        var total = totals[scope] ?? Total(since: date)
        total.bytes.add(delta)
        totals[scope] = total
    }
}

struct InterfaceTrafficSampler {
    struct Counters: Codable, Sendable {
        let index: UInt16
        let isUp: Bool
        let countsTowardTotal: Bool
        let receivedBytes: UInt64
        let sentBytes: UInt64
    }

    private var previous: [String: Counters] = [:]
    private var previousMethod: NetworkSamplingMethod?
    private var previousPackets: PacketCounterSnapshot?

    mutating func sample(seconds: Double?, method: NetworkSamplingMethod = .defaultMethod,
                         packets: PacketCounterSnapshot? = nil) -> (total: NetworkThroughput, interfaces: [NetworkInterface]) {
        if method == .packets, let packets { return samplePackets(packets) }
        previousPackets = nil
        let source = method == .packets ? NetworkSamplingMethod.defaultMethod : method
        return sample(counters: Self.readInterfaces(source), seconds: seconds, method: source)
    }

    static func readInterfaces(_ method: NetworkSamplingMethod) -> [String: Counters] {
        let read = method == .routingTable ? pd_network_interfaces : pd_network_interfaces_mib
        var entries = [PDNetworkInterface](repeating: PDNetworkInterface(), count: 64)
        var count = read(&entries, entries.count)
        if count > entries.count {
            entries = [PDNetworkInterface](repeating: PDNetworkInterface(), count: count)
            count = read(&entries, entries.count)
        }
        var counters: [String: Counters] = [:]
        for entry in entries.prefix(count) {
            var name = entry.name
            let decoded = withUnsafeBytes(of: &name) {
                String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self)
            }
            counters[decoded] = Counters(index: entry.index, isUp: entry.isUp != 0,
                                         countsTowardTotal: entry.countsTowardTotal != 0,
                                         receivedBytes: entry.receivedBytes, sentBytes: entry.sentBytes)
        }
        return counters
    }

    private mutating func samplePackets(_ current: PacketCounterSnapshot) -> (total: NetworkThroughput, interfaces: [NetworkInterface]) {
        var elapsed: Double?
        if let old = previousPackets, old.session == current.session {
            guard current.uptime > old.uptime else {
                return sample(counters: old.interfaces, seconds: nil, method: .packets)
            }
            elapsed = current.uptime - old.uptime
        } else {
            previous.removeAll()
        }
        previousPackets = current
        return sample(counters: current.interfaces, seconds: elapsed, method: .packets)
    }

    mutating func sample(counters: [String: Counters], seconds: Double?, method: NetworkSamplingMethod = .defaultMethod) -> (total: NetworkThroughput, interfaces: [NetworkInterface]) {
        if previousMethod != method {
            previous.removeAll()
            previousMethod = method
        }
        var total = NetworkThroughput()
        let interfaces = counters.map { name, current in
            var throughput = NetworkThroughput()
            var intervalBytes: NetworkByteCounts?
            if let old = previous[name], old.index == current.index, old.isUp, current.isUp, let seconds, seconds > 0 {
                let received = trafficDelta(current.receivedBytes, old.receivedBytes)
                let sent = trafficDelta(current.sentBytes, old.sentBytes)
                throughput.receive = received.map { Double($0) / seconds }
                throughput.send = sent.map { Double($0) / seconds }
                if received != nil || sent != nil {
                    intervalBytes = NetworkByteCounts(receive: received, send: sent)
                }
            }
            if current.countsTowardTotal {
                if let receive = throughput.receive { total.receive = (total.receive ?? 0) + receive }
                if let send = throughput.send { total.send = (total.send ?? 0) + send }
            }
            return NetworkInterface(name: name, isUp: current.isUp, throughput: throughput,
                                    intervalBytes: intervalBytes, countsTowardTotal: current.countsTowardTotal)
        }
        previous = counters
        return (total, interfaces.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending })
    }
}

private func trafficRate(_ current: UInt64, _ previous: UInt64, _ elapsed: TimeInterval) -> Double? {
    guard elapsed > 0 else { return nil }
    return trafficDelta(current, previous).map { Double($0) / elapsed }
}

private func trafficDelta(_ current: UInt64, _ previous: UInt64) -> UInt64? {
    current >= previous ? current - previous : nil
}

struct ProcessTraffic: Identifiable {
    var id: String { "\(name).\(pid)" }
    let pid: Int32
    let started: UInt64
    let name: String
    let down: Double?
    let up: Double?
    var wallStarted: UInt64? = nil

    var startTime: ProcessStart { ProcessStart(native: started, wall: wallStarted) }
}

enum NetworkTrafficOrder: String, CaseIterable {
    static let defaultsKey = "PulseDeck.Network.trafficOrder"

    case automatic, download, upload, total

    var title: LocalizedStringKey {
        switch self {
        case .automatic: "Automatic"
        case .total: "Total rate"
        case .download: "Download rate"
        case .upload: "Upload rate"
        }
    }

    func rate(for traffic: RankedTraffic) -> Double {
        switch self {
        case .automatic: max(traffic.down ?? 0, traffic.up ?? 0)
        case .total: (traffic.down ?? 0) + (traffic.up ?? 0)
        case .download: traffic.down ?? 0
        case .upload: traffic.up ?? 0
        }
    }
}

struct NetworkTrafficOrderPicker: View {
    let title: LocalizedStringKey
    @AppStorage(NetworkTrafficOrder.defaultsKey) private var order = NetworkTrafficOrder.automatic

    var body: some View {
        Picker(title, selection: $order) {
            ForEach(NetworkTrafficOrder.allCases, id: \.self) { order in
                Text(order.title).tag(order)
            }
        }
    }
}

struct NetworkProcessRanking: View {
    static let groupingKey = "PulseDeck.Network.processGrouping"

    let traffic: [ProcessTraffic]?
    let processes: [ProcessRow]
    let limit: Int
    let rateFormat: NetworkPanelRateFormat

    @AppStorage(NetworkProcessRanking.groupingKey) private var grouping = ProcessGrouping.applications
    @AppStorage(NetworkTrafficOrder.defaultsKey) private var order = NetworkTrafficOrder.automatic

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Bandwidth ranking").font(.headline)
            Picker("Group network traffic", selection: $grouping) {
                ForEach(ProcessGrouping.allCases, id: \.self) { Text(LocalizedStringKey($0.rawValue)).tag($0) }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            NetworkTrafficOrderPicker(title: "Bandwidth sort order")
            if let traffic {
                let ranked = RankedTraffic.rows(traffic, processes: processes, grouping: grouping,
                                                order: order)
                if ranked.isEmpty {
                    Text("No process traffic in the current interval").foregroundStyle(.secondary)
                }
                ForEach(ranked.prefix(limit)) { row in
                    let name = row.pid.map { "\(row.name) · \($0)" } ?? row.name
                    HStack(spacing: 6) {
                        ProcessRankingIcon(application: row.iconApplication)
                        ProcessRankingName(name: name, help: name, pausedCount: row.pausedCount,
                                           memberCount: row.memberCount, isGrouped: row.pid == nil,
                                           unresponsiveCount: row.unresponsiveCount)
                        Spacer()
                        Text(rateFormat.label(row.down) + " ↓  " + rateFormat.label(row.up) + " ↑")
                            .monospacedDigit().foregroundStyle(.secondary)
                    }
                }
            } else {
                Text("Waiting for a bandwidth sample").foregroundStyle(.secondary)
            }
        }
    }
}

struct RankedTraffic: Identifiable {
    let id: String
    let name: String
    let pid: Int32?
    let down: Double?
    let up: Double?
    let iconApplication: ProcessApplication?
    let pausedCount: Int
    let unresponsiveCount: Int
    let memberCount: Int

    static func rows(_ traffic: [ProcessTraffic], processes: [ProcessRow], grouping: ProcessGrouping,
                     order: NetworkTrafficOrder = .automatic) -> [Self] {
        let byPID = Dictionary(uniqueKeysWithValues: processes.map { ($0.id, $0) })
        var summaries: [String: Self] = [:]
        for process in traffic {
            let row = byPID[process.pid]
            let matched = row.flatMap { $0.startTime.matches(process.startTime) ? $0 : nil }
            let matchedApplication = matched?.containingApplication(in: byPID)
            let application = grouping == .applications ? matchedApplication : nil
            let id = application.map { "app:" + $0.path } ?? "process:" + process.id
            let previous = summaries[id]
            summaries[id] = Self(id: id, name: application?.name ?? process.name,
                                 pid: application == nil ? process.pid : nil,
                                 down: sum(previous?.down, process.down), up: sum(previous?.up, process.up),
                                 iconApplication: matchedApplication,
                                 pausedCount: (previous?.pausedCount ?? 0) + (matched?.isStopped == true ? 1 : 0),
                                 unresponsiveCount: (previous?.unresponsiveCount ?? 0) + (matched?.unresponsive == true ? 1 : 0),
                                 memberCount: (previous?.memberCount ?? 0) + 1)
        }
        return summaries.values.sorted {
            let left = order.rate(for: $0)
            let right = order.rate(for: $1)
            return left == right ? $0.id < $1.id : left > right
        }
    }

    private static func sum(_ first: Double?, _ next: Double?) -> Double? {
        guard let next else { return first }
        return (first ?? 0) + next
    }
}

struct NettopTrafficSampler {
    private struct Counters {
        let start: ProcessStart
        let received: UInt64
        let sent: UInt64
    }

    private var previous: [String: Counters] = [:]
    private var lastSample: TimeInterval?

    mutating func sample(_ data: Data?, at time: TimeInterval, processStart: (Int32) -> ProcessStart) -> [ProcessTraffic]? {
        guard let data else {
            previous = [:]
            lastSample = nil
            return nil
        }
        let elapsed = lastSample.map { time - $0 } ?? 0
        lastSample = time

        var current: [String: Counters] = [:]
        var results: [ProcessTraffic] = []
        for line in String(decoding: data, as: UTF8.self).split(whereSeparator: \.isNewline) {
            var columns = line.split(separator: ",", omittingEmptySubsequences: false)
            if columns.last == "" { columns.removeLast() }
            guard columns.count >= 3, let received = UInt64(columns[columns.count - 2]),
                  let sent = UInt64(columns[columns.count - 1]) else { continue }
            var label = columns.dropLast(2).joined(separator: ",")
            if label.hasPrefix("\""), label.hasSuffix("\"") {
                label = label.dropFirst().dropLast().replacingOccurrences(of: "\"\"", with: "\"")
            }
            guard let dot = label.lastIndex(of: "."), let pid = Int32(label[label.index(after: dot)...]),
                  pid > 0, current[label] == nil else { continue }
            let name = String(label[..<dot])
            let start = processStart(pid)
            current[label] = Counters(start: start, received: received, sent: sent)
            guard elapsed > 0, let old = previous[label], old.start.matches(start) else { continue }
            let down = trafficRate(received, old.received, elapsed)
            let up = trafficRate(sent, old.sent, elapsed)
            guard (down ?? 0) > 0 || (up ?? 0) > 0 else { continue }
            results.append(ProcessTraffic(pid: pid, started: start.native ?? 0, name: name,
                                          down: down, up: up, wallStarted: start.wall))
        }
        previous = current
        return elapsed > 0 ? results : nil
    }
}
