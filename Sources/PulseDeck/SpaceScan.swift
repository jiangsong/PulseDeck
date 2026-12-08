import CryptoKit
import Darwin
import Foundation

struct SpaceEntry: Identifiable, Codable, Equatable {
    let path: String
    let device: UInt64
    let inode: UInt64
    var allocated: Int64 = 0
    var createdBytes: Int64?
    var createdByHour: [Int: Int64]?
    var newest: TimeInterval = 0
    var fingerprint = ""
    var complete = true
    var protected = false
    var directory = false
    var id: String { path }
}

struct SpaceScanResult {
    let entries: [SpaceEntry]
    let complete: Bool
    var limited = false
}

enum SpaceScan {
    private static let sourceExtensions: Set<String> = ["swift", "py", "rs", "go", "c", "h", "cpp", "js", "ts", "java", "key", "pem"]

    private struct Identity: Hashable {
        let device: dev_t
        let inode: ino_t
    }

    private struct Budget {
        var remaining: Int
        let createdSince: TimeInterval?
        let deadline: TimeInterval
        var timedOut: Bool { Task.isCancelled || ProcessInfo.processInfo.systemUptime >= deadline }
        var exhausted: Bool { remaining <= 0 || timedOut }
    }

    static let protectedNames: Set<String> = [
        ".git", ".svn", ".hg", ".codex", ".claude", ".cursor", ".ssh", ".gnupg",
        "package.swift", "package.json", "cargo.toml", "pyproject.toml", "go.mod", "cmakelists.txt",
        "sessions", "worktrees", "credentials", ".env", ".trash"
    ]

    static func scan(_ root: URL, limit: Int = 250_000, seconds: TimeInterval = 12, mountPaths: [String]? = nil, createdSince: Date? = nil, excludingChildren: Set<String> = []) -> SpaceScanResult {
        var seen = Set<Identity>()
        var budget = Budget(remaining: limit, createdSince: createdSince?.timeIntervalSince1970, deadline: ProcessInfo.processInfo.systemUptime + seconds)
        var entries: [SpaceEntry] = []
        let fd = open(root.path, O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW)
        guard fd >= 0 else { return SpaceScanResult(entries: [], complete: false) }
        defer { close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0 else { return SpaceScanResult(entries: [], complete: false) }
        // fstatat can itself block when a child is an unresponsive mount. Compare the
        // kernel's cached mount paths before making any syscall against that child.
        var physical = [CChar](repeating: 0, count: Int(MAXPATHLEN))
        guard fcntl(fd, F_GETPATH, &physical) == 0 else { return SpaceScanResult(entries: [], complete: false) }
        let rootPath = String(cString: physical)
        let prefix = rootPath == "/" ? "/" : rootPath + "/"
        let mounts = mountPaths ?? MountedFilesystem.visible(includeHidden: true).map(\.path)
        let boundaries = Set(mounts.filter { $0 != rootPath && $0.hasPrefix(prefix) }.map { String($0.dropFirst(prefix.count)) })
        var complete = true
        let names = children(fd, budget: &budget, complete: &complete)
        for name in names where !excludingChildren.contains(name) {
            guard !budget.timedOut else { complete = false; break }
            var entry = SpaceEntry(path: root.appendingPathComponent(name).path, device: 0, inode: 0)
            var digest = SHA256()
            visit(parent: fd, name: name, relative: name, boundaries: boundaries, rootDevice: info.st_dev, depth: 0, entry: &entry,
                  digest: &digest, seen: &seen, budget: &budget)
            if createdSince == nil { entry.fingerprint = Data(digest.finalize()).base64EncodedString() }
            complete = complete && entry.complete
            entries.append(entry)
        }
        var end = stat()
        if fstat(fd, &end) != 0 || end.st_ctimespec.tv_sec != info.st_ctimespec.tv_sec ||
            end.st_ctimespec.tv_nsec != info.st_ctimespec.tv_nsec { complete = false }
        return SpaceScanResult(entries: entries, complete: complete, limited: budget.exhausted)
    }

    private static func children(_ fd: Int32, budget: inout Budget, complete: inout Bool) -> [String] {
        let duplicate = dup(fd)
        guard duplicate >= 0 else { complete = false; return [] }
        guard let stream = fdopendir(duplicate) else { close(duplicate); complete = false; return [] }
        defer { closedir(stream) }
        var names: [String] = []
        while !budget.exhausted {
            errno = 0
            guard let record = readdir(stream) else {
                if errno != 0 { complete = false }
                return names.sorted()
            }
            let decoded = withUnsafePointer(to: &record.pointee.d_name) {
                String(validatingUTF8: UnsafeRawPointer($0).assumingMemoryBound(to: CChar.self))
            }
            guard let string = decoded else { complete = false; continue }
            if string == "." || string == ".." { continue }
            budget.remaining -= 1
            names.append(string)
        }
        complete = false
        return names.sorted()
    }

    private static func visit(parent: Int32, name: String, relative: String, boundaries: Set<String>, rootDevice: dev_t, depth: Int,
                              entry: inout SpaceEntry, digest: inout SHA256, seen: inout Set<Identity>,
                              budget: inout Budget) {
        if boundaries.contains(relative) {
            entry.protected = true
            entry.complete = false
            return
        }
        var s = stat()
        guard fstatat(parent, name, &s, AT_SYMLINK_NOFOLLOW) == 0 else { entry.complete = false; return }
        let type = s.st_mode & S_IFMT
        if depth == 0 {
            entry = SpaceEntry(path: entry.path, device: UInt64(UInt32(bitPattern: s.st_dev)), inode: s.st_ino)
            entry.directory = type == S_IFDIR
        }
        let stamp = Double(s.st_mtimespec.tv_sec) + Double(s.st_mtimespec.tv_nsec) / 1e9
        entry.newest = max(entry.newest, stamp)
        if budget.createdSince == nil { digest.update(data: Data("\(name.utf8.count):\(name):\(s.st_dev):\(s.st_ino):\(s.st_mode):\(s.st_size):\(s.st_ctimespec.tv_sec):\(s.st_ctimespec.tv_nsec);".utf8)) }
        guard s.st_dev == rootDevice else { entry.protected = true; return }
        if (budget.createdSince != nil && s.st_nlink == 1) || seen.insert(Identity(device: s.st_dev, inode: s.st_ino)).inserted {
            let bytes = Int64(s.st_blocks) * 512
            entry.allocated += bytes
            if let start = budget.createdSince, type == S_IFREG,
               Double(s.st_birthtimespec.tv_sec) + Double(s.st_birthtimespec.tv_nsec) / 1e9 >= start {
                entry.createdBytes = (entry.createdBytes ?? 0) + bytes
                if entry.createdByHour == nil { entry.createdByHour = [:] }
                entry.createdByHour?[s.st_birthtimespec.tv_sec / 3600, default: 0] += bytes
            }
        }
        let lower = name.lowercased()
        if sourceExtensions.contains((lower as NSString).pathExtension) { entry.protected = true }
        if protectedNames.contains(lower) || lower.hasSuffix(".app") || lower.hasSuffix(".xcarchive")
            || s.st_uid != getuid() || (type != S_IFREG && type != S_IFDIR) {
            entry.protected = true
        }
        guard type == S_IFDIR else { return }
        guard depth < 100, !budget.exhausted else { entry.complete = false; return }
        let fd = openat(parent, name, O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW)
        guard fd >= 0 else { entry.complete = false; return }
        defer { close(fd) }
        var opened = stat()
        guard fstat(fd, &opened) == 0, opened.st_dev == s.st_dev, opened.st_ino == s.st_ino else {
            entry.complete = false
            return
        }
        let names = children(fd, budget: &budget, complete: &entry.complete)
        for child in names {
            guard !budget.timedOut else { entry.complete = false; break }
            visit(parent: fd, name: child, relative: boundaries.isEmpty ? child : relative + "/" + child, boundaries: boundaries, rootDevice: rootDevice, depth: depth + 1, entry: &entry,
                  digest: &digest, seen: &seen, budget: &budget)
        }
        var after = stat()
        if fstat(fd, &after) != 0 || after.st_ctimespec.tv_sec != opened.st_ctimespec.tv_sec ||
            after.st_ctimespec.tv_nsec != opened.st_ctimespec.tv_nsec { entry.complete = false }
    }
}
