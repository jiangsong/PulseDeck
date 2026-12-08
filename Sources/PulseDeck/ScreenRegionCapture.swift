import AppKit
import CoreImage
import ScreenCaptureKit

enum CaptureAspect: String, CaseIterable {
    case square = "1:1", standard = "4:3", widescreen = "16:9"

    var units: CGSize {
        switch self {
        case .square: return CGSize(width: 1, height: 1)
        case .standard: return CGSize(width: 4, height: 3)
        case .widescreen: return CGSize(width: 16, height: 9)
        }
    }
}

enum CaptureCompletionAction: Equatable {
    case preview
    case edit
    case pin
    case copy
    case quickSave
    case ocrClipboard
}

enum ScreenPickOutcome {
    case region(ScreenRegion, snapshot: CGImage?, action: CaptureCompletionAction)
    case colorCopied(PixelColor, ColorCopyFormat)
}

struct DetectedWindow: Equatable {
    let windowID: CGWindowID
    let frame: CGRect // Display-local top-left coordinates (flipped)
    let ownerName: String
    let title: String
}

enum ScreenWindowDetector {
    static func windows(for screen: NSScreen, excludingPID: pid_t = ProcessInfo.processInfo.processIdentifier) -> [DetectedWindow] {
        guard let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] else {
            return []
        }
        guard let primaryHeight = NSScreen.screens.first(where: { $0.frame.origin == .zero })?.frame.height ?? NSScreen.screens.first?.frame.height else {
            return []
        }
        // Convert AppKit screen frame (bottom-left global) to Quartz global top-left coordinates.
        let screenQuartz = CGRect(
            x: screen.frame.minX,
            y: primaryHeight - screen.frame.maxY,
            width: screen.frame.width,
            height: screen.frame.height
        )
        let localBounds = CGRect(origin: .zero, size: screen.frame.size)
        var detected: [DetectedWindow] = []
        for entry in list {
            guard let pid = entry[kCGWindowOwnerPID as String] as? pid_t, pid != excludingPID else { continue }
            let layer = entry[kCGWindowLayer as String] as? Int ?? 0
            // Include standard app windows, floating panels, and popups; skip desktop wallpaper/status chrome above menus.
            guard layer >= 0 && layer < Int(CGWindowLevelForKey(.screenSaverWindow)) else { continue }
            let alpha = entry[kCGWindowAlpha as String] as? Double ?? 1
            guard alpha > 0.05 else { continue }
            guard let boundsDict = entry[kCGWindowBounds as String] as? [String: Any],
                  let bounds = CGRect(dictionaryRepresentation: boundsDict as CFDictionary),
                  bounds.width >= 20, bounds.height >= 20 else { continue }
            let clipped = bounds.intersection(screenQuartz)
            guard !clipped.isNull, clipped.width >= 20, clipped.height >= 20 else { continue }
            let local = CGRect(
                x: clipped.minX - screenQuartz.minX,
                y: clipped.minY - screenQuartz.minY,
                width: clipped.width,
                height: clipped.height
            ).intersection(localBounds).integral
            guard local.width >= 20, local.height >= 20 else { continue }
            let id = (entry[kCGWindowNumber as String] as? NSNumber)?.uint32Value ?? 0
            let owner = entry[kCGWindowOwnerName as String] as? String ?? ""
            let title = entry[kCGWindowName as String] as? String ?? ""
            detected.append(DetectedWindow(windowID: id, frame: local, ownerName: owner, title: title))
        }
        return detected
    }

    static func hitTest(at point: CGPoint, in windows: [DetectedWindow]) -> DetectedWindow? {
        windows.first { $0.frame.contains(point) }
    }
}

struct ScreenRegion: Equatable {
    let displayID: CGDirectDisplayID
    let rect: CGRect
    let scale: CGFloat

    func windowFrame(on screen: CGRect) -> CGRect {
        CGRect(x: screen.minX + rect.minX, y: screen.maxY - rect.maxY,
               width: rect.width, height: rect.height)
    }

    static func rectangle(from start: CGPoint, to end: CGPoint, in bounds: CGRect,
                          aspect: CaptureAspect? = nil) -> CGRect? {
        if let aspect {
            let origin = CGPoint(x: floor(start.x), y: floor(start.y))
            let units = aspect.units
            let left = end.x < start.x, up = end.y < start.y
            let maxWidth = left ? origin.x - bounds.minX : bounds.maxX - origin.x
            let maxHeight = up ? origin.y - bounds.minY : bounds.maxY - origin.y
            let desired = max(abs(end.x - origin.x) / units.width, abs(end.y - origin.y) / units.height)
            let multiple = floor(min(desired, maxWidth / units.width, maxHeight / units.height))
            let width = multiple * units.width, height = multiple * units.height
            guard width >= 2, height >= 2 else { return nil }
            return CGRect(x: origin.x - (left ? width : 0), y: origin.y - (up ? height : 0), width: width, height: height)
        }
        let drag = CGRect(x: min(start.x, end.x), y: min(start.y, end.y),
                          width: abs(end.x - start.x), height: abs(end.y - start.y)).intersection(bounds)
        guard drag.width >= 2, drag.height >= 2 else { return nil }
        return drag.integral.intersection(bounds)
    }

    static func nudged(_ rect: CGRect, dx: CGFloat = 0, dy: CGFloat = 0,
                       dw: CGFloat = 0, dh: CGFloat = 0, in bounds: CGRect) -> CGRect {
        let minSize: CGFloat = 2
        let width = min(bounds.width, max(minSize, rect.width + dw))
        let height = min(bounds.height, max(minSize, rect.height + dh))
        let x = min(max(rect.minX + dx, bounds.minX), bounds.maxX - width)
        let y = min(max(rect.minY + dy, bounds.minY), bounds.maxY - height)
        return CGRect(x: x, y: y, width: width, height: height).integral.intersection(bounds)
    }
}

struct CapturedScreenshot {
    let image: CGImage
    let frame: CGRect
    let region: ScreenRegion
    var action: CaptureCompletionAction = .preview
    var displaySnapshot: CGImage? = nil
}

enum ScreenRegionCapture {
    enum Failure: LocalizedError {
        case permission, display, noFrame

        var errorDescription: String? {
            switch self {
            case .permission:
                return String(localized: "Allow PulseDeck in System Settings → Privacy & Security → Screen & System Audio Recording, then reopen PulseDeck.")
            case .display:
                return String(localized: "The selected display is no longer available. Try taking the screenshot again.")
            case .noFrame:
                return String(localized: "macOS did not return an image of the selected area. Try taking the screenshot again.")
            }
        }
    }

    @MainActor static func capture(aspect: CaptureAspect? = nil,
                                   preferences: ScreenshotPreferences = .load(),
                                   defaultAction: CaptureCompletionAction = .preview,
                                   delaySeconds: Int? = nil) async throws -> CapturedScreenshot? {
        guard CGPreflightScreenCaptureAccess() || CGRequestScreenCaptureAccess() else { throw Failure.permission }
        let delay = delaySeconds ?? preferences.captureDelaySeconds
        if delay > 0 {
            try await Task.sleep(for: .seconds(delay))
            try Task.checkCancellation()
        }
        let snapshots: [CGDirectDisplayID: CGImage]
        if preferences.freezeScreenOnCapture {
            snapshots = (try? await captureDisplaySnapshots(includeCursor: preferences.includeCursor)) ?? [:]
        } else {
            snapshots = [:]
        }
        try Task.checkCancellation()

        let outcome = try await ScreenRegionPicker(
            aspect: aspect,
            snapshots: snapshots,
            preferences: preferences,
            defaultAction: defaultAction
        ).pick()
        try Task.checkCancellation()

        switch outcome {
        case .colorCopied:
            return nil
        case let .region(region, snapshot, action):
            let display = try screen(containing: region)
            let current = ScreenRegion(displayID: region.displayID, rect: region.rect, scale: display.backingScaleFactor)
            let image: CGImage
            if let snapshot, let cropped = crop(snapshot, to: current) {
                image = cropped
            } else {
                image = try await capture(current, includeCursor: preferences.includeCursor)
            }
            let screenshot = CapturedScreenshot(
                image: image,
                frame: current.windowFrame(on: display.frame),
                region: current,
                action: action,
                displaySnapshot: snapshot
            )
            ScreenshotHistory.shared.record(region: current, image: image, displaySnapshot: snapshot)
            return screenshot
        }
    }

    @MainActor static func captureFullScreen(preferences: ScreenshotPreferences = .load(),
                                             action: CaptureCompletionAction = .preview) async throws -> CapturedScreenshot {
        guard CGPreflightScreenCaptureAccess() || CGRequestScreenCaptureAccess() else { throw Failure.permission }
        let cursor = NSEvent.mouseLocation
        guard let screen = NSScreen.screens.first(where: { $0.frame.contains(cursor) }) ?? NSScreen.main ?? NSScreen.screens.first,
              let displayID = (screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value else {
            throw Failure.display
        }
        let region = ScreenRegion(displayID: displayID, rect: CGRect(origin: .zero, size: screen.frame.size),
                                  scale: screen.backingScaleFactor)
        let image = try await capture(region, includeCursor: preferences.includeCursor)
        let screenshot = CapturedScreenshot(
            image: image, frame: region.windowFrame(on: screen.frame),
            region: region, action: action, displaySnapshot: image
        )
        ScreenshotHistory.shared.record(region: region, image: image, displaySnapshot: image)
        return screenshot
    }

    @MainActor static func repeatCapture(_ region: ScreenRegion,
                                         preferences: ScreenshotPreferences = .load(),
                                         action: CaptureCompletionAction = .preview) async throws -> CapturedScreenshot {
        let display = try screen(containing: region)
        let current = ScreenRegion(displayID: region.displayID, rect: region.rect, scale: display.backingScaleFactor)
        let image = try await capture(current, includeCursor: preferences.includeCursor)
        let frame = try screen(containing: current).frame
        let screenshot = CapturedScreenshot(image: image, frame: current.windowFrame(on: frame), region: current, action: action)
        ScreenshotHistory.shared.record(region: current, image: image)
        return screenshot
    }

    static func crop(_ snapshot: CGImage, to region: ScreenRegion) -> CGImage? {
        let pixelRect = CGRect(
            x: (region.rect.minX * region.scale).rounded(),
            y: (region.rect.minY * region.scale).rounded(),
            width: max(1, (region.rect.width * region.scale).rounded()),
            height: max(1, (region.rect.height * region.scale).rounded())
        ).intersection(CGRect(x: 0, y: 0, width: snapshot.width, height: snapshot.height))
        guard !pixelRect.isNull, pixelRect.width >= 1, pixelRect.height >= 1 else { return nil }
        return snapshot.cropping(to: pixelRect)
    }

    @MainActor static func captureDisplaySnapshots(includeCursor: Bool = false) async throws -> [CGDirectDisplayID: CGImage] {
        guard CGPreflightScreenCaptureAccess() else { throw Failure.permission }
        let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
        let ownApplications = content.applications.filter { $0.processID == ProcessInfo.processInfo.processIdentifier }
        var snapshots: [CGDirectDisplayID: CGImage] = [:]
        for screen in NSScreen.screens {
            guard let id = (screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value,
                  let display = content.displays.first(where: { $0.displayID == id }) else { continue }
            let filter = SCContentFilter(display: display, excludingApplications: ownApplications, exceptingWindows: [])
            let configuration = SCStreamConfiguration()
            configuration.sourceRect = CGRect(origin: .zero, size: screen.frame.size)
            configuration.width = Int((screen.frame.width * screen.backingScaleFactor).rounded(.up))
            configuration.height = Int((screen.frame.height * screen.backingScaleFactor).rounded(.up))
            configuration.showsCursor = includeCursor
            if #available(macOS 14.0, *) {
                configuration.captureResolution = .best
                if let image = try? await SCScreenshotManager.captureImage(contentFilter: filter, configuration: configuration) {
                    snapshots[id] = image
                }
            } else if let image = try? await firstFrame(filter: filter, configuration: configuration) {
                snapshots[id] = image
            }
        }
        return snapshots
    }

    @MainActor private static func screen(containing region: ScreenRegion) throws -> NSScreen {
        guard let screen = NSScreen.screens.first(where: {
            ($0.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value == region.displayID
        }), CGRect(origin: .zero, size: screen.frame.size).contains(region.rect) else { throw Failure.display }
        return screen
    }

    @MainActor static func capture(_ region: ScreenRegion, pixelSize: CGSize? = nil,
                                   includeCursor: Bool = false) async throws -> CGImage {
        guard CGPreflightScreenCaptureAccess() else { throw Failure.permission }
        _ = try screen(containing: region)
        let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
        guard let display = content.displays.first(where: { $0.displayID == region.displayID }) else {
            throw Failure.display
        }
        let ownApplications = content.applications.filter { $0.processID == ProcessInfo.processInfo.processIdentifier }
        let filter = SCContentFilter(display: display, excludingApplications: ownApplications, exceptingWindows: [])
        let configuration = SCStreamConfiguration()
        configuration.sourceRect = region.rect
        configuration.width = Int(pixelSize?.width ?? (region.rect.width * region.scale).rounded(.up))
        configuration.height = Int(pixelSize?.height ?? (region.rect.height * region.scale).rounded(.up))
        configuration.showsCursor = includeCursor
        try Task.checkCancellation()
        if #available(macOS 14.0, *) {
            configuration.captureResolution = .best
            return try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: configuration)
        }
        return try await firstFrame(filter: filter, configuration: configuration)
    }

    @MainActor private static func firstFrame(filter: SCContentFilter, configuration: SCStreamConfiguration) async throws -> CGImage {
        let receiver = FirstScreenFrame()
        let stream = SCStream(filter: filter, configuration: configuration, delegate: receiver)
        try stream.addStreamOutput(receiver, type: .screen, sampleHandlerQueue: DispatchQueue(label: "PulseDeck.Screenshot"))
        try await stream.startCapture()
        do {
            let image = try await withThrowingTaskGroup(of: CGImage.self) { group in
                group.addTask {
                    var frames = receiver.frames.makeAsyncIterator()
                    guard let image = try await frames.next() else { throw Failure.noFrame }
                    return image
                }
                group.addTask {
                    try await Task.sleep(for: .seconds(3))
                    throw Failure.noFrame
                }
                defer { group.cancelAll() }
                guard let image = try await group.next() else { throw Failure.noFrame }
                return image
            }
            try? await stream.stopCapture()
            return image
        } catch {
            try? await stream.stopCapture()
            throw error
        }
    }
}

private final class FirstScreenFrame: NSObject, SCStreamOutput, SCStreamDelegate {
    let frames: AsyncThrowingStream<CGImage, Error>
    private let continuation: AsyncThrowingStream<CGImage, Error>.Continuation
    private let context = CIContext()
    private var sentFrame = false

    override init() {
        (frames, continuation) = AsyncThrowingStream.makeStream(bufferingPolicy: .bufferingNewest(1))
        super.init()
    }

    func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer, of type: SCStreamOutputType) {
        guard type == .screen, !sentFrame,
              let attachments = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: false)
                as? [[SCStreamFrameInfo: Any]],
              attachments.first?[.status] as? Int == SCFrameStatus.complete.rawValue,
              let buffer = sampleBuffer.imageBuffer else { return }
        let image = CIImage(cvPixelBuffer: buffer)
        guard let bitmap = context.createCGImage(image, from: image.extent) else { return }
        sentFrame = true
        continuation.yield(bitmap)
        continuation.finish()
    }

    func stream(_ stream: SCStream, didStopWithError error: Error) {
        continuation.finish(throwing: error)
    }
}
