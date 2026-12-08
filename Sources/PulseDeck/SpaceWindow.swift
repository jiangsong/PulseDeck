import AppKit
import SwiftUI
import NotificationDelivery

struct OverviewMetricStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        MetricSurface(configuration: configuration)
    }

    private struct MetricSurface: View {
        let configuration: ButtonStyleConfiguration
        @State private var hovered = false

        var body: some View {
            configuration.label
                .padding(.horizontal, 12)
                .frame(minHeight: 38)
                .background(.quaternary, in: RoundedRectangle(cornerRadius: 8))
                .overlay {
                    RoundedRectangle(cornerRadius: 8)
                        .strokeBorder(Color.accentColor.opacity(configuration.isPressed ? 0.8 : hovered ? 0.45 : 0), lineWidth: 1)
                        .allowsHitTesting(false)
                }
                .contentShape(Rectangle())
                .onHover { hovered = $0 }
        }
    }
}

@MainActor enum SpaceWindow {
    private static var window: NSWindow?
    static func show(_ monitor: Monitor) {
        if window == nil {
            let view = SpaceWorkspace(monitor: monitor)
            let panel = NSWindow(contentViewController: NSHostingController(rootView: view))
            panel.title = "空间管理"
            panel.styleMask = [.titled, .closable, .miniaturizable, .resizable]
            panel.setContentSize(NSSize(width: 920, height: 600))
            panel.isReleasedWhenClosed = false
            panel.setFrameAutosaveName("PulseDeck.SpaceManagement")
            panel.center()
            window = panel
        }
        NSApp.activate(ignoringOtherApps: true)
        window?.makeKeyAndOrderFront(nil)
    }
}

struct SpaceLink: View {
    @ObservedObject var model: SpaceManagement
    let action: () -> Void
    var body: some View {
        HStack {
            if let warning = model.warnings.first {
                Label(warning, systemImage: "exclamationmark.triangle").foregroundStyle(.orange)
            }
            Spacer()
            Button("管理空间…", action: action)
        }
    }
}

private struct SpaceVolumeSummary: View {
    @ObservedObject var monitor: Monitor
    var body: some View {
        let volume = monitor.sample?.volumes.first { $0.id == "/" }
        VStack(alignment: .leading, spacing: 7) {
            HStack(alignment: .firstTextBaseline) {
                Label("启动卷可用", systemImage: "internaldrive").foregroundStyle(.secondary)
                Text(volume.map { ByteCountFormatter.string(fromByteCount: $0.free, countStyle: .file) } ?? "—")
                    .font(.system(size: 28, weight: .semibold)).monospacedDigit()
                Spacer()
                if let volume {
                    Text("共 " + ByteCountFormatter.string(fromByteCount: volume.capacity, countStyle: .file))
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
            if let volume, volume.capacity > 0 {
                ProgressView(value: Double(max(0, volume.capacity - volume.free)), total: Double(volume.capacity))
                    .tint(.teal).accessibilityLabel("已占用容量")
            }
            if let estimate = volume?.reclaimableEstimate {
                Text("系统估计可清理 " + ByteCountFormatter.string(fromByteCount: estimate, countStyle: .file))
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
    }
}

struct SpaceView: View {
    @ObservedObject var model: SpaceManagement
    let monitor: Monitor
    @State private var selection: String?
    private enum Column { case amount, name, changed }
    @State private var column = Column.amount
    @State private var ascending = false
    @State private var section = 0
    @State private var query = ""
    @State private var picked = Set<String>()
    private struct Review: Identifiable {
        let id = UUID()
        let root: SpaceRoot
        let entries: [SpaceEntry]
    }
    @State private var review: Review?
    @State private var trail: [URL] = []
    @State private var detail: SpaceScanResult?
    @State private var detailID = UUID()
    @State private var adding: URL?
    @State private var budget = ""
    @State private var sourceEditor = false
    @State private var sourceName = ""
    @State private var showKept = false
    @State private var budgetEditor = false
    private var root: SpaceRoot? { model.roots.first { $0.path == selection } ?? model.roots.first }
    private var location: URL? { trail.last ?? root?.url }
    private var scan: SpaceScanResult? {
        guard let root else { return nil }
        return trail.isEmpty ? model.scans[root.path] : detail
    }
    private func size(_ value: Int64?) -> String {
        value.map { ByteCountFormatter.string(fromByteCount: $0, countStyle: .file) } ?? "—"
    }
    private var rows: [SpaceEntry] {
        guard let root else { return [] }
        let entries = section == 2 ? model.candidates[root.path] ?? [] : scan?.entries ?? []
        let reference = model.baseline(root.path)
        let baseline = reference?.sizes ?? [:]
        return entries.filter {
            (query.isEmpty || $0.path.localizedCaseInsensitiveContains(query)) &&
            (section != 1 || ($0.complete && reference != nil && (reference?.totalIsComplete == true || baseline[$0.path] != nil)))
        }.sorted { left, right in
            switch column {
            case .name: break
            case .changed:
                if left.newest != right.newest { return ascending ? left.newest < right.newest : left.newest > right.newest }
            case .amount:
                let a = left.allocated - (section == 1 ? baseline[left.path] ?? 0 : 0)
                let b = right.allocated - (section == 1 ? baseline[right.path] ?? 0 : 0)
                if a != b { return ascending ? a < b : a > b }
            }
            return (column == .name && !ascending) ? left.path > right.path : left.path < right.path
        }
    }

    private func sortButton(_ label: String, _ target: Column) -> some View {
        Button {
            ascending = column == target ? !ascending : target == .name
            column = target
        } label: {
            HStack(spacing: 3) {
                Text(label)
                if column == target { Image(systemName: ascending ? "chevron.up" : "chevron.down") }
            }
        }.buttonStyle(.borderless).font(.caption)
    }

    var body: some View {
        let displayed = rows
        let measured = scan?.entries.reduce(Int64(0)) { $0 + $1.allocated } ?? 0
        let selected = displayed.filter { picked.contains($0.path) }
        let candidates = root.flatMap { model.candidates[$0.path] } ?? []
        GeometryReader { geometry in
            let wide = geometry.size.width >= 740
            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    Picker("监测目录", selection: Binding(get: { root?.path ?? "" }, set: { selection = $0; resetNavigation() })) {
                        ForEach(model.roots) { item in Text(rootName(item)).tag(item.path) }
                    }.labelsHidden().frame(maxWidth: 300, alignment: .leading).help(root?.path ?? "")
                    Spacer()
                    if model.working || model.applying { ProgressView().controlSize(.small) }
                    Button(model.working ? "取消扫描" : "立即扫描") {
                        if model.working { model.cancel() } else { model.scan(); detailID = UUID() }
                    }.disabled(model.applying || model.suspended)
                    settings
                }
                SpaceVolumeSummary(monitor: monitor)
                if let warning = model.warnings.first { Label(warning, systemImage: "exclamationmark.triangle").foregroundStyle(.orange) }
                Divider()
                HStack {
                    Picker("查看方式", selection: $section) {
                        Text("占用最大").tag(0)
                        Text("增长最快").tag(1)
                        Text(candidates.isEmpty ? "清理候选" : "清理候选 · \(candidates.count) 项 · \(size(candidates.reduce(0) { $0 + $1.allocated }))").tag(2)
                    }.pickerStyle(.segmented).labelsHidden().fixedSize()
                    Spacer()
                    TextField("搜索路径", text: $query).frame(minWidth: 90, maxWidth: 180)
                }.onChange(of: section) { _ in column = .amount; ascending = false; resetNavigation() }
                if !trail.isEmpty, let root {
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 5) {
                            Button(rootName(root)) { resetNavigation() }
                            ForEach(Array(trail.enumerated()), id: \.element.path) { index, url in
                                Image(systemName: "chevron.right").font(.caption2).foregroundStyle(.secondary)
                                Button(url.lastPathComponent) { if index + 1 < trail.count { detail = nil; trail = Array(trail.prefix(index + 1)); picked = []; query = "" } }
                            }
                        }.buttonStyle(.borderless)
                    }
                }
                HStack(spacing: 10) {
                    sortButton("名称", .name)
                    Spacer()
                    if wide { sortButton("最近修改", .changed).frame(width: 110, alignment: .leading) }
                    sortButton(section == 1 ? "24 小时变化" : "磁盘占用", .amount).frame(width: wide ? 170 : 100, alignment: .trailing)
                }.padding(.horizontal, 10)
                if displayed.isEmpty {
                    Text(!query.isEmpty ? "没有匹配的路径。" : section == 1 ? "需要可比较的 24 小时历史样本。" : section == 2 ? "当前没有可复核的清理候选。" : "尚无条目。")
                        .font(.callout).foregroundStyle(.secondary)
                }
                List(displayed, selection: $picked) { entry in
                    HStack(spacing: 10) {
                        if entry.directory && section == 0 {
                            Button { descend(entry) } label: { Image(systemName: "chevron.right").font(.caption.bold()) }
                                .buttonStyle(.borderless).accessibilityLabel("进入目录")
                        } else { Color.clear.frame(width: 8) }
                        Image(systemName: entry.directory ? "folder" : "doc").foregroundStyle(.secondary)
                        VStack(alignment: .leading) {
                            Text(URL(fileURLWithPath: entry.path).lastPathComponent).lineLimit(1).truncationMode(.middle)
                            if !wide { Text(Date(timeIntervalSince1970: entry.newest), style: .date).font(.caption).foregroundStyle(.secondary) }
                        }
                        Spacer()
                        if !entry.complete { Text("部分可读").font(.caption) }
                        if wide { Text(Date(timeIntervalSince1970: entry.newest), style: .date).foregroundStyle(.secondary).frame(width: 110, alignment: .leading) }
                        HStack {
                            if wide && measured > 0 && section != 1 {
                                ProgressView(value: Double(entry.allocated), total: Double(measured)).tint(.teal).frame(maxWidth: 75).accessibilityHidden(true)
                            }
                            Spacer(minLength: 0)
                            let prior = root.flatMap { model.baseline($0.path)?.sizes[entry.path] } ?? 0
                            Text(size(entry.allocated - (section == 1 ? prior : 0))).monospacedDigit()
                        }.frame(width: wide ? 170 : 100)
                    }.padding(.vertical, 3).tag(entry.path)
                    .contextMenu {
                        if entry.directory && section == 0 { Button("进入目录") { descend(entry) } }
                        Button("在 Finder 中显示") { reveal(entry.path) }
                        keepButton(entry)
                        Button("复制完整路径") { copyPath(entry.path) }
                        if !wide { sortButton("按最近修改排序", .changed) }
                    }.accessibilityAction(named: "在 Finder 中显示") { reveal(entry.path) }
                }.listStyle(.plain)
                if selected.count == 1, let entry = selected.first, let root {
                    inspector(entry, root: root, measured: measured)
                }
                HStack {
                    if let root, let stamp = model.scannedAt[root.path] {
                        Label("上次扫描 " + stamp.formatted(date: .omitted, time: .shortened), systemImage: "clock")
                        if scan?.complete == false { Text(scan?.limited == true ? "部分扫描 · 达到限额" : "部分扫描 · 有路径无法读取或已变化") }
                        if Date().timeIntervalSince(stamp) > 3600 { Text("结果已过期") }
                    }
                    Spacer()
                    if section == 2 && !selected.isEmpty {
                        Text("已选 \(selected.count) 项 · \(size(selected.reduce(0) { $0 + $1.allocated }))")
                        Button("复核…") { if let root { review = Review(root: root, entries: selected) } }
                            .disabled(model.working || model.applying)
                    }
                }.font(.caption).foregroundStyle(.secondary)
                if !model.message.isEmpty { Text(model.message).font(.caption) }
                if !model.results.isEmpty {
                    HStack {
                        DisclosureGroup("处理结果（\(model.results.count)）") {
                            ScrollView { Text(model.results.joined(separator: "\n")).textSelection(.enabled) }.frame(maxHeight: 80)
                        }
                        Spacer()
                        Button("打开废纸篓") { NSWorkspace.shared.open(URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent(".Trash")) }
                    }
                }
            }.padding(16)
        }.frame(minWidth: 580, minHeight: 440)
        .background(Color(nsColor: .windowBackgroundColor))
        .onAppear { if model.scans.isEmpty { model.scan() } }
        .task(id: "\(trail.last?.path ?? "")\(detailID)\(model.suspended)") {
            guard !model.suspended, let url = trail.last else { return }
            let job = Task.detached(priority: .utility) { SpaceScan.scan(url) }
            let result = await withTaskCancellationHandler(operation: { await job.value }, onCancel: { job.cancel() })
            if !Task.isCancelled { detail = result }
        }
        .confirmationDialog("如何监测此目录？", isPresented: Binding(get: { adding != nil }, set: { if !$0 { adding = nil } })) {
            if let url = adding {
                Button("仅查看占用") { model.register(url, rebuildable: false); selection = url.resolvingSymlinksInPath().path }
                Button("登记为可重建的临时目录") { model.register(url, rebuildable: true); selection = url.resolvingSymlinksInPath().path }
            }
        }
        .alert("标注监测目录来源", isPresented: $sourceEditor) {
            TextField("工具或任务名", text: $sourceName)
            Button("保存") { if let root { model.setSource(sourceName, for: root.path) } }
            Button("取消", role: .cancel) {}
        } message: { Text("标签适用于该目录下的条目，可留空。") }
        .sheet(isPresented: $showKept) {
            VStack(alignment: .leading) {
                Text("始终保留").font(.title2)
                if model.keptPaths.isEmpty { Text("尚未保留任何路径。").foregroundStyle(.secondary) }
                List(model.keptPaths.sorted(), id: \.self) { path in
                    HStack {
                        Text(path).textSelection(.enabled)
                        Spacer()
                        Button("取消保留") { model.setKept(false, path: path) }.disabled(model.applying)
                    }
                }
                HStack { Spacer(); Button("完成") { showKept = false } }
            }.padding().frame(width: 500, height: 340)
        }
        .alert("目录预算（GiB）", isPresented: $budgetEditor) {
            TextField("留空以移除预算", text: $budget)
            Button("保存") {
                guard let root else { return }
                if budget.isEmpty { model.setBudget(nil, for: root.path) }
                else if let n = Double(budget), n > 0, n < 1e8 { model.setBudget(Int64(n * 1073741824), for: root.path) }
                else { model.message = "请输入有效的正数预算。" }
            }
            Button("取消", role: .cancel) {}
        }
        .sheet(item: $review) { selection in
            VStack(alignment: .leading, spacing: 12) {
                Text("复核清理清单").font(.title2)
                Text("可重建目录内至少七天未修改，两次完整扫描一致，检查时未发现占用。")
                List(selection.entries) { e in
                    VStack(alignment: .leading) {
                        Text(e.path).textSelection(.enabled)
                        Text("来源 · " + selection.root.sourceDescription(for: e.path)).font(.caption).foregroundStyle(.secondary)
                        Text("\(size(e.allocated)) · \(Date(timeIntervalSince1970: e.newest).formatted())").font(.caption)
                    }
                }
                Text("预计占用 " + size(selection.entries.reduce(0) { $0 + $1.allocated }) + "。移入废纸篓后可在 Finder 中放回。")
                HStack { Spacer(); Button("取消") { review = nil }
                    Button("移入废纸篓") { model.trash(selection.entries, root: selection.root); review = nil; picked = [] }
                }
            }.padding().frame(width: 540, height: 380)
        }
    }

    private func keepButton(_ entry: SpaceEntry) -> some View {
        let exact = model.keptPaths.contains(entry.path)
        return Button(exact ? "取消保留" : "始终保留") {
            model.setKept(!exact, path: entry.path)
        }.disabled(model.applying)
    }

    private func inspector(_ entry: SpaceEntry, root: SpaceRoot, measured: Int64) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text("来源 · " + root.sourceDescription(for: entry.path))
                if measured > 0 {
                    Text("占本层已测空间 " + (Double(entry.allocated) / Double(measured)).formatted(.percent.precision(.fractionLength(0...1))))
                }
                Spacer()
                keepButton(entry)
            }
            Text(model.candidateReason(entry, root: root, scanComplete: scan?.complete == true))
            Text(entry.path).lineLimit(1).truncationMode(.middle).textSelection(.enabled).help(entry.path)
        }.font(.caption).padding(8).frame(maxWidth: .infinity, alignment: .leading)
            .background(.quaternary, in: RoundedRectangle(cornerRadius: 6))
    }

    private func rootName(_ item: SpaceRoot) -> String {
        let system = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().standardizedFileURL.path
        return item.path == system ? "系统临时目录" : item.url.lastPathComponent
    }

    private func descend(_ entry: SpaceEntry) {
        trail.append(URL(fileURLWithPath: entry.path)); picked = []; query = ""; detail = nil
    }

    private func copyPath(_ path: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(path, forType: .string)
    }

    private func reveal(_ path: String) { NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: path)]) }

    private var settings: some View {
        Menu {
            Toggle("自动监测", isOn: Binding(get: { model.enabled }, set: model.enable))
            Button("添加监测目录…") {
                let panel = NSOpenPanel()
                panel.canChooseDirectories = true
                panel.canChooseFiles = false
                if panel.runModal() == .OK { adding = panel.url }
            }
            Button("标注目录来源…") { sourceName = root?.sourceName ?? ""; sourceEditor = true }.disabled(root == nil)
            Button("管理始终保留的路径…") { showKept = true }
            Button("设置空间预算…") {
                budget = root?.budget.map { String(Double($0) / 1073741824) } ?? ""
                budgetEditor = true
            }
            Button("启用系统提醒…") {
                Task {
                    let status = await NotificationPermission.request(expectedStyle: .banner)
                    model.message = [.ready, .styleMismatch].contains(status) ? "可在系统通知设置中选择提醒样式。" : "可在系统设置中开启 PulseDeck 通知。"
                }
            }
            Divider()
            if let location {
                Text(location.path)
                Button("复制当前路径") { copyPath(location.path) }
                Button("在 Finder 中显示") { reveal(picked.count == 1 ? (picked.first ?? location.path) : location.path) }
                    .keyboardShortcut("r", modifiers: .command)
            }
            Button("停止监测此目录") { if let root { model.remove(root.path); selection = nil; resetNavigation() } }
        } label: { Image(systemName: "gearshape") }
        .fixedSize().accessibilityLabel("空间管理设置").help("空间管理设置")
    }

    private func resetNavigation() { trail = []; picked = []; detail = nil; query = "" }

}
