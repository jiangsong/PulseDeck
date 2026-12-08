import CryptoKit
import Darwin
import DiskArbitration
import Foundation

extension Volume {
    func finderURL(in mounts: [MountedFilesystem]) -> URL? {
        guard let mountIdentity, mounts.contains(where: { $0.path == id && $0.mountIdentity == mountIdentity }) else {
            return nil
        }
        return URL(fileURLWithPath: id, isDirectory: true)
    }
}

struct MountedFilesystem {
    let path: String
    let source: String
    let type: String
    let flags: UInt32
    let blockSize: UInt32
    let blocks: UInt64
    let availableBlocks: UInt64
    var mountIdentity: Data? = nil

    var isLocal: Bool { flags & UInt32(MNT_LOCAL) != 0 }

    static func visible(includeHidden: Bool = false) -> [Self] {
        // Read the kernel's mount table without waiting for any remote server.
        let count = Int(getfsstat(nil, 0, MNT_NOWAIT))
        guard count > 0 else { return [] }
        var rows = Array(repeating: statfs(), count: count + 8)
        let filled = rows.withUnsafeMutableBufferPointer {
            Int(getfsstat($0.baseAddress, Int32($0.count * MemoryLayout<statfs>.stride), MNT_NOWAIT))
        }
        guard filled > 0 else { return [] }
        return rows.prefix(filled).compactMap { row in
            let path = string(row.f_mntonname)
            let type = string(row.f_fstypename)
            guard path.hasPrefix("/"), includeHidden || (type != "autofs" && row.f_flags & UInt32(MNT_DONTBROWSE) == 0) else { return nil }
            return Self(path: path, source: string(row.f_mntfromname), type: type, flags: row.f_flags,
                        blockSize: row.f_bsize, blocks: row.f_blocks, availableBlocks: row.f_bavail,
                        mountIdentity: withUnsafeBytes(of: row.f_fsid) { Data($0) })
        }
    }

    private static func string<T>(_ buffer: T) -> String {
        withUnsafeBytes(of: buffer) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }
    }

    var networkVolume: Volume? {
        let total = blocks.multipliedReportingOverflow(by: UInt64(blockSize))
        guard !isLocal, !total.overflow, total.partialValue > 0,
              let capacity = Int64(exactly: total.partialValue), availableBlocks <= UInt64(Int64.max) else { return nil }
        let available = Int64(min(blocks, availableBlocks) * UInt64(blockSize))
        let name = (path as NSString).lastPathComponent
        let key = type + "\u{0}" + networkLocation
        let digest = SHA256.hash(data: Data(key.utf8)).map { String(format: "%02x", $0) }.joined()
        return Volume(id: path, name: name, capacity: capacity, free: available,
                      networkID: digest, mountIdentity: mountIdentity)
    }

    private var networkLocation: String {
        let address = source.hasPrefix("//") ? "smb:" + source : source
        if var parts = URLComponents(string: address), let host = parts.host {
            parts.host = host.lowercased()
            parts.user = nil
            parts.password = nil
            parts.query = nil
            parts.fragment = nil
            if let canonical = parts.string { return canonical }
        }
        return source.isEmpty ? path : source
    }
}

struct VolumeMediaSampler {
    private struct Mount: Hashable {
        let path: String
        let source: String
        let identity: Data?
    }

    private let session = DASessionCreate(nil)
    private var virtualByMount: [Mount: Bool] = [:]

    mutating func sample(_ mounts: [MountedFilesystem]) -> [String: Bool] {
        var current: [Mount: Bool] = [:]
        var byPath: [String: Bool] = [:]
        for mount in mounts where mount.isLocal && mount.type != "zfs" {
            let key = Mount(path: mount.path, source: mount.source, identity: mount.mountIdentity)
            guard let isVirtual = virtualByMount[key] ?? virtualMedia(mount) else { continue }
            current[key] = isVirtual
            byPath[mount.path] = isVirtual
        }
        virtualByMount = current
        return byPath
    }

    private func virtualMedia(_ mount: MountedFilesystem) -> Bool? {
        guard let session, mount.source.hasPrefix("/dev/"),
              let disk = mount.source.withCString({ DADiskCreateFromBSDName(nil, session, $0) }),
              let values = DADiskCopyDescription(disk) as? [String: Any] else { return nil }
        let model = values[kDADiskDescriptionDeviceModelKey as String] as? String
        let connection = values[kDADiskDescriptionDeviceProtocolKey as String] as? String
        if model == "Disk Image" || connection == "Virtual Interface" { return true }
        return connection == nil ? nil : false
    }
}

final class NetworkCapacityRefresh {
    private let lock = NSLock()
    private let queue = DispatchQueue(label: "PulseDeck.network-volume-capacity", qos: .utility, attributes: .concurrent)
    private var active: Set<String> = []
    private var retryAfter: [String: TimeInterval] = [:]

    func request(_ mounts: [MountedFilesystem]) {
        let paths = mounts.filter { !$0.isLocal }.map(\.path)
        let now = ProcessInfo.processInfo.systemUptime
        lock.lock()
        defer { lock.unlock() }
        let mounted = Set(paths)
        retryAfter = retryAfter.filter { mounted.contains($0.key) }
        for path in paths {
            // A slow share may block its refresh. The telemetry queue only reads the mount cache.
            guard active.count < 4 else { break }
            guard !active.contains(path), retryAfter[path, default: 0] <= now else { continue }
            active.insert(path)
            queue.async { [self] in
                var result = statfs()
                _ = path.withCString { statfs($0, &result) }
                lock.lock()
                retryAfter[path] = ProcessInfo.processInfo.systemUptime + 30
                active.remove(path)
                lock.unlock()
            }
        }
    }
}
