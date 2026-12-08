import AppKit
import Foundation
import UserNotifications
import Telemetry

struct SpaceRoot: Identifiable, Codable, Equatable {
    let path: String
    let device: UInt64
    let inode: UInt64
    var rebuildable: Bool
    var sourceName: String?
    var budget: Int64?
    var id: String { path }
    var url: URL { URL(fileURLWithPath: path, isDirectory: true) }

    init?(_ url: URL, rebuildable: Bool) {
        path = url.resolvingSymlinksInPath().standardizedFileURL.path
        var s = stat()
        guard lstat(path, &s) == 0, s.st_mode & S_IFMT == S_IFDIR else { return nil }
        device = UInt64(UInt32(bitPattern: s.st_dev))
        inode = s.st_ino
        self.rebuildable = rebuildable
    }

    func sourceDescription(for path: String, home: URL = FileManager.default.homeDirectoryForCurrentUser) -> String {
        if let sourceName { return sourceName + "（用户标注）" }
        let homePath = home.resolvingSymlinksInPath().standardizedFileURL.path
        let locations = [
            (".codex", "Codex 数据目录"), (".claude", "Claude 数据目录"),
            (".ollama/models", "Ollama 本地模型目录"),
            ("Library/Caches/Homebrew", "Homebrew 缓存目录"),
            ("Library/Developer/Xcode/DerivedData", "Xcode 构建目录")
        ]
        for (relative, label) in locations {
            let prefix = homePath + "/" + relative
            if path == prefix || path.hasPrefix(prefix + "/") { return label + "（按路径识别）" }
        }
        return "未知"
    }

    var permitsCleanup: Bool {
        let tmp = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().path
        let home = FileManager.default.homeDirectoryForCurrentUser.resolvingSymlinksInPath().path
        let personal = path.hasPrefix(home + "/") && url.deletingLastPathComponent().path != home
        guard (try? url.resourceValues(forKeys: [.volumeIsLocalKey]))?.volumeIsLocal == true,
              rebuildable, path != tmp, path.hasPrefix(tmp + "/") || personal,
              let live = SpaceRoot(url, rebuildable: true), live.path == path, live.device == device,
              live.inode == inode else { return false }
        var cursor = url
        while cursor.path != "/" {
            let component = cursor.lastPathComponent.lowercased()
            if SpaceScan.protectedNames.contains(component) || component.hasSuffix(".app") ||
                ["library", "applications", "icloud drive"].contains(component) ||
                FileManager.default.fileExists(atPath: cursor.appendingPathComponent(".git").path) { return false }
            cursor.deleteLastPathComponent()
        }
        return true
    }
}

struct SpacePoint: Codable {
    let date: Date
    let bytes: Int64
    // The first point is a full snapshot. Later points store changed sizes and -1 for removals.
    let sizes: [String: Int64]
    var totalIsComplete = true
}

extension Array where Element == SpacePoint {
    func snapshot(at index: Int) -> SpacePoint {
        var sizes: [String: Int64] = [:]
        for point in self[0...index] {
            for (path, value) in point.sizes { sizes[path] = value < 0 ? nil : value }
        }
        return SpacePoint(date: self[index].date, bytes: self[index].bytes, sizes: sizes, totalIsComplete: self[index].totalIsComplete)
    }

    mutating func trim(before cutoff: Date) {
        guard let first = firstIndex(where: { $0.date >= cutoff }) else { removeAll(); return }
        guard first > 0 else { return }
        self[first] = snapshot(at: first)
        removeFirst(first)
    }
}

struct SpaceHistory: Codable {
    var categoryTotals: [String: [SpacePoint]]?
    var points: [String: [SpacePoint]] = [:]
    var previous: [String: [String: String]] = [:]
    var notified: [String: Date] = [:]
}

struct SpaceOutcome {
    let text: String
    var destination: URL? = nil
}

enum SpaceCleanup {
    static func eligible(_ entry: SpaceEntry, in root: SpaceRoot, previous: [String: String], now: Date) -> Bool {
        root.permitsCleanup && entry.complete && !entry.protected &&
        URL(fileURLWithPath: entry.path).deletingLastPathComponent().path == root.path &&
        now.timeIntervalSince1970 - entry.newest >= 7 * 86400 &&
        previous[entry.path] == entry.fingerprint && !entry.fingerprint.isEmpty
    }

    // A stalled filesystem can leave lsof inside a kernel call even after a timeout.
    // Keep at most one such probe alive and never wait for it on the scan worker.
    private static let probeSlot = DispatchSemaphore(value: 1)

    static func idle(_ entry: SpaceEntry) -> Bool {
        guard pd_space_path_idle(entry.path) else { return false }
        guard entry.directory else { return true }

        guard let paths = smallTreePaths(entry.path) else { return false }
        if paths.count <= 8 { return paths.allSatisfy { pd_space_path_idle($0.path) } }

        guard probeSlot.wait(timeout: .now()) == .success else { return false }
        let probe = Process()
        probe.executableURL = URL(fileURLWithPath: "/usr/sbin/lsof")
        probe.arguments = ["-nP", "-F", "p", "+D", entry.path]
        let output = Pipe()
        probe.standardOutput = output
        probe.standardError = output
        let done = DispatchSemaphore(value: 0)
        probe.terminationHandler = { _ in probeSlot.signal(); done.signal() }
        do { try probe.run() } catch { probeSlot.signal(); return false }
        guard done.wait(timeout: .now() + 4) == .success else {
            if probe.isRunning { kill(probe.processIdentifier, SIGKILL) }
            return false
        }
        guard probe.terminationReason == .exit, probe.terminationStatus == 1 else { return false }
        let descriptor = output.fileHandleForReading.fileDescriptor
        guard fcntl(descriptor, F_SETFL, O_NONBLOCK) == 0 else { return false }
        var byte: UInt8 = 0
        return read(descriptor, &byte, 1) == 0
    }

    private static func smallTreePaths(_ path: String) -> [URL]? {
        let url = URL(fileURLWithPath: path)
        var complete = true
        guard let walker = FileManager.default.enumerator(at: url, includingPropertiesForKeys: nil,
            options: [], errorHandler: { _, _ in complete = false; return false }) else { return nil }
        var paths: [URL] = []
        while let child = walker.nextObject() as? URL {
            paths.append(child)
            if paths.count > 8 { break }
        }
        return complete ? paths : nil
    }

    static func trash(_ selection: [SpaceEntry], root: SpaceRoot, previous: [String: String]) -> [SpaceOutcome] {
        selection.map { selected in
            let name = URL(fileURLWithPath: selected.path).lastPathComponent
            guard eligible(selected, in: root, previous: previous, now: Date()), idle(selected) else {
                return SpaceOutcome(text: "跳过 · " + name)
            }
            let scan = SpaceScan.scan(root.url)
            guard scan.complete, let current = scan.entries.first(where: { $0.path == selected.path }),
                  current == selected, eligible(current, in: root, previous: previous, now: Date()), idle(current) else {
                return SpaceOutcome(text: "已变化或无法核实 · " + name)
            }
            do {
                var destination: NSURL?
                try FileManager.default.trashItem(at: URL(fileURLWithPath: selected.path), resultingItemURL: &destination)
                return SpaceOutcome(text: "已移入废纸篓 · " + name, destination: destination as URL?)
            } catch { return SpaceOutcome(text: "失败 · " + name + " · " + error.localizedDescription) }
        }
    }
}

@MainActor final class SpaceManagement: ObservableObject {
    @Published private(set) var roots: [SpaceRoot]
    @Published private(set) var scans: [String: SpaceScanResult] = [:]
    @Published private(set) var candidates: [String: [SpaceEntry]] = [:]
    @Published private(set) var keptPaths: Set<String>
    @Published private(set) var scannedAt: [String: Date] = [:]
    @Published private(set) var warnings: [String] = []
    @Published private(set) var working = false
    @Published private(set) var applying = false
    @Published var message = ""
    @Published var results: [String] = []
    @Published private(set) var enabled: Bool
    private let defaults: UserDefaults
    private let store: URL
    private var history: SpaceHistory
    private var baselines: [String: SpacePoint] = [:]
    private var reviewed: [String: [String: String]] = [:]
    private var job: Task<Void, Never>?
    private var timer: Timer?
    @Published private(set) var suspended = false
    private var generation = UUID()
    var startupFree: Int64?

    init(defaults: UserDefaults = .standard, store: URL? = nil) {
        self.defaults = defaults
        self.store = store ?? FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("PulseDeck/SpaceHistory.plist")
        history = (try? Data(contentsOf: self.store)).flatMap { try? PropertyListDecoder().decode(SpaceHistory.self, from: $0) } ?? SpaceHistory()
        let saved = defaults.data(forKey: "space.roots").flatMap { try? JSONDecoder().decode([SpaceRoot].self, from: $0) } ?? []
        keptPaths = Set(defaults.stringArray(forKey: "space.keptPaths") ?? [])
        enabled = defaults.bool(forKey: "space.enabled")
        roots = saved
        if let temp = SpaceRoot(FileManager.default.temporaryDirectory, rebuildable: false),
           defaults.data(forKey: "space.roots") == nil { roots.insert(temp, at: 0) }
        schedule()
    }

    func enable(_ value: Bool) {
        enabled = value
        defaults.set(value, forKey: "space.enabled")
        schedule()
    }

    func suspend(_ value: Bool) {
        suspended = value
        schedule()
    }

    private func schedule() {
        timer?.invalidate()
        timer = nil
        cancel()
        guard enabled, !suspended else { return }
        scan()
        timer = Timer.scheduledTimer(withTimeInterval: 1800, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.scan() }
        }
    }

    func register(_ url: URL, rebuildable: Bool) {
        guard !applying, let root = SpaceRoot(url, rebuildable: rebuildable),
              !rebuildable || root.permitsCleanup else { message = "此目录仅支持只读监测。"; return }
        cancel()
        let existing = roots.first { $0.path == root.path }
        roots.removeAll { $0.path == root.path }
        var updated = root
        updated.sourceName = existing?.sourceName
        updated.budget = existing?.budget
        roots.append(updated)
        history.previous[root.path] = nil
        candidates[root.path] = nil
        saveRoots()
        scan()
    }

    func remove(_ path: String) {
        guard !applying else { return }
        cancel()
        roots.removeAll { $0.path == path }
        history.points[path] = nil
        history.previous[path] = nil
        scans[path] = nil
        candidates[path] = nil
        saveRoots()
        persist()
    }

    func setBudget(_ bytes: Int64?, for path: String) {
        guard let index = roots.firstIndex(where: { $0.path == path }) else { return }
        roots[index].budget = bytes
        saveRoots()
    }

    func setSource(_ name: String, for path: String) {
        guard let index = roots.firstIndex(where: { $0.path == path }) else { return }
        let value = name.trimmingCharacters(in: .whitespacesAndNewlines)
        roots[index].sourceName = value.isEmpty ? nil : value
        saveRoots()
    }

    // Protect both descendants and any enclosing directory that would move them to Trash.
    func isKept(_ path: String) -> Bool {
        Self.isKept(path, under: keptPaths)
    }

    private nonisolated static func isKept(_ path: String, under keptPaths: Set<String>) -> Bool {
        let item = path.lowercased().precomposedStringWithCanonicalMapping
        return keptPaths.contains { path in
            let kept = path.lowercased().precomposedStringWithCanonicalMapping
            return item == kept || item.hasPrefix(kept + "/") || kept.hasPrefix(item + "/")
        }
    }

    func setKept(_ keep: Bool, path: String) {
        guard !applying else { return }
        if keep { keptPaths.insert(path) } else { keptPaths.remove(path) }
        defaults.set(keptPaths.sorted(), forKey: "space.keptPaths")
        for key in Array(candidates.keys) {
            candidates[key] = candidates[key]?.filter { !isKept($0.path) }
        }
        if !keep { cancel(); scan() }
    }

    private func saveRoots() { defaults.set(try? JSONEncoder().encode(roots), forKey: "space.roots") }

    private func persist() {
        do {
            try FileManager.default.createDirectory(at: store.deletingLastPathComponent(), withIntermediateDirectories: true)
            try PropertyListEncoder().encode(history).write(to: store, options: .atomic)
        } catch { message = error.localizedDescription }
    }

    func cancel() {
        generation = UUID()
        job?.cancel()
        job = nil
        working = false
    }

    func scan() {
        guard !working, !suspended, !applying else { return }
        working = true
        warnings = []
        let token = UUID()
        generation = token
        if let startupFree, startupFree < 20 << 30 { warn("startup", "启动卷空闲空间低于 20 GiB") }
        let roots = roots
        let history = history
        let kept = keptPaths
        job = Task.detached(priority: .utility) { [weak self] in
            for root in roots {
                guard !Task.isCancelled else { return }
                let snapshot = SpaceScan.scan(root.url)
                let previous = history.previous[root.path] ?? [:]
                let possible = snapshot.complete && root.rebuildable ? snapshot.entries.filter {
                    !Self.isKept($0.path, under: kept) && SpaceCleanup.eligible($0, in: root, previous: previous, now: Date())
                } : []
                var idle: [SpaceEntry] = []
                let checkDeadline = ProcessInfo.processInfo.systemUptime + 8
                var checked = 0
                for entry in possible.sorted(by: { $0.allocated > $1.allocated }) {
                    if ProcessInfo.processInfo.systemUptime >= checkDeadline { break }
                    checked += 1
                    guard !Task.isCancelled else { return }
                    if SpaceCleanup.idle(entry) { idle.append(entry) }
                }
                await self?.accept(snapshot, unchecked: possible.count - checked, idle: idle, root: root, previous: previous, token: token)
            }
            await self?.finish(token)
        }
    }

    private func finish(_ token: UUID) {
        guard token == generation else { return }
        working = false
        persist()
    }

    func candidateReason(_ entry: SpaceEntry, root: SpaceRoot, scanComplete: Bool) -> String {
        if isKept(entry.path) { return "保留规则覆盖此路径或其内容。" }
        if entry.protected { return "项目包含受保护内容，仅查看占用。" }
        if !entry.complete || !scanComplete { return "扫描结果不完整，无法确认清理条件。" }
        if !root.rebuildable { return "监测目录登记为只读。" }
        if candidates[root.path]?.contains(entry) == true {
            return "已登记为可重建，两次完整扫描一致，至少七天未修改，占用检查通过。"
        }
        if URL(fileURLWithPath: entry.path).deletingLastPathComponent().path != root.path {
            return "清理复核以监测目录的直接子项为单位。"
        }
        if Date().timeIntervalSince1970 - entry.newest < 7 * 86400 { return "最近七天内有修改，继续监测。" }
        if reviewed[root.path]?[entry.path] != entry.fingerprint { return "等待连续两次完整扫描结果一致。" }
        return "尚未确认可以清理，可能仍有进程占用或本轮检查未完成。"
    }

    func baseline(_ path: String) -> SpacePoint? { baselines[path] }

    func categoryBaseline(_ path: String, near date: Date, observed: Date) -> SpacePoint? {
        history.categoryTotals?[path]?.filter { $0.date < observed && abs($0.date.timeIntervalSince(date)) <= 1800 }
            .min { abs($0.date.timeIntervalSince(date)) < abs($1.date.timeIntervalSince(date)) }
    }

    func recordCategoryTotals(_ observations: [SpaceAudit]) {
        var totals = history.categoryTotals ?? [:]
        for row in observations where row.complete {
            var points = totals[row.url.path, default: []].filter { row.observed.timeIntervalSince($0.date) <= 30 * 86400 }
            if let last = points.last, row.observed.timeIntervalSince(last.date) < 1700 { continue }
            points.append(SpacePoint(date: row.observed, bytes: row.occupied, sizes: [:]))
            totals[row.url.path] = points
        }
        history.categoryTotals = totals
        persist()
    }

    func directoryChanges(from start: Date, until end: Date) -> [DirectoryChange] {
        roots.compactMap { root in
            guard let points = history.points[root.path], let last = points.last, last.date <= end,
                  let base = points.indices.min(by: { abs(points[$0].date.timeIntervalSince(start)) < abs(points[$1].date.timeIntervalSince(start)) }),
                  abs(points[base].date.timeIntervalSince(start)) <= 1800,
                  base < points.count - 1 else { return nil }
            return DirectoryChange(path: root.path, before: points.snapshot(at: base), after: points.snapshot(at: points.count - 1))
        }
    }

    private func accept(_ scan: SpaceScanResult, unchecked: Int, idle: [SpaceEntry], root: SpaceRoot,
                        previous: [String: String], token: UUID) {
        guard token == generation else { return }
        let now = Date()
        if unchecked > 0 { message = "本轮尚有 \(unchecked) 项未完成占用检查，可在 Finder 中查看。" }
        scans[root.path] = scan
        candidates[root.path] = idle.filter { !isKept($0.path) }
        scannedAt[root.path] = now
        reviewed[root.path] = previous
        let cutoff = now.addingTimeInterval(-30 * 86400)
        var points = history.points[root.path] ?? []
        points.trim(before: cutoff)
        history.points[root.path] = points
        let reference = points.lastIndex {
            let age = now.timeIntervalSince($0.date)
            return age >= 86400 && age < 90000
        }
        baselines[root.path] = reference.map { points.snapshot(at: $0) }
        let total = scan.entries.reduce(Int64(0)) { $0 + $1.allocated }
        let name = root.url.lastPathComponent
        if let budget = root.budget, total > budget { warn(root.path + "/budget", name + " 已超出空间预算") }
        if let old = baseline(root.path) {
            let largest = scan.entries.filter(\.complete).compactMap { entry -> (String, Int64)? in
                guard let prior = old.sizes[entry.path] ?? (old.totalIsComplete ? 0 : nil) else { return nil }
                return (URL(fileURLWithPath: entry.path).lastPathComponent, entry.allocated - prior)
            }.max { $0.1 < $1.1 }
            let delta = total - old.bytes
            let format = { (n: Int64) in ByteCountFormatter.string(fromByteCount: n, countStyle: .file) }
            if old.totalIsComplete && scan.complete && delta >= 2 << 30 {
                let detail = largest.flatMap { $0.1 > 0 ? "，增长最多的是 " + $0.0 + "（+" + format($0.1) + "）" : nil } ?? ""
                warn(root.path + "/growth", name + " 近 24 小时增长 " + format(delta) + detail)
            } else if let largest, largest.1 >= 2 << 30 {
                warn(root.path + "/growth", largest.0 + " 近 24 小时增长 " + format(largest.1))
            }
        }
        if !scan.complete { history.previous[root.path] = nil }
        else if root.rebuildable {
            history.previous[root.path] = Dictionary(uniqueKeysWithValues: scan.entries.map { ($0.path, $0.fingerprint) })
        }
        if now.timeIntervalSince(history.points[root.path]?.last?.date ?? .distantPast) >= 1700 {
            var preceding = points.isEmpty ? [:] : points.snapshot(at: points.count - 1).sizes
            var changes: [String: Int64] = [:]
            for entry in scan.entries where entry.complete {
                if preceding.removeValue(forKey: entry.path) != entry.allocated { changes[entry.path] = entry.allocated }
            }
            for path in preceding.keys { changes[path] = -1 }
            history.points[root.path, default: []].append(SpacePoint(date: now, bytes: total, sizes: changes, totalIsComplete: scan.complete))
        }
    }

    private func warn(_ key: String, _ text: String) {
        warnings.append(text)
        guard enabled, Date().timeIntervalSince(history.notified[key] ?? .distantPast) >= 86400 else { return }
        history.notified[key] = Date()
        let content = UNMutableNotificationContent()
        content.title = "PulseDeck · 空间管理"
        content.body = text
        UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: "space." + key, content: content, trigger: nil))
    }

    func trash(_ entries: [SpaceEntry], root: SpaceRoot) {
        guard !applying, let allowed = candidates[root.path], !entries.isEmpty, entries.allSatisfy({ allowed.contains($0) && !isKept($0.path) }),
              roots.contains(root) else { message = "清单已变化，请重新扫描并复核。"; return }
        cancel()
        applying = true
        let previous = reviewed[root.path] ?? [:]
        Task {
            let volume = root.url
            let before = try? volume.resourceValues(forKeys: [.volumeAvailableCapacityKey]).volumeAvailableCapacity
            let outcomes = await Task.detached(priority: .utility) { SpaceCleanup.trash(entries, root: root, previous: previous) }.value
            results = outcomes.map(\.text)
            let moved = zip(entries, outcomes).filter { $0.1.destination != nil }
            message = "已移入废纸篓 " + String(moved.count) + " 项 · " + ByteCountFormatter.string(fromByteCount: moved.reduce(0) { $0 + $1.0.allocated }, countStyle: .file)
            if let before, let after = try? URL(fileURLWithPath: root.path).resourceValues(forKeys: [.volumeAvailableCapacityKey]).volumeAvailableCapacity {
                message += "；卷实测空闲变化 " + ByteCountFormatter.string(fromByteCount: Int64(after - before), countStyle: .file)
            }
            candidates[root.path] = nil
            applying = false
            scan()
        }
    }
}
