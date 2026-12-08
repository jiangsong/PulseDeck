import AppKit
import Charts
import SwiftUI

struct DirectoryChange: Identifiable {
    let path: String
    let before: SpacePoint
    let after: SpacePoint
    var id: String { path }
    var net: Int64? { before.totalIsComplete && after.totalIsComplete ? after.bytes - before.bytes : nil }
    var largest: [(path: String, bytes: Int64)] {
        let paths = Set(before.sizes.keys).union(after.sizes.keys)
        return paths.compactMap { path -> (String, Int64)? in
            guard let old = before.sizes[path] ?? (before.totalIsComplete ? 0 : nil),
                  let new = after.sizes[path] ?? (after.totalIsComplete ? 0 : nil), new > old else { return nil }
            return (path, new - old)
        }.sorted { $0.1 > $1.1 }.prefix(3).map { $0 }
    }
}

private enum SpacePeriod: String, CaseIterable {
    case evening = "昨晚以来", day = "24 小时", week = "7 天"
    func start(_ end: Date) -> Date {
        if self == .day { return end.addingTimeInterval(-86400) }
        if self == .week { return end.addingTimeInterval(-7 * 86400) }
        let cal = Calendar.current
        let yesterday = cal.date(byAdding: .day, value: -1, to: cal.startOfDay(for: end))!
        return cal.date(bySettingHour: 18, minute: 0, second: 0, of: yesterday) ?? yesterday
    }
}

struct SpaceAudit: Identifiable {
    let name: String
    let url: URL
    let bytes: Int64
    let complete: Bool
    let largest: [SpaceEntry]
    let occupied: Int64
    let hours: [Int: Int64]
    let observed: Date
    let before: SpacePoint?
    var id: URL { url }
    static func locations(home: URL) -> [(String, URL)] {
        [("下载", home.appendingPathComponent("Downloads")), ("文稿", home.appendingPathComponent("Documents")),
         ("桌面", home.appendingPathComponent("Desktop")), ("废纸篓", home.appendingPathComponent(".Trash")),
         ("用户临时文件", FileManager.default.temporaryDirectory), ("共享临时文件", URL(fileURLWithPath: "/private/tmp")),
         ("Go 构建缓存", home.appendingPathComponent("Library/Caches/go-build")),
         ("开发工具", home.appendingPathComponent("Library/Developer")), ("其他应用缓存", home.appendingPathComponent("Library/Caches")),
         ("Codex 数据", home.appendingPathComponent(".codex"))]
    }
}

struct SpaceChangesView: View {
    let monitor: Monitor
    @ObservedObject var model: SpaceManagement
    let home: URL
    let showMonitoring: () -> Void
    let showPersonal: (String) -> Void
    @State private var period = SpacePeriod.evening
    @State private var peak = true
    @State private var marks: [HistoryMark] = []
    @State private var current: Int64?
    @State private var end = Date()
    @State private var audits: [SpaceAudit] = []
    @State private var auditJob: Task<Void, Never>?
    @State private var auditStart: Date?
    @State private var comparisons: [DirectoryChange] = []

    private func size(_ value: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: value, countStyle: .decimal)
    }
    private func stamp(_ date: Date) -> String { date.formatted(date: .abbreviated, time: .shortened) }
    private var baseline: HistoryMark? { peak ? marks.max { $0.value < $1.value } : marks.first }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                HStack {
                    Picker("比较时段", selection: $period) { ForEach(SpacePeriod.allCases, id: \.self) { Text($0.rawValue) } }
                        .pickerStyle(.segmented).fixedSize()
                    Spacer()
                    Button("刷新") { load() }
                }
                if let current {
                    HStack(alignment: .firstTextBaseline) {
                        Text("启动卷可用")
                        Text(size(current)).font(.title.bold()).monospacedDigit()
                        Spacer()
                        Picker("比较基准", selection: $peak) {
                            Text("从首个样本").tag(false)
                            Text("从期间最高点").tag(true)
                        }.fixedSize()
                    }
                    if let base = baseline {
                        let change = current - Int64(base.value)
                        Text("可用空间" + (change < 0 ? "减少 " : "增加 ") + size(abs(change))).font(.headline)
                        Text(stamp(base.date) + " · " + size(Int64(base.value)) + "  →  " + stamp(end) + " · " + size(current))
                        Chart(marks) { mark in
                            LineMark(x: .value("时间", mark.date), y: .value("可用 GB", mark.value / 1e9), series: .value("区间", mark.segment))
                                .foregroundStyle(.teal)
                        }.chartYScale(domain: .automatic(includesZero: false)).frame(height: 85)
                        Text("历史点为采样区间平均值；时间轴空档表示缺少记录。").font(.caption).foregroundStyle(.secondary)
                    } else { Text("所选时段还缺少可比较的卷容量样本。") }
                } else { Text("正在等待启动卷容量采样…") }
                Divider()
                HStack { Text("已监测目录的净变化").font(.headline); Spacer(); Button("查看监测目录", action: showMonitoring) }
                if comparisons.isEmpty { Text("此基准附近缺少可比较的目录快照。卷容量变化仍可单独查看。").foregroundStyle(.secondary) }
                ForEach(comparisons) { comparison in
                    VStack(alignment: .leading, spacing: 3) {
                        Text(comparison.path).lineLimit(1).truncationMode(.middle).help(comparison.path)
                        Text(comparisonText(comparison))
                            .font(.caption).foregroundStyle(.secondary)
                        ForEach(comparison.largest, id: \.path) { item in
                            HStack { Text(URL(fileURLWithPath: item.path).lastPathComponent).lineLimit(1); Spacer(); Text("+" + size(item.bytes)) }
                        }
                    }
                }
                Divider()
                HStack {
                    Text("期间新建、目前仍占空间的文件").font(.headline)
                    Spacer()
                    Button(auditJob == nil ? "核查全部常用位置" : "停止核查") {
                        if auditJob != nil { cancelAudit() } else { beginAudit(all: true) }
                    }
                }
                Text("按个人文件、临时文件、开发工具和缓存核查。新建文件占用用于定位线索。已有文件扩写、文件移除及 APFS 共享块等因素会影响卷的净变化。").font(.caption).foregroundStyle(.secondary)
                if let auditStart { Text("文件创建时间自 " + stamp(auditStart)).font(.caption) }
                if auditJob != nil { ProgressView().controlSize(.small) }
                ForEach(audits.sorted { $0.bytes > $1.bytes }) { row in
                    DisclosureGroup {
                        HStack {
                            Button("在 Finder 中查看") { NSWorkspace.shared.open(row.url) }
                            if ["下载", "文稿", "桌面"].contains(row.name) {
                                Button("整理个人文件") { showPersonal(row.name) }
                            }
                            if row.name == "Go 构建缓存" {
                                Text("Go 可重建此缓存。清理后，后续构建需要重新编译。").font(.caption)
                            }
                        }
                        Text("本次测得总占用 " + size(row.occupied) + " · " + stamp(row.observed)).font(.caption)
                        if let old = row.before, row.complete {
                            let delta = row.occupied - old.bytes
                            Text("较 " + stamp(old.date) + (delta < 0 ? " 净减少 " : " 净增长 ") + size(abs(delta))).font(.caption)
                        } else {
                            Text("缺少成对的完整快照，暂无法核算此位置的净变化。").font(.caption).foregroundStyle(.secondary)
                        }
                        if let hour = row.hours.max(by: { $0.value < $1.value }) {
                            Text("新建占用最多的小时：" + stamp(Date(timeIntervalSince1970: Double(hour.key) * 3600)) + " · " + size(hour.value)).font(.caption)
                        }
                        ForEach(row.largest) { entry in
                            HStack {
                                Button(URL(fileURLWithPath: entry.path).lastPathComponent) {
                                    NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: entry.path)])
                                }.buttonStyle(.borderless)
                                Spacer()
                                Text(size(entry.createdBytes ?? 0))
                            }
                        }
                    } label: {
                        HStack { Text(row.name); Spacer(); if !row.complete { Text("部分扫描").font(.caption) }; Text(size(row.bytes)).monospacedDigit() }
                    }
                }
            }.padding()
        }.task {
            while !Task.isCancelled {
                load()
                do { try await Task.sleep(nanoseconds: current == nil ? 1_000_000_000 : 60_000_000_000) } catch { return }
            }
        }.onChange(of: period) { _ in clearAudit(); load() }
            .onChange(of: peak) { _ in clearAudit(); load() }
            .onDisappear { cancelAudit() }
    }

    private func comparisonText(_ value: DirectoryChange) -> String {
        let times = stamp(value.before.date) + " → " + stamp(value.after.date)
        guard let net = value.net else { return times + " · 部分扫描，仅比较已测条目" }
        return times + (net < 0 ? " · 减少 " : " · 增长 ") + size(abs(net))
    }

    private func load() {
        let previousDate = baseline?.date
        end = monitor.historyEnd
        let start = period.start(end)
        guard let volume = monitor.sample?.volumes.first(where: { $0.id == "/" }) else { current = nil; marks = []; comparisons = []; return }
        current = volume.available(includingReclaimable: false)
        let range: HistoryRange = end.timeIntervalSince(start) <= 86400 ? .day : period == .week ? .week : .threeDays
        marks = monitor.volumeCapacitySeries(range: range, volumeID: volume.visibilityID, metric: .free)
            .filter { $0.date >= start && $0.date < end }
        if let previousDate, let next = baseline?.date, abs(previousDate.timeIntervalSince(next)) > 300 { clearAudit() }
        updateComparisons()
        if baseline != nil && auditStart == nil { beginAudit(all: false) }
    }

    private func updateComparisons() { comparisons = baseline.map { model.directoryChanges(from: $0.date, until: end) } ?? [] }
    private func cancelAudit() { auditJob?.cancel(); auditJob = nil }
    private func clearAudit() { cancelAudit(); audits = []; auditStart = nil }

    private func beginAudit(all: Bool) {
        clearAudit()
        let start = baseline?.date ?? period.start(end)
        auditStart = start
        auditJob = Task { @MainActor in
            for (name, url) in SpaceAudit.locations(home: home) {
                if !all && !["Go 构建缓存", "共享临时文件", "用户临时文件"].contains(name) { continue }
                guard !Task.isCancelled else { return }
                let work = Task.detached(priority: .utility) {
                    SpaceScan.scan(url, limit: 1_000_000, seconds: 18, createdSince: start, excludingChildren: name == "其他应用缓存" ? ["go-build"] : [])
                }
                let scan = await withTaskCancellationHandler(operation: { await work.value }, onCancel: { work.cancel() })
                guard !Task.isCancelled else { return }
                let growing = scan.entries.filter { ($0.createdBytes ?? 0) > 0 }.sorted { ($0.createdBytes ?? 0) > ($1.createdBytes ?? 0) }
                var hours: [Int: Int64] = [:]
                for entry in growing {
                    for (hour, bytes) in entry.createdByHour ?? [:] { hours[hour, default: 0] += bytes }
                }
                let observed = Date()
                audits.append(SpaceAudit(name: name, url: url, bytes: growing.reduce(0) { $0 + ($1.createdBytes ?? 0) },
                                        complete: scan.complete, largest: name == "Go 构建缓存" ? [] : Array(growing.prefix(4)),
                                        occupied: scan.entries.reduce(0) { $0 + $1.allocated }, hours: hours, observed: observed,
                                        before: model.categoryBaseline(url.path, near: start, observed: observed)))
            }
            model.recordCategoryTotals(audits)
            auditJob = nil
        }
    }
}
