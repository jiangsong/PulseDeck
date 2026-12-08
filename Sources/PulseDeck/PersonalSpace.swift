import AppKit
import QuickLook
import SwiftUI
import Telemetry

private enum SpaceDestination: String, CaseIterable {
    case changes = "空间变化", monitor = "监测目录", downloads = "下载", documents = "文稿", home = "个人主目录"

    func url(home: URL) -> URL {
        switch self {
        case .downloads: return home.appendingPathComponent("Downloads", isDirectory: true)
        case .documents: return home.appendingPathComponent("Documents", isDirectory: true)
        default: return home
        }
    }
}

struct SpaceWorkspace: View {
    let monitor: Monitor
    @State private var place = SpaceDestination.changes
    @State private var applying = false

    private static let accountHome: URL = {
        var record = passwd()
        var resolved: UnsafeMutablePointer<passwd>?
        var buffer = [CChar](repeating: 0, count: max(16384, sysconf(_SC_GETPW_R_SIZE_MAX)))
        return buffer.withUnsafeMutableBufferPointer { bytes in
            guard getpwuid_r(getuid(), &record, bytes.baseAddress!, bytes.count, &resolved) == 0,
                  resolved != nil, let path = record.pw_dir else { return FileManager.default.homeDirectoryForCurrentUser }
            return URL(fileURLWithPath: String(cString: path), isDirectory: true).resolvingSymlinksInPath()
        }
    }()

    var body: some View {
        VStack(spacing: 0) {
            Picker("位置", selection: $place) {
                ForEach(SpaceDestination.allCases, id: \.self) { Text($0.rawValue).tag($0) }
            }.pickerStyle(.segmented).labelsHidden().padding(10).disabled(applying)
            Divider()
            if place == .changes {
                SpaceChangesView(monitor: monitor, model: monitor.space, home: Self.accountHome, showMonitoring: { place = .monitor },
                                 showPersonal: { name in place = name == "下载" ? .downloads : name == "文稿" ? .documents : .home })
            } else if place == .monitor {
                SpaceView(model: monitor.space, monitor: monitor)
            } else {
                let home = Self.accountHome
                PersonalFilesView(model: monitor.space, home: home, root: place.url(home: home), applying: $applying)
                    .id(place)
            }
        }.frame(minWidth: 580, minHeight: 490)
    }
}

struct PersonalFile: Identifiable, Equatable {
    let url: URL
    let directory: Bool
    let browsable: Bool
    let removable: Bool
    let bytes: Int64
    let device: dev_t
    let inode: ino_t
    let changeSeconds: Int
    let changeNanos: Int
    let modified: Date
    var id: URL { url }

    static func inspect(_ url: URL, home: URL) -> Self? {
        let parts = Array(url.pathComponents.dropFirst(home.pathComponents.count))
        guard url.path.hasPrefix(home.path + "/"), !parts.isEmpty else { return nil }
        var info = stat()
        guard lstat(url.path, &info) == 0 else { return nil }
        let type = info.st_mode & S_IFMT
        guard type == S_IFREG || type == S_IFDIR else { return nil }
        let directory = type == S_IFDIR
        let allowed = ["Downloads", "Documents", "Desktop", "Movies", "Music", "Pictures", "Public"]
        let ordinary = !parts.contains { part in
            let name = part.lowercased()
            return name.hasPrefix(".") || ["library", "applications"].contains(name) ||
                SpaceScan.protectedNames.contains(name) || ["app", "photoslibrary", "musiclibrary", "bundle", "framework", "download", "crdownload", "part"].contains((name as NSString).pathExtension)
        }
        let metadata = try? url.resourceValues(forKeys: [.isPackageKey, .isUbiquitousItemKey, .volumeIsLocalKey])
        let local = metadata?.volumeIsLocal == true && metadata?.isUbiquitousItem != true
        let userArea = parts.count == 1 || allowed.contains(parts[0])
        return Self(url: url, directory: directory,
                    browsable: directory && ordinary && metadata?.isPackage == false && local && allowed.contains(parts[0]),
                    removable: type == S_IFREG && ordinary && userArea && local && info.st_uid == getuid(),
                    bytes: Int64(info.st_blocks) * 512, device: info.st_dev, inode: info.st_ino,
                    changeSeconds: info.st_ctimespec.tv_sec, changeNanos: info.st_ctimespec.tv_nsec,
                    modified: Date(timeIntervalSince1970: Double(info.st_mtimespec.tv_sec)))
    }

    static func list(at folder: URL, home: URL) throws -> [Self] {
        guard folder.path == home.path || (folder.path.hasPrefix(home.path + "/") && inspect(folder, home: home)?.browsable == true),
              folder.resolvingSymlinksInPath().standardizedFileURL.path == folder.standardizedFileURL.path else {
            throw CocoaError(.fileReadNoPermission)
        }
        let boundaries = Set(MountedFilesystem.visible(includeHidden: true).map(\.path))
        return try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles])
            .filter { !boundaries.contains($0.path) }
            .compactMap { inspect(folder.appendingPathComponent($0.lastPathComponent, isDirectory: false), home: home) }
            .sorted { a, b in
                if a.directory != b.directory { return a.directory }
                if a.bytes != b.bytes { return a.bytes > b.bytes }
                return a.url.lastPathComponent.localizedStandardCompare(b.url.lastPathComponent) == .orderedAscending
            }
    }

    func trash(home: URL) throws -> URL? {
        let parent = url.deletingLastPathComponent()
        guard removable, parent.resolvingSymlinksInPath().standardizedFileURL.path == parent.standardizedFileURL.path,
              pd_space_path_idle(url.path), Self.inspect(url, home: home) == self else { throw CocoaError(.fileWriteNoPermission) }
        var destination: NSURL?
        try FileManager.default.trashItem(at: url, resultingItemURL: &destination)
        return destination as URL?
    }
}

private struct PersonalReview: Identifiable {
    let id = UUID()
    let entries: [PersonalFile]
}

private struct PersonalFilesView: View {
    @ObservedObject var model: SpaceManagement
    let home: URL
    let root: URL
    @Binding var applying: Bool
    @State private var nested: URL?
    @State private var files: [PersonalFile] = []
    @State private var picked = Set<URL>()
    @State private var search = ""
    @State private var filter = "全部"
    @State private var review: PersonalReview?
    @State private var preview: URL?
    @State private var result = ""
    @State private var error = ""
    @State private var loading = true
    @State private var refresh = UUID()
    private var folder: URL { nested ?? root }
    private func size(_ bytes: Int64) -> String { ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file) }

    var body: some View {
        let visible = files.filter { file in
            (search.isEmpty || file.url.lastPathComponent.localizedCaseInsensitiveContains(search)) &&
            (filter == "全部" || (filter == "大文件" && !file.directory && file.bytes >= 50_000_000) ||
             (filter == "安装包与压缩包" && !file.directory && ["dmg","pkg","zip","gz","rar","7z","xip"].contains(file.url.pathExtension.lowercased())))
        }
        let selected = visible.filter { picked.contains($0.id) && $0.removable && !model.isKept($0.url.path) }
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Button { navigate(folder.deletingLastPathComponent()) } label: { Image(systemName: "chevron.left") }
                    .disabled(folder.path == root.path).accessibilityLabel("上一级")
                Text(folder.path).lineLimit(1).truncationMode(.middle).textSelection(.enabled)
                Spacer()
                Button("刷新") { refresh = UUID() }
            }
            HStack {
                Picker("筛选", selection: $filter) {
                    ForEach(["全部", "大文件", "安装包与压缩包"], id: \.self) { Text($0) }
                }.pickerStyle(.segmented).labelsHidden().fixedSize()
                TextField("搜索当前文件夹", text: $search)
            }
            if loading { ProgressView().controlSize(.small) }
            else if !error.isEmpty { Text(error).foregroundStyle(.secondary).textSelection(.enabled) }
            else if visible.isEmpty { Text("当前没有匹配的项目。").foregroundStyle(.secondary) }
            List(visible) { file in
                HStack {
                    if file.directory && file.browsable {
                        Button { navigate(file.url) } label: { Label(file.url.lastPathComponent, systemImage: "folder") }
                            .buttonStyle(.borderless)
                    } else {
                        Toggle(isOn: Binding(get: { picked.contains(file.id) }, set: { value in
                            if value { picked.insert(file.id) } else { picked.remove(file.id) }
                        })) { Text(file.url.lastPathComponent) }.toggleStyle(.checkbox)
                            .disabled(!file.removable || model.isKept(file.url.path))
                    }
                    Spacer()
                    if model.isKept(file.url.path) { Text("已保留").font(.caption) }
                    if !file.directory { Text(size(file.bytes)).monospacedDigit() }
                }.contextMenu {
                    if !file.directory { Button("快速查看") { preview = file.url } }
                    Button("在 Finder 中显示") { NSWorkspace.shared.activateFileViewerSelecting([file.url]) }
                    Button(model.keptPaths.contains(file.url.path) ? "取消保留" : "始终保留") {
                        model.setKept(!model.keptPaths.contains(file.url.path), path: file.url.path)
                    }
                }
            }
            HStack {
                Text("已选 " + String(selected.count) + " 项 · " + size(selected.reduce(0) { $0 + $1.bytes }))
                Spacer()
                Button("复核所选文件…") { review = PersonalReview(entries: selected) }.disabled(selected.isEmpty)
            }
            if !result.isEmpty { Text(result).font(.caption).textSelection(.enabled) }
        }.padding().disabled(applying).quickLookPreview($preview)
        .task(id: refresh) {
            let location = folder
            let task = Task.detached(priority: .utility) { try PersonalFile.list(at: location, home: home) }
            do {
                let rows = try await task.value
                guard !Task.isCancelled else { return }
                files = rows; error = ""
            } catch {
                guard !Task.isCancelled else { return }
                files = []; self.error = "无法读取此文件夹。请检查 macOS 文件访问权限。 " + error.localizedDescription
            }
            loading = false
        }.sheet(item: $review) { list in
            VStack(alignment: .leading, spacing: 12) {
                Text("复核所选文件").font(.title2)
                Text("确认后可在废纸篓放回。同步文件夹中的更改可能同步到其他设备。").font(.callout)
                List(list.entries) { file in
                    VStack(alignment: .leading) {
                        Text(file.url.path).textSelection(.enabled)
                        Text(size(file.bytes) + " · " + file.modified.formatted()).font(.caption)
                    }
                }
                HStack {
                    Button("取消") { review = nil }
                    Spacer()
                    Button("移入废纸篓") { apply(list.entries) }
                }
            }.padding().frame(width: 520, height: 340)
        }
    }

    private func navigate(_ location: URL) {
        picked = []; search = ""; filter = "全部"; files = []; error = ""; loading = true
        nested = location; refresh = UUID()
    }

    private func apply(_ entries: [PersonalFile]) {
        guard !applying else { return }
        applying = true; review = nil
        Task { @MainActor in
            var moved = 0
            var skipped: [String] = []
            for file in entries {
                do {
                    guard !model.isKept(file.url.path) else { throw CocoaError(.fileWriteNoPermission) }
                    _ = try await Task.detached(priority: .utility) { try file.trash(home: home) }.value
                    moved += 1
                } catch { skipped.append(file.url.lastPathComponent) }
            }
            result = "已移入废纸篓 " + String(moved) + " 项"
            if !skipped.isEmpty { result += "。已跳过：" + skipped.joined(separator: "、") }
            picked = []; applying = false; refresh = UUID()
        }
    }
}
