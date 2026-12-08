import CoreGraphics
import Foundation

struct ScreenshotHistoryEntry {
    let id: UUID
    let region: ScreenRegion
    let image: CGImage
    let displaySnapshot: CGImage?
    let capturedAt: Date
}

@MainActor final class ScreenshotHistory {
    static let shared = ScreenshotHistory()

    private(set) var entries: [ScreenshotHistoryEntry] = []
    private let capacity: Int

    init(capacity: Int = 20) {
        self.capacity = max(1, capacity)
    }

    func record(region: ScreenRegion, image: CGImage, displaySnapshot: CGImage? = nil, date: Date = Date()) {
        let entry = ScreenshotHistoryEntry(
            id: UUID(), region: region, image: image, displaySnapshot: displaySnapshot, capturedAt: date
        )
        entries.append(entry)
        if entries.count > capacity {
            entries.removeFirst(entries.count - capacity)
        }
    }

    func entry(at index: Int) -> ScreenshotHistoryEntry? {
        guard entries.indices.contains(index) else { return nil }
        return entries[index]
    }

    var latest: ScreenshotHistoryEntry? { entries.last }
    var count: Int { entries.count }

    func clear() { entries.removeAll() }
}
