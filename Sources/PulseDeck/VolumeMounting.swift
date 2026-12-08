import DiskArbitration
import Foundation
import IOKit
import SwiftUI

struct UnmountedVolume: Identifiable, Sendable {
    let id: UInt64
    let name: String
    let device: String
}

actor VolumeMounting {
    static let shared = VolumeMounting()

    enum Failure: LocalizedError {
        case unavailable, volumeChanged, alreadyMounting
        case rejected(String?, DAReturn)

        var errorDescription: String? {
            switch self {
            case .unavailable: "Disk Arbitration is unavailable."
            case .volumeChanged: "The volume is no longer available to mount."
            case .alreadyMounting: "This volume is already being mounted."
            case .rejected(let message, let status):
                message ?? "macOS could not mount the volume (error \(status))."
            }
        }
    }

    private let session: DASession?
    private let queue = DispatchQueue(label: "PulseDeck.volume-mounting")
    private var pending: Set<UInt64> = []

    init() {
        session = DASessionCreate(kCFAllocatorDefault)
        if let session { DASessionSetDispatchQueue(session, queue) }
    }

    func candidates() -> [UnmountedVolume] {
        guard let session else { return [] }
        var iterator: io_iterator_t = 0
        guard IOServiceGetMatchingServices(kIOMainPortDefault, IOServiceMatching("IOMedia"), &iterator) == KERN_SUCCESS else {
            return []
        }
        defer { IOObjectRelease(iterator) }
        var volumes: [UnmountedVolume] = []
        while case let media = IOIteratorNext(iterator), media != IO_OBJECT_NULL {
            defer { IOObjectRelease(media) }
            var id: UInt64 = 0
            guard IORegistryEntryGetRegistryEntryID(media, &id) == KERN_SUCCESS,
                  let disk = DADiskCreateFromIOMedia(kCFAllocatorDefault, session, media),
                  let volume = candidate(for: disk, id: id) else { continue }
            volumes.append(volume)
        }
        return volumes.sorted { first, second in
            let order = first.name.localizedStandardCompare(second.name)
            return order == .orderedSame ? first.device < second.device : order == .orderedAscending
        }
    }

    func mount(_ volume: UnmountedVolume) async throws {
        guard let session else { throw Failure.unavailable }
        guard pending.insert(volume.id).inserted else { throw Failure.alreadyMounting }
        defer { pending.remove(volume.id) }

        let media = IOServiceGetMatchingService(kIOMainPortDefault, IORegistryEntryIDMatching(volume.id))
        guard media != IO_OBJECT_NULL else { throw Failure.volumeChanged }
        defer { IOObjectRelease(media) }
        guard let disk = DADiskCreateFromIOMedia(kCFAllocatorDefault, session, media),
              let current = candidate(for: disk, id: volume.id),
              current.device == volume.device else { throw Failure.volumeChanged }

        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            let completion = MountCompletion(continuation)
            let context = Unmanaged.passRetained(completion).toOpaque()
            DADiskMount(disk, nil, DADiskMountOptions(kDADiskMountOptionDefault), { _, dissenter, context in
                guard let context else { return }
                let completion = Unmanaged<MountCompletion>.fromOpaque(context).takeRetainedValue()
                if let dissenter {
                    let message = DADissenterGetStatusString(dissenter).map { $0 as String }
                    completion.continuation.resume(throwing: Failure.rejected(message, DADissenterGetStatus(dissenter)))
                } else {
                    completion.continuation.resume()
                }
            }, context)
        }
    }

    private func candidate(for disk: DADisk, id: UInt64) -> UnmountedVolume? {
        guard let values = DADiskCopyDescription(disk) as? [String: Any],
              values[kDADiskDescriptionVolumePathKey as String] == nil,
              values[kDADiskDescriptionVolumeMountableKey as String] as? Bool == true,
              let device = values[kDADiskDescriptionMediaBSDNameKey as String] as? String else { return nil }
        let internalDevice = values[kDADiskDescriptionDeviceInternalKey as String] as? Bool
        let removable = values[kDADiskDescriptionMediaRemovableKey as String] as? Bool == true
        let ejectable = values[kDADiskDescriptionMediaEjectableKey as String] as? Bool == true
        guard internalDevice == false || (internalDevice == nil && (removable || ejectable)) else { return nil }
        let name = values[kDADiskDescriptionVolumeNameKey as String] as? String ?? device
        return UnmountedVolume(id: id, name: name, device: device)
    }

    private final class MountCompletion {
        let continuation: CheckedContinuation<Void, Error>

        init(_ continuation: CheckedContinuation<Void, Error>) {
            self.continuation = continuation
        }
    }
}

@MainActor struct UnmountedVolumeList: View {
    @State private var volumes: [UnmountedVolume] = []
    @State private var pending: Set<UInt64> = []
    @State private var failureMessage = ""
    @State private var showFailure = false

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if !volumes.isEmpty {
                Text("Available to mount").font(.subheadline.weight(.semibold))
                ForEach(volumes) { volume in
                    HStack {
                        Text(volume.name)
                        Spacer()
                        Button("Mount") { mount(volume) }
                            .disabled(pending.contains(volume.id))
                            .accessibilityLabel("Mount " + volume.name)
                    }
                    .help(volume.device)
                }
            }
        }
        .task {
            while !Task.isCancelled {
                volumes = await VolumeMounting.shared.candidates()
                do { try await Task.sleep(for: .seconds(3)) } catch { break }
            }
        }
        .alert("Couldn’t mount volume", isPresented: $showFailure) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(failureMessage)
        }
    }

    private func mount(_ volume: UnmountedVolume) {
        pending.insert(volume.id)
        Task {
            defer { pending.remove(volume.id) }
            do {
                try await VolumeMounting.shared.mount(volume)
            } catch {
                failureMessage = error.localizedDescription
                showFailure = true
            }
            volumes = await VolumeMounting.shared.candidates()
        }
    }
}
