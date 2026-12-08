import Foundation

struct ProcessApplication: Codable, Hashable {
    let path: String
    let name: String

    static func isSafariWebAppLauncher(_ executable: String) -> Bool {
        let suffix = "/System/Library/CoreServices/Web App.app/Contents/MacOS/Web App"
        return executable == suffix || executable == "/System/Cryptexes/App" + suffix
            || executable == "/System/Volumes/Preboot/Cryptexes/App" + suffix
    }

    init?(safariWebAppBundlePath: String) {
        let url = URL(fileURLWithPath: safariWebAppBundlePath, isDirectory: true).standardizedFileURL
        guard url.pathExtension.lowercased() == "app", let bundle = Bundle(url: url),
              bundle.bundleIdentifier?.hasPrefix("com.apple.Safari.WebApp.") == true else { return nil }
        path = url.path
        name = Self.displayName(in: bundle) ?? url.deletingPathExtension().lastPathComponent
    }

    init?(executable: String) {
        let components = URL(fileURLWithPath: executable).pathComponents
        guard let outermost = components.dropLast().firstIndex(where: {
            $0.lowercased().hasSuffix(".app")
        }) else { return nil }

        path = NSString.path(withComponents: Array(components[...outermost]))
        let url = URL(fileURLWithPath: path, isDirectory: true)
        // iPad apps run from an inner bundle. Keep the installed wrapper path as the group identity.
        let payload = components.dropLast().dropFirst(outermost + 1).prefix(2)
        let wrappedBundle = payload.count == 2 && payload.first == "Wrapper"
            && payload.last?.lowercased().hasSuffix(".app") == true
            ? Bundle(path: NSString.path(withComponents: Array(components.prefix(outermost + 3))))
            : nil
        name = wrappedBundle.flatMap(Self.displayName(in:))
            ?? Bundle(url: url).flatMap(Self.displayName(in:))
            ?? url.deletingPathExtension().lastPathComponent
    }

    private static func displayName(in bundle: Bundle) -> String? {
        bundle.object(forInfoDictionaryKey: "CFBundleDisplayName") as? String
            ?? bundle.object(forInfoDictionaryKey: "CFBundleName") as? String
    }
}

struct ProcessStart {
    let native: UInt64?
    let wall: UInt64?

    var isKnown: Bool { (native ?? 0) > 0 || (wall ?? 0) > 0 }

    func matches(_ other: Self) -> Bool {
        guard let (start, otherStart) = comparableStarts(with: other) else { return false }
        return start == otherStart
    }

    func isNoLater(than other: Self) -> Bool {
        guard let (start, otherStart) = comparableStarts(with: other) else { return false }
        return start <= otherStart
    }

    private func comparableStarts(with other: Self) -> (UInt64, UInt64)? {
        if let native, native > 0, let otherStart = other.native, otherStart > 0 {
            return (native, otherStart)
        }
        if let wall, wall > 0, let otherStart = other.wall, otherStart > 0 {
            return (wall, otherStart)
        }
        return nil
    }
}

struct ProcessRow: Identifiable, Codable {
    let id: Int32
    let name: String
    let cpu: Double?
    let memory: UInt64?
    let read: Double?
    let write: Double?
    let wakeups: Double?
    var parentID: Int32? = nil
    var started: UInt64? = nil
    var application: ProcessApplication? = nil
    var cpuPowerWatts: Double? = nil
    var energyImpact: Double? = nil
    var isStopped: Bool? = nil
    var isUnresponsive: Bool? = nil
    var responsibleID: Int32? = nil
    var wallStarted: UInt64? = nil

    var unresponsive: Bool { isStopped != true && isUnresponsive == true }
    var startTime: ProcessStart { ProcessStart(native: started, wall: wallStarted) }
    var hasStartTime: Bool { startTime.isKnown }

    func isSameProcess(as other: Self) -> Bool {
        id == other.id && startTime.matches(other.startTime)
    }

    func matches(_ query: String) -> Bool {
        query.isEmpty || name.localizedCaseInsensitiveContains(query) || String(id) == query
    }
}

struct RankedProcess: Identifiable {
    let id: String
    let application: ProcessApplication?
    let members: [ProcessRow]
    let total: ProcessRow
    var pausedCount: Int { members.count(where: { $0.isStopped == true }) }
    var unresponsiveCount: Int { members.count(where: \.unresponsive) }

    fileprivate static func sum<Value: AdditiveArithmetic>(
        _ rows: [ProcessRow], _ value: KeyPath<ProcessRow, Value?>
    ) -> Value? {
        rows.lazy.compactMap { $0[keyPath: value] }.reduce(nil) { total, next in
            (total ?? .zero) + next
        }
    }

    private init(application: ProcessApplication?, first: ProcessRow, others: [ProcessRow] = []) {
        self.application = application
        id = application.map { "app:" + $0.path } ?? "pid:\(first.id)"
        members = [first] + others
        if let application {
            total = ProcessRow(id: first.id, name: application.name,
                               cpu: Self.sum(members, \.cpu), memory: Self.sum(members, \.memory),
                               read: Self.sum(members, \.read), write: Self.sum(members, \.write),
                               wakeups: Self.sum(members, \.wakeups),
                               cpuPowerWatts: Self.sum(members, \.cpuPowerWatts),
                               energyImpact: Self.sum(members, \.energyImpact))
        } else {
            total = first
        }
    }

    func matches(_ query: String) -> Bool {
        if query.isEmpty { return true }
        if let application, application.name.localizedCaseInsensitiveContains(query) { return true }
        return members.contains { $0.matches(query) }
    }

    static func rows(_ processes: [ProcessRow], groupApplications: Bool) -> [RankedProcess] {
        guard groupApplications else { return processes.map { RankedProcess(application: nil, first: $0) } }

        let byPID = Dictionary(uniqueKeysWithValues: processes.map { ($0.id, $0) })
        var applications: [String: (ProcessApplication, [ProcessRow])] = [:]
        var result: [RankedProcess] = []
        for process in processes {
            if let application = process.containingApplication(in: byPID) {
                applications[application.path, default: (application, [])].1.append(process)
            } else {
                result.append(RankedProcess(application: nil, first: process))
            }
        }
        for (application, members) in applications.values {
            let ordered = members.sorted { $0.id < $1.id }
            guard let first = ordered.first else { continue }
            result.append(RankedProcess(application: application, first: first, others: Array(ordered.dropFirst())))
        }
        return result
    }
}

struct ProcessAlertTarget {
    let id: String
    let name: String
    private let members: [ProcessRow]

    static func targets(in processes: [ProcessRow]) -> [Self] {
        let applications = RankedProcess.rows(processes, groupApplications: true).compactMap { row -> Self? in
            guard let app = row.application else { return nil }
            return Self(id: row.id, name: "\(app.name) (Application)", members: row.members)
        }
        let names = Dictionary(grouping: processes, by: \.name).map { name, members in
            Self(id: "name:" + name, name: "\(name) (Process)", members: members)
        }
        return applications + names
    }

    func reading(_ field: KeyPath<ProcessRow, Double?>, requiresCompleteReading: Bool) -> Double? {
        if requiresCompleteReading && members.contains(where: { $0[keyPath: field] == nil }) { return nil }
        return RankedProcess.sum(members, field)
    }
}

extension ProcessRow {
    func containingApplication(in processes: [Int32: ProcessRow]) -> ProcessApplication? {
        if let application = applicationInParentChain(in: processes) { return application }
        guard let responsibleID, responsibleID > 1, responsibleID != id,
              let owner = processes[responsibleID], owner.startTime.isNoLater(than: startTime) else { return nil }
        return owner.applicationInParentChain(in: processes)
    }

    private func applicationInParentChain(in processes: [Int32: ProcessRow]) -> ProcessApplication? {
        var current = self
        var visited: Set<Int32> = [id]
        while true {
            if let application = current.application { return application }
            guard let parentID = current.parentID, parentID > 1, visited.insert(parentID).inserted,
                  let parent = processes[parentID], parent.startTime.isNoLater(than: current.startTime) else { return nil }
            current = parent
        }
    }
}

enum ProcessGrouping: String, CaseIterable {
    case applications = "Applications"
    case processes = "Processes"
}

enum ProcessRankingLimit: Int, CaseIterable {
    static let cpuKey = "PulseDeck.Activity.cpuRankingLimit"
    static let gpuKey = "PulseDeck.Hardware.gpuRankingLimit"
    static let memoryKey = "PulseDeck.Activity.memoryRankingLimit"
    static let diskKey = "PulseDeck.Activity.diskRankingLimit"
    static let networkKey = "PulseDeck.Network.rankingLimit"

    case three = 3, five = 5, eight = 8, ten = 10, twelve = 12, fifteen = 15, twenty = 20, thirty = 30

    static func activity(_ sort: ProcessSort, searching: Bool, cpu: Self, memory: Self, disk: Self) -> Int {
        if searching { return 100 }
        switch sort {
        case .cpu: return cpu.rawValue
        case .memory: return memory.rawValue
        case .disk, .diskAutomatic, .diskRead, .diskWrite: return disk.rawValue
        case .wakeups, .cpuPower, .energyImpact: return Self.twelve.rawValue
        }
    }
}

enum ProcessCPUScale: String, CaseIterable {
    case perCore = "Single core"
    case allCores = "All cores"

    func fraction(_ cpu: Double?, logicalCores: Int) -> Double? {
        guard self == .allCores else { return cpu }
        return cpu.map { $0 / Double(max(1, logicalCores)) }
    }
}

enum ProcessMemoryDisplay: String, CaseIterable {
    static let preferenceKey = "PulseDeck.Activity.processMemoryDisplay"
    case capacity = "Bytes"
    case percent = "% of physical memory"
    case capacityAndPercent = "Bytes and percentage"

    func label(used: UInt64?, total: UInt64?) -> String {
        switch self {
        case .capacity:
            return bytes(used)
        case .percent:
            return Self.fraction(used, total: total)
                .map { $0.formatted(.percent.precision(.fractionLength(0...2))) } ?? "—"
        case .capacityAndPercent:
            let capacity = bytes(used)
            guard let fraction = Self.fraction(used, total: total) else { return capacity }
            let share = fraction.formatted(.percent.precision(.fractionLength(0...2)))
            return "\(capacity) · \(share)"
        }
    }

    static func fraction(_ used: UInt64?, total: UInt64?) -> Double? {
        guard let used, let total, total > 0 else { return nil }
        return Double(used) / Double(total)
    }
}

func processEnergyImpact(cpu: Double?, packageIdleWakeups: Double?) -> Double? {
    guard let cpu, let packageIdleWakeups else { return nil }
    // The score weights each package idle wakeup as 0.5 ms of CPU time.
    return (cpu + packageIdleWakeups * 0.0005) * 100
}

enum ProcessSort: String, CaseIterable {
    case cpu = "CPU"
    case memory = "Memory"
    case disk = "Disk I/O"
    case diskAutomatic = "Automatic Disk I/O"
    case diskRead = "Disk Read"
    case diskWrite = "Disk Write"
    case wakeups = "Wakeups"
    case cpuPower = "CPU Power"
    case energyImpact = "Energy Impact"

    func precedes(_ lhs: ProcessRow, _ rhs: ProcessRow) -> Bool {
        let left = value(lhs)
        let right = value(rhs)
        return left == right ? lhs.id < rhs.id : left > right
    }

    private func value(_ row: ProcessRow) -> Double {
        switch self {
        case .cpu: return row.cpu ?? -1
        case .memory: return row.memory.map(Double.init) ?? -1
        case .disk:
            guard row.read != nil || row.write != nil else { return -1 }
            return (row.read ?? 0) + (row.write ?? 0)
        case .diskAutomatic: return max(row.read ?? -1, row.write ?? -1)
        case .diskRead: return row.read ?? -1
        case .diskWrite: return row.write ?? -1
        case .wakeups: return row.wakeups ?? -1
        case .cpuPower: return row.cpuPowerWatts ?? -1
        case .energyImpact: return row.energyImpact ?? -1
        }
    }
}
