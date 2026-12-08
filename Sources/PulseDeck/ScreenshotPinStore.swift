import AppKit
import CoreGraphics
import Foundation
import ImageIO

struct PersistedPinRecord: Codable, Equatable {
    let id: UUID
    var group: String?
    var frameX: Double
    var frameY: Double
    var frameWidth: Double
    var frameHeight: Double
    var actualWidth: Double
    var actualHeight: Double
    var opacity: Double
    var visible: Bool
    var isThumbnail: Bool
    var preThumbnailX: Double?
    var preThumbnailY: Double?
    var preThumbnailWidth: Double?
    var preThumbnailHeight: Double?
    var grayscale: Bool
    var inverted: Bool
    var showShadow: Bool
    var showBorder: Bool

    var frame: CGRect {
        CGRect(x: frameX, y: frameY, width: frameWidth, height: frameHeight)
    }

    var actualSize: CGSize {
        CGSize(width: actualWidth, height: actualHeight)
    }

    var preThumbnailFrame: CGRect? {
        guard let x = preThumbnailX, let y = preThumbnailY,
              let w = preThumbnailWidth, let h = preThumbnailHeight else { return nil }
        return CGRect(x: x, y: y, width: w, height: h)
    }
}

struct PersistedPinSnapshot {
    let record: PersistedPinRecord
    let image: CGImage
}

final class ScreenshotPinStore {
    static let defaultDirectory: URL = {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.homeDirectoryForCurrentUser
        return base.appendingPathComponent("PulseDeck/PinnedImages", isDirectory: true)
    }()

    private let directory: URL
    private let manifestURL: URL

    init(directory: URL = ScreenshotPinStore.defaultDirectory) {
        self.directory = directory
        self.manifestURL = directory.appendingPathComponent("manifest.json")
    }

    func save(_ snapshots: [PersistedPinSnapshot]) throws {
        let files = FileManager.default
        try files.createDirectory(at: directory, withIntermediateDirectories: true)
        let activeIDs = Set(snapshots.map { $0.record.id.uuidString })

        for snapshot in snapshots {
            let imageURL = directory.appendingPathComponent("\(snapshot.record.id.uuidString).png")
            let data = try ImageTextRecognition.pngData(from: snapshot.image)
            try data.write(to: imageURL, options: .atomic)
        }

        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let manifestData = try encoder.encode(snapshots.map(\.record))
        try manifestData.write(to: manifestURL, options: .atomic)

        // Remove stale PNG files that are no longer pinned
        if let contents = try? files.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil) {
            for url in contents where url.pathExtension.lowercased() == "png" {
                let stem = url.deletingPathExtension().lastPathComponent
                if !activeIDs.contains(stem) {
                    try? files.removeItem(at: url)
                }
            }
        }
    }

    func load() -> [PersistedPinSnapshot] {
        guard let data = try? Data(contentsOf: manifestURL),
              let records = try? JSONDecoder().decode([PersistedPinRecord].self, from: data) else {
            return []
        }
        return records.compactMap { record in
            let imageURL = directory.appendingPathComponent("\(record.id.uuidString).png")
            guard let source = CGImageSourceCreateWithURL(imageURL as CFURL, nil),
                  let image = CGImageSourceCreateImageAtIndex(source, 0, nil) else {
                return nil
            }
            return PersistedPinSnapshot(record: record, image: image)
        }
    }

    func clear() {
        try? FileManager.default.removeItem(at: directory)
    }
}
