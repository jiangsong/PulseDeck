import AppKit

actor VolumeEjection {
    static let shared = VolumeEjection()

    enum Failure: LocalizedError {
        case mountChanged, notEjectable

        var errorDescription: String? {
            switch self {
            case .mountChanged: "The volume is no longer mounted at that location."
            case .notEjectable: "macOS does not report this volume as ejectable."
            }
        }
    }

    static func isOffered(for volume: Volume) -> Bool {
        volume.id != "/" && volume.mountIdentity != nil &&
            (volume.isRemovable == true || volume.networkID != nil)
    }

    func eject(_ volume: Volume) throws {
        guard Self.isOffered(for: volume) else { throw Failure.notEjectable }
        guard let mount = MountedFilesystem.visible().first(where: { $0.path == volume.id }),
              mount.mountIdentity == volume.mountIdentity else { throw Failure.mountChanged }
        let url = URL(fileURLWithPath: mount.path, isDirectory: true)
        if mount.isLocal {
            let values = try url.resourceValues(forKeys: [.volumeIsRemovableKey, .volumeIsEjectableKey, .volumeUUIDStringKey])
            guard values.volumeIsRemovable == true || values.volumeIsEjectable == true else {
                throw Failure.notEjectable
            }
            guard volume.uuid == nil || values.volumeUUIDString == volume.uuid else { throw Failure.mountChanged }
        } else {
            guard let expected = volume.networkID, mount.networkVolume?.networkID == expected else {
                throw Failure.mountChanged
            }
        }
        try NSWorkspace.shared.unmountAndEjectDevice(at: url)
    }
}
