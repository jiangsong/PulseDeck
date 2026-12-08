import AppKit
import Combine
import CoreImage
import SwiftUI
import UniformTypeIdentifiers
import VisionKit

enum PinImageTransform {
    private static let ciContext = CIContext()

    static func rotated(_ image: CGImage, clockwise: Bool) -> CGImage? {
        let width = image.height, height = image.width
        let space = image.colorSpace.flatMap { $0.model == .rgb ? $0 : nil } ?? CGColorSpace(name: CGColorSpace.sRGB)!
        guard let context = CGContext(
            data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
            space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else { return nil }
        if clockwise {
            context.translateBy(x: 0, y: CGFloat(height))
            context.rotate(by: -.pi / 2)
        } else {
            context.translateBy(x: CGFloat(width), y: 0)
            context.rotate(by: .pi / 2)
        }
        context.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
        return context.makeImage()
    }

    static func flipped(_ image: CGImage, horizontal: Bool) -> CGImage? {
        let width = image.width, height = image.height
        let space = image.colorSpace.flatMap { $0.model == .rgb ? $0 : nil } ?? CGColorSpace(name: CGColorSpace.sRGB)!
        guard let context = CGContext(
            data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
            space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else { return nil }
        if horizontal {
            context.translateBy(x: CGFloat(width), y: 0)
            context.scaleBy(x: -1, y: 1)
        } else {
            context.translateBy(x: 0, y: CGFloat(height))
            context.scaleBy(x: 1, y: -1)
        }
        context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        return context.makeImage()
    }

    static func applyFilters(_ image: CGImage, grayscale: Bool, inverted: Bool) -> CGImage {
        guard grayscale || inverted else { return image }
        var ci = CIImage(cgImage: image)
        if grayscale, let filter = CIFilter(name: "CIColorControls") {
            filter.setValue(ci, forKey: kCIInputImageKey)
            filter.setValue(0.0, forKey: kCIInputSaturationKey)
            if let out = filter.outputImage { ci = out }
        }
        if inverted, let filter = CIFilter(name: "CIColorInvert") {
            filter.setValue(ci, forKey: kCIInputImageKey)
            if let out = filter.outputImage { ci = out }
        }
        return ciContext.createCGImage(ci, from: ci.extent) ?? image
    }
}

@MainActor final class ScreenshotWindows: ObservableObject {
    static let shared = ScreenshotWindows()
    static let groupsKey = "PulseDeck.ScreenshotPinGroups"

    private var windows: [FloatingScreenshot] = []
    private var manager: ScreenshotPinPanel?
    private var visibilityBeforeSolo: Set<UUID>?
    private var visibilityBeforeHideAll: Set<UUID>?
    private let defaults: UserDefaults
    private let store: ScreenshotPinStore
    private var persistTask: Task<Void, Never>?
    private(set) var lastRegion: ScreenRegion?
    @Published private(set) var pins: [ScreenshotPin] = []
    @Published private(set) var groups: [String]
    @Published private(set) var isSolo = false
    @Published private(set) var allPinsHidden = false

    var hasScreenshot: Bool { !windows.isEmpty }
    var hasClickThroughPins: Bool { windows.contains { $0.isPinned && $0.isClickThrough } }

    init(defaults: UserDefaults = .standard, store: ScreenshotPinStore = ScreenshotPinStore()) {
        self.defaults = defaults
        self.store = store
        groups = defaults.stringArray(forKey: Self.groupsKey) ?? []
    }

    func reloadGroupsFromDefaults() {
        groups = defaults.stringArray(forKey: Self.groupsKey) ?? []
        publishPins()
    }

    func show(_ screenshot: CapturedScreenshot) {
        lastRegion = screenshot.region
        ScreenshotExporter.autoSaveIfEnabled(screenshot.image, scaleFactor: screenshot.region.scale)

        switch screenshot.action {
        case .copy:
            if let data = try? ImageTextRecognition.pngData(from: screenshot.image) {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setData(data, forType: .png)
            }
            return
        case .quickSave:
            _ = try? ScreenshotExporter.quickSave(screenshot.image, scaleFactor: screenshot.region.scale)
            return
        case .ocrClipboard:
            Task { @MainActor in
                await ImageTextWindow.shared.performDirectOCRToClipboard(image: screenshot.image)
            }
            return
        case .pin:
            add(image: screenshot.image, frame: screenshot.frame, pinned: true, region: screenshot.region)
            return
        case .edit:
            for window in windows.filter({ !$0.isPinned && !$0.isEditing }) { window.close() }
            let created = add(image: screenshot.image, frame: screenshot.frame, pinned: false, region: screenshot.region)
            created.startEditingImmediately()
            return
        case .preview:
            for window in windows.filter({ !$0.isPinned && !$0.isEditing }) { window.close() }
            add(image: screenshot.image, frame: screenshot.frame, pinned: false, region: screenshot.region)
        }
    }

    @discardableResult
    func pin(_ image: CGImage, on screen: NSScreen?, frame customFrame: CGRect? = nil) -> UUID {
        let targetScreen = screen ?? NSScreen.main ?? NSScreen.screens.first
        let scale = targetScreen?.backingScaleFactor ?? 1
        let area = targetScreen?.visibleFrame ?? CGRect(x: 0, y: 0, width: 800, height: 600)
        let frame: CGRect
        if let customFrame {
            frame = customFrame
        } else {
            let logicalW = CGFloat(image.width) / scale
            let logicalH = CGFloat(image.height) / scale
            let ratio = min(1, area.width * 0.65 / max(1, logicalW), area.height * 0.65 / max(1, logicalH))
            let size = CGSize(width: max(40, logicalW * ratio), height: max(40, logicalH * ratio))
            frame = CGRect(x: area.midX - size.width / 2, y: area.midY - size.height / 2,
                           width: size.width, height: size.height)
        }
        let window = add(image: image, frame: frame, pinned: true)
        return window.id
    }

    @discardableResult
    func pasteFromClipboard(pasteboard: NSPasteboard = .general) -> Bool {
        guard let content = ScreenshotPasteboard.readPinContent(from: pasteboard) else { return false }
        let cursor = NSEvent.mouseLocation
        let screen = NSScreen.screens.first(where: { $0.frame.contains(cursor) }) ?? NSScreen.main
        pin(content.image, on: screen)
        return true
    }

    func showLatest() { windows.last?.show() }

    func showPinManager() {
        publishPins()
        if manager == nil { manager = ScreenshotPinPanel(library: self) }
        manager?.show()
    }

    func restorePersistedPins() {
        let prefs = ScreenshotPreferences.load(from: defaults)
        guard prefs.persistPinnedImages else { return }
        let snapshots = store.load()
        for snapshot in snapshots {
            let record = snapshot.record
            let window = FloatingScreenshot(
                id: record.id,
                image: snapshot.image,
                frame: record.frame,
                actualSize: record.actualSize,
                pinned: true,
                region: nil,
                preferences: prefs
            )
            window.group = record.group
            window.applyRestoredState(record)
            register(window, showImmediately: record.visible)
        }
        publishPins(persist: false)
    }

    @discardableResult
    private func add(image: CGImage, frame: CGRect, pinned: Bool, region: ScreenRegion? = nil) -> FloatingScreenshot {
        let prefs = ScreenshotPreferences.load(from: defaults)
        let screenshot = FloatingScreenshot(
            id: UUID(), image: image, frame: frame, actualSize: frame.size,
            pinned: pinned, region: region, preferences: prefs
        )
        register(screenshot, showImmediately: true)
        if pinned {
            visibilityBeforeSolo?.insert(screenshot.id)
            if allPinsHidden {
                visibilityBeforeHideAll?.insert(screenshot.id)
                allPinsHidden = false
            }
        }
        publishPins()
        return screenshot
    }

    private func register(_ screenshot: FloatingScreenshot, showImmediately: Bool) {
        screenshot.onClose = { [weak self, weak screenshot] in
            self?.windows.removeAll { $0 === screenshot }
            self?.publishPins()
        }
        screenshot.onChange = { [weak self] in self?.publishPins() }
        windows.append(screenshot)
        if showImmediately { screenshot.show() }
    }

    func toggleAllPinsVisibility() {
        let pinned = windows.filter(\.isPinned)
        guard !pinned.isEmpty else { return }
        if allPinsHidden {
            let saved = visibilityBeforeHideAll ?? Set(pinned.map(\.id))
            for pin in pinned { pin.setVisible(saved.contains(pin.id)) }
            visibilityBeforeHideAll = nil
            allPinsHidden = false
        } else {
            visibilityBeforeHideAll = Set(pinned.filter(\.isVisible).map(\.id))
            for pin in pinned { pin.setVisible(false) }
            allPinsHidden = true
        }
        publishPins()
    }

    func setClickThrough(_ enabled: Bool, for selection: Set<UUID>) {
        for pin in pinnedWindows(in: selection) { pin.setClickThrough(enabled) }
        publishPins()
    }

    func disableAllClickThrough() {
        for pin in windows where pin.isPinned && pin.isClickThrough {
            pin.setClickThrough(false)
        }
        publishPins()
    }

    func setVisible(_ visible: Bool, for selection: Set<UUID>) {
        restoreSolo()
        allPinsHidden = false
        visibilityBeforeHideAll = nil
        for pin in pinnedWindows(in: selection) { pin.setVisible(visible) }
        publishPins()
    }

    func closePins(_ selection: Set<UUID>) {
        for pin in pinnedWindows(in: selection) where !pin.isEditing { pin.close() }
    }

    func resizePins(_ selection: Set<UUID>, width: CGFloat) {
        for pin in pinnedWindows(in: selection) { pin.setThumbnailWidth(width) }
    }

    func toggleSolo(_ selection: Set<UUID>) {
        if isSolo { restoreSolo() }
        else {
            let pinned = windows.filter(\.isPinned)
            guard pinned.contains(where: { selection.contains($0.id) }) else { return }
            visibilityBeforeSolo = Set(pinned.filter(\.isVisible).map(\.id))
            isSolo = true
            for pin in pinned { pin.setVisible(selection.contains(pin.id)) }
        }
        publishPins()
    }

    private func restoreSolo() {
        guard let saved = visibilityBeforeSolo else { return }
        for pin in windows where pin.isPinned { pin.setVisible(saved.contains(pin.id)) }
        visibilityBeforeSolo = nil
        isSolo = false
    }

    func moveGroup(_ group: String, by direction: Int) {
        guard let index = groups.firstIndex(of: group), groups.indices.contains(index + direction) else { return }
        groups.swapAt(index, index + direction)
        defaults.set(groups, forKey: Self.groupsKey)
    }

    func assign(_ selection: Set<UUID>, to group: String?) {
        for pin in pinnedWindows(in: selection) { pin.group = group }
        publishPins()
    }

    func saveGroup(_ input: String, replacing old: String?) -> String? {
        let name = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty, !groups.contains(where: { $0 != old && $0.caseInsensitiveCompare(name) == .orderedSame })
        else { return nil }
        if let old, let index = groups.firstIndex(of: old) {
            groups[index] = name
            for pin in windows where pin.group == old { pin.group = name }
        } else {
            groups.append(name)
        }
        defaults.set(groups, forKey: Self.groupsKey)
        publishPins()
        return name
    }

    func deleteGroup(_ group: String) {
        groups.removeAll { $0 == group }
        for pin in windows where pin.group == group { pin.group = nil }
        defaults.set(groups, forKey: Self.groupsKey)
        publishPins()
    }

    private func pinnedWindows(in selection: Set<UUID>) -> [FloatingScreenshot] {
        windows.filter { $0.isPinned && selection.contains($0.id) }
    }

    private func publishPins(persist: Bool = true) {
        pins = windows.filter(\.isPinned).map {
            ScreenshotPin(
                id: $0.id, image: $0.preview, group: $0.group, visible: $0.isVisible,
                editing: $0.isEditing, clickThrough: $0.isClickThrough,
                isThumbnail: $0.isThumbnail, opacity: $0.opacity
            )
        }
        if persist { schedulePersist() }
    }

    private func schedulePersist() {
        let prefs = ScreenshotPreferences.load(from: defaults)
        guard prefs.persistPinnedImages else { return }
        let snapshots = windows.filter(\.isPinned).map { $0.persistenceSnapshot() }
        persistTask?.cancel()
        persistTask = Task.detached(priority: .utility) { [store] in
            try? await Task.sleep(for: .milliseconds(250))
            guard !Task.isCancelled else { return }
            try? store.save(snapshots)
        }
    }
}

@MainActor private final class FloatingScreenshot: NSObject, NSWindowDelegate, ImageAnalysisOverlayViewDelegate {
    private static let analyzer = ImageAnalyzer()

    let id: UUID
    var group: String?
    var isVisible: Bool { panel.isVisible }
    var isEditing: Bool { editor != nil || panel.attachedSheet != nil || actionInProgress }
    var preview: CGImage { displayImage }
    private(set) var isClickThrough = false
    private(set) var isThumbnail = false
    private(set) var opacity: Double
    private var preThumbnailFrame: CGRect?
    private var grayscale = false
    private var inverted = false
    private var showBorder = false
    private var showShadow = true
    private var colorFormat: ColorCopyFormat = .hex

    private var image: CGImage
    private var displayImage: CGImage
    private var markup: ScreenshotMarkup
    private let region: ScreenRegion?
    private var actualSize: CGSize
    private let panel: ScreenshotPanel
    private let toolbar: NSPanel
    private let imageView: FloatingImageView
    private let overlay = ImageAnalysisOverlayView()
    private let hudLabel = NSTextField(labelWithString: "")
    private var hudTask: Task<Void, Never>?

    private lazy var pinButton = button("Pin Image", symbol: "pin", action: #selector(togglePin))
    private lazy var textButton = button("Select Text in Image", symbol: "text.cursor", action: #selector(highlightText))
    private lazy var selectionActions: NSStackView = {
        let copy = NSButton(title: String(localized: "Copy Selected Text"), target: self, action: #selector(copySelection))
        let translate = NSButton(title: String(localized: "Translate Selection"), target: self, action: #selector(showAssistant))
        for button in [copy, translate] {
            button.bezelStyle = .rounded
            button.controlSize = .small
            button.refusesFirstResponder = true
        }
        let stack = NSStackView(views: [copy, translate])
        stack.spacing = 4
        stack.isHidden = true
        return stack
    }()
    private var analysisTask: Task<Void, Never>?
    private var imageAction: Task<Void, Never>?
    private var editor: ScreenshotMarkupView?
    private var toolButtons: [NSButton] = []
    private lazy var undoButton = button("Undo Edit", symbol: "arrow.uturn.backward", action: #selector(undoEdit))
    private lazy var redoButton = button("Redo Edit", symbol: "arrow.uturn.forward", action: #selector(redoEdit))
    private lazy var markStyleButton = button("Annotation Style", symbol: "paintbrush", action: #selector(showMarkStyles(_:)))
    private lazy var textStyleButton = button("Annotation Text Style", symbol: "textformat.size",
                                              action: #selector(showTextStyles(_:)))
    private var actionInProgress = false
    private(set) var isPinned: Bool
    var onClose: (() -> Void)?
    var onChange: (() -> Void)?

    init(id: UUID = UUID(), image: CGImage, frame: CGRect, actualSize: CGSize? = nil,
         pinned: Bool, region: ScreenRegion?, preferences: ScreenshotPreferences = .load()) {
        self.id = id
        self.image = image
        self.displayImage = image
        self.markup = ScreenshotMarkup(image: image)
        self.region = region
        self.actualSize = actualSize ?? frame.size
        self.isPinned = pinned
        self.opacity = pinned ? preferences.defaultPinOpacity : 1.0
        self.showShadow = preferences.showPinShadow
        self.showBorder = preferences.showPinBorder
        panel = ScreenshotPanel(contentRect: frame, styleMask: [.borderless], backing: .buffered, defer: false)
        toolbar = NSPanel(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        imageView = FloatingImageView(frame: CGRect(origin: .zero, size: frame.size))
        super.init()
        panel.title = String(localized: "Screenshot Preview")
        panel.delegate = self
        panel.isReleasedWhenClosed = false
        panel.collectionBehavior = [.moveToActiveSpace, .fullScreenAuxiliary]
        panel.backgroundColor = .clear
        panel.isOpaque = false
        panel.hasShadow = showShadow
        panel.alphaValue = opacity
        panel.level = .floating
        panel.isFloatingPanel = true
        panel.acceptsMouseMovedEvents = true
        panel.onKey = { [weak self] event in self?.handleKey(event) ?? false }
        panel.onContextMenu = { [weak self] event in self?.showContextMenu(for: event) }
        panel.onMouseSelection = { [weak self] in
            Task { @MainActor in
                if #available(macOS 14.0, *) { self?.refreshTextSelection() }
            }
        }

        imageView.wantsLayer = true
        imageView.image = NSImage(cgImage: displayImage, size: frame.size)
        imageView.imageScaling = .scaleAxesIndependently
        imageView.setAccessibilityLabel(String(localized: "Screenshot Image"))
        imageView.onZoom = { [weak self] factor in self?.zoom(by: factor) }
        imageView.onAdjustOpacity = { [weak self] delta in self?.adjustOpacity(by: delta) }
        imageView.onDoubleClick = { [weak self] in self?.handleDoubleClick() }
        imageView.menu = makeImageMenu()
        configureHUD()
        panel.contentView = imageView
        panel.setFrame(frame, display: false)
        applyChrome()
        configureToolbar()
        updatePin()
        configureTextOverlay()
    }

    private func configureHUD() {
        hudLabel.font = NSFont.monospacedSystemFont(ofSize: 11, weight: .semibold)
        hudLabel.textColor = .white
        hudLabel.backgroundColor = NSColor.black.withAlphaComponent(0.76)
        hudLabel.drawsBackground = true
        hudLabel.wantsLayer = true
        hudLabel.layer?.cornerRadius = 6
        hudLabel.layer?.masksToBounds = true
        hudLabel.alignment = .center
        hudLabel.isHidden = true
        hudLabel.translatesAutoresizingMaskIntoConstraints = false
        imageView.addSubview(hudLabel)
        NSLayoutConstraint.activate([
            hudLabel.centerXAnchor.constraint(equalTo: imageView.centerXAnchor),
            hudLabel.topAnchor.constraint(equalTo: imageView.topAnchor, constant: 8)
        ])
    }

    private func showHUD(_ message: String) {
        hudLabel.stringValue = "  \(message)  "
        hudLabel.isHidden = false
        hudTask?.cancel()
        hudTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(1200))
            guard !Task.isCancelled else { return }
            self?.hudLabel.isHidden = true
        }
    }

    func startEditingImmediately() {
        beginEditing()
    }

    func applyRestoredState(_ record: PersistedPinRecord) {
        opacity = max(0.2, min(1.0, record.opacity))
        panel.alphaValue = opacity
        grayscale = record.grayscale
        inverted = record.inverted
        showShadow = record.showShadow
        showBorder = record.showBorder
        isThumbnail = record.isThumbnail
        preThumbnailFrame = record.preThumbnailFrame
        rebuildFilteredDisplay()
        applyChrome()
        if !record.visible { panel.orderOut(nil) }
    }

    func persistenceSnapshot() -> PersistedPinSnapshot {
        let frame = panel.frame
        let record = PersistedPinRecord(
            id: id,
            group: group,
            frameX: frame.minX, frameY: frame.minY, frameWidth: frame.width, frameHeight: frame.height,
            actualWidth: actualSize.width, actualHeight: actualSize.height,
            opacity: opacity,
            visible: isVisible,
            isThumbnail: isThumbnail,
            preThumbnailX: preThumbnailFrame.map { Double($0.minX) },
            preThumbnailY: preThumbnailFrame.map { Double($0.minY) },
            preThumbnailWidth: preThumbnailFrame.map { Double($0.width) },
            preThumbnailHeight: preThumbnailFrame.map { Double($0.height) },
            grayscale: grayscale,
            inverted: inverted,
            showShadow: showShadow,
            showBorder: showBorder
        )
        return PersistedPinSnapshot(record: record, image: image)
    }

    func show() {
        NSApp.activate(ignoringOtherApps: true)
        panel.makeKeyAndOrderFront(nil)
        placeToolbar()
        if !isThumbnail && !isClickThrough { toolbar.orderFront(nil) }
        onChange?()
    }

    func setVisible(_ visible: Bool) {
        if visible { panel.orderFront(nil) }
        else {
            toolbar.orderOut(nil)
            panel.orderOut(nil)
        }
    }

    func setClickThrough(_ enabled: Bool) {
        isClickThrough = enabled
        panel.ignoresMouseEvents = enabled
        if enabled { toolbar.orderOut(nil) }
        applyChrome()
        showHUD(enabled ? String(localized: "Click-Through On") : String(localized: "Click-Through Off"))
        onChange?()
    }

    func setThumbnailWidth(_ width: CGFloat) {
        isThumbnail = false
        preThumbnailFrame = nil
        resize(to: CGSize(width: width, height: width * actualSize.height / max(1, actualSize.width)),
               minimumZoom: 0.03, maximumZoom: .infinity)
    }

    @objc func close() { panel.close() }

    func windowWillClose(_ notification: Notification) {
        analysisTask?.cancel()
        imageAction?.cancel()
        hudTask?.cancel()
        editor?.closeTextColors()
        panel.removeChildWindow(toolbar)
        toolbar.orderOut(nil)
        onClose?()
    }

    func windowDidBecomeKey(_ notification: Notification) {
        if !isThumbnail && !isClickThrough { toolbar.orderFront(nil) }
    }

    func windowDidResignKey(_ notification: Notification) { toolbar.orderOut(nil) }

    func windowDidEndSheet(_ notification: Notification) {
        Task { @MainActor [weak self] in self?.onChange?() }
    }

    func windowDidMove(_ notification: Notification) {
        placeToolbar()
        onChange?()
    }

    func windowDidResize(_ notification: Notification) {
        if #available(macOS 14.0, *) { updateSelectionActions() }
    }

    private func applyChrome() {
        panel.hasShadow = showShadow
        if isClickThrough {
            imageView.layer?.borderWidth = 2
            imageView.layer?.borderColor = NSColor.systemOrange.withAlphaComponent(0.75).cgColor
        } else if showBorder || isThumbnail {
            imageView.layer?.borderWidth = isThumbnail ? 2 : 1.5
            imageView.layer?.borderColor = NSColor.controlAccentColor.withAlphaComponent(0.85).cgColor
        } else {
            imageView.layer?.borderWidth = 0
            imageView.layer?.borderColor = nil
        }
        imageView.layer?.cornerRadius = isThumbnail ? 8 : 0
        imageView.layer?.masksToBounds = isThumbnail
    }

    private func handleDoubleClick() {
        if isThumbnail {
            toggleThumbnail()
            return
        }
        switch ScreenshotPreferences.load().doubleClickPinAction {
        case .resetZoom: resetZoom()
        case .toggleThumbnail: toggleThumbnail()
        case .copyAndClose:
            copyImage(forceClose: true)
        case .close: close()
        }
    }

    @objc private func toggleThumbnail() {
        guard editor == nil else { return }
        if isThumbnail {
            isThumbnail = false
            if let restored = preThumbnailFrame {
                panel.setFrame(restored, display: true)
                preThumbnailFrame = nil
            } else {
                resetZoom()
            }
            overlay.isHidden = false
            applyChrome()
            placeToolbar()
            if panel.isKeyWindow { toolbar.orderFront(nil) }
        } else {
            preThumbnailFrame = panel.frame
            isThumbnail = true
            let side = CGFloat(ScreenshotPreferences.load().thumbnailSize)
            let frame = panel.frame
            let thumbFrame = CGRect(x: frame.minX, y: frame.maxY - side, width: side, height: side)
            toolbar.orderOut(nil)
            overlay.isHidden = true
            panel.setFrame(thumbFrame, display: true)
            applyChrome()
        }
        onChange?()
    }

    private func adjustOpacity(by delta: Double) {
        let next = max(0.2, min(1.0, (opacity + delta).rounded(toPlaces: 2)))
        guard next != opacity else { return }
        opacity = next
        panel.alphaValue = opacity
        showHUD("\(Int((opacity * 100).rounded()))%")
        onChange?()
    }

    @objc private func rotateLeft() { applyGeometryTransform { PinImageTransform.rotated($0, clockwise: false) } }
    @objc private func rotateRight() { applyGeometryTransform { PinImageTransform.rotated($0, clockwise: true) } }
    @objc private func flipHorizontal() { applyGeometryTransform { PinImageTransform.flipped($0, horizontal: true) } }
    @objc private func flipVertical() { applyGeometryTransform { PinImageTransform.flipped($0, horizontal: false) } }

    private func applyGeometryTransform(_ transform: (CGImage) -> CGImage?) {
        guard editor == nil, let transformed = transform(image) else { return }
        let swapped = transformed.width != image.width || transformed.height != image.height
        image = transformed
        markup = ScreenshotMarkup(image: transformed)
        if swapped {
            actualSize = CGSize(width: actualSize.height, height: actualSize.width)
            let old = panel.frame
            let newFrame = CGRect(x: old.midX - old.height / 2, y: old.midY - old.width / 2,
                                  width: old.height, height: old.width)
            panel.setFrame(newFrame, display: true)
        }
        rebuildFilteredDisplay()
        configureTextOverlay()
        placeToolbar()
        onChange?()
    }

    @objc private func toggleGrayscale() {
        grayscale.toggle()
        rebuildFilteredDisplay()
        showHUD(grayscale ? String(localized: "Grayscale On") : String(localized: "Grayscale Off"))
        onChange?()
    }

    @objc private func toggleInvert() {
        inverted.toggle()
        rebuildFilteredDisplay()
        showHUD(inverted ? String(localized: "Invert On") : String(localized: "Invert Off"))
        onChange?()
    }

    @objc private func toggleShadow() {
        showShadow.toggle()
        applyChrome()
        onChange?()
    }

    @objc private func toggleBorder() {
        showBorder.toggle()
        applyChrome()
        onChange?()
    }

    @objc private func toggleClickThroughAction() {
        setClickThrough(!isClickThrough)
    }

    private func rebuildFilteredDisplay() {
        displayImage = PinImageTransform.applyFilters(image, grayscale: grayscale, inverted: inverted)
        imageView.image = NSImage(cgImage: displayImage, size: actualSize)
    }

    private func sampleColorUnderCursor() -> Bool {
        let mouseScreen = NSEvent.mouseLocation
        guard panel.frame.contains(mouseScreen) else { return false }
        let localX = (mouseScreen.x - panel.frame.minX) / max(1, panel.frame.width)
        let localY = 1.0 - (mouseScreen.y - panel.frame.minY) / max(1, panel.frame.height)
        let px = max(0, min(displayImage.width - 1, Int((localX * CGFloat(displayImage.width)).rounded())))
        let py = max(0, min(displayImage.height - 1, Int((localY * CGFloat(displayImage.height)).rounded())))
        guard let color = PixelColor.sample(from: displayImage, x: px, y: py) else { return false }
        let formatted = color.formatted(as: colorFormat)
        copyText(formatted)
        showHUD(formatted)
        return true
    }

    private func configureToolbar() {
        toolbar.isReleasedWhenClosed = false
        toolbar.isOpaque = false
        toolbar.backgroundColor = .clear
        toolbar.hasShadow = true
        toolbar.level = .floating
        configurePreviewControls()
        panel.addChildWindow(toolbar, ordered: .above)
    }

    private func configurePreviewControls() {
        let edit = button("Edit Screenshot", symbol: "pencil.tip", action: #selector(beginEditing))
        let replaceText = button("Edit Text in Image", symbol: "character.cursor.ibeam", action: #selector(beginInPlaceTextEditing))
        let copy = button("Copy Image", symbol: "doc.on.doc", action: #selector(copyImageAction))
        let save = button("Quick Save / Save…", symbol: "square.and.arrow.down", action: #selector(quickSaveImage))
        let thumb = button("Thumbnail Mode", symbol: "rectangle.compress.vertical", action: #selector(toggleThumbnail))
        let translate = button("OCR and Translation…", symbol: "character.bubble", action: #selector(showAssistant))
        let more = button("More Image Actions", symbol: "ellipsis", action: #selector(showImageActions(_:)))
        let dismiss = button("Close Screenshot", symbol: "xmark", action: #selector(close))
        installControls([edit, replaceText, copy, save, pinButton, thumb, textButton, translate, more, dismiss])
    }

    @objc private func showImageActions(_ sender: NSButton) {
        makeImageMenu().popUp(positioning: nil, at: NSPoint(x: 0, y: sender.bounds.height + 3), in: sender)
    }

    private func showContextMenu(for event: NSEvent) {
        if let editor, editor.isEditingText {
            editor.finishTextInput()
        } else if let editor, let menu = editor.menu {
            menu.item(withTag: -1)?.submenu = editor.canStyleText ? editor.textStyleMenu() : nil
            menu.item(withTag: -2)?.submenu = editor.markStyleMenu()
            NSMenu.popUpContextMenu(menu, with: event, for: imageView)
        } else {
            NSMenu.popUpContextMenu(makeImageMenu(), with: event, for: imageView)
        }
    }

    private func installControls(_ controls: [NSButton]) {
        let backdrop = NSVisualEffectView()
        backdrop.material = .hudWindow
        backdrop.blendingMode = .behindWindow
        backdrop.state = .active
        backdrop.wantsLayer = true
        backdrop.layer?.cornerRadius = 10
        backdrop.layer?.masksToBounds = true

        let stack = NSStackView(views: controls)
        stack.spacing = 3
        stack.translatesAutoresizingMaskIntoConstraints = false
        backdrop.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: backdrop.leadingAnchor, constant: 6),
            stack.trailingAnchor.constraint(equalTo: backdrop.trailingAnchor, constant: -6),
            stack.topAnchor.constraint(equalTo: backdrop.topAnchor, constant: 4),
            stack.bottomAnchor.constraint(equalTo: backdrop.bottomAnchor, constant: -4)
        ])
        toolbar.contentView = backdrop
        toolbar.setContentSize(CGSize(width: 10 + 29 * controls.count, height: 36))
        placeToolbar()
        if panel.isKeyWindow && !isThumbnail { toolbar.orderFront(nil) }
    }

    private func button(_ label: String.LocalizationValue, symbol: String, action: Selector) -> NSButton {
        let name = String(localized: label)
        let control = NSButton(title: "", target: self, action: action)
        control.image = NSImage(systemSymbolName: symbol, accessibilityDescription: name)
        control.imagePosition = .imageOnly
        control.isBordered = false
        control.refusesFirstResponder = true
        control.toolTip = name
        control.setAccessibilityLabel(name)
        control.widthAnchor.constraint(equalToConstant: 26).isActive = true
        control.heightAnchor.constraint(equalToConstant: 28).isActive = true
        return control
    }

    private func makeImageMenu() -> NSMenu {
        let menu = NSMenu()
        if selectedText != nil {
            let copy = menu.addItem(withTitle: String(localized: "Copy Selected Text"),
                                    action: #selector(copySelection), keyEquivalent: "")
            let translate = menu.addItem(withTitle: String(localized: "Translate Selection"),
                                         action: #selector(showAssistant), keyEquivalent: "")
            copy.target = self
            translate.target = self
            menu.addItem(.separator())
        }

        func add(_ title: String.LocalizationValue, action: Selector, checked: Bool = false, to targetMenu: NSMenu = menu) {
            let item = NSMenuItem(title: String(localized: title), action: action, keyEquivalent: "")
            item.target = self
            item.state = checked ? .on : .off
            targetMenu.addItem(item)
        }

        add("Edit Screenshot", action: #selector(beginEditing))
        add("Edit Text in Image", action: #selector(beginInPlaceTextEditing))
        if #available(macOS 15.0, *) {
            add("Translate Image In-Place…", action: #selector(showInPlaceTranslation))
        }
        add("Copy Image", action: #selector(copyImageAction))
        add("Copy as PNG File", action: #selector(copyImageFile))
        add("Quick Save", action: #selector(quickSaveImage))
        add("Save As…", action: #selector(saveImageAs))
        menu.addItem(.separator())

        add("Toggle Pin Image", action: #selector(togglePin), checked: isPinned)
        add("Thumbnail Mode", action: #selector(toggleThumbnail), checked: isThumbnail)
        add("Click-Through (Ignore Mouse)", action: #selector(toggleClickThroughAction), checked: isClickThrough)
        add("Manage Pinned Images…", action: #selector(showPinManager))
        menu.addItem(.separator())

        // Transform submenu
        let transformMenu = NSMenu()
        add("Rotate Left 90° (1)", action: #selector(rotateLeft), to: transformMenu)
        add("Rotate Right 90° (2)", action: #selector(rotateRight), to: transformMenu)
        add("Flip Horizontal (3)", action: #selector(flipHorizontal), to: transformMenu)
        add("Flip Vertical (4)", action: #selector(flipVertical), to: transformMenu)
        transformMenu.addItem(.separator())
        add("Grayscale (G)", action: #selector(toggleGrayscale), checked: grayscale, to: transformMenu)
        add("Invert Colors (I)", action: #selector(toggleInvert), checked: inverted, to: transformMenu)
        add("Show Border", action: #selector(toggleBorder), checked: showBorder, to: transformMenu)
        add("Show Shadow", action: #selector(toggleShadow), checked: showShadow, to: transformMenu)
        add("Actual Size", action: #selector(resetZoom), to: transformMenu)
        let transformItem = NSMenuItem(title: String(localized: "Transform & Appearance"), action: nil, keyEquivalent: "")
        transformItem.submenu = transformMenu
        menu.addItem(transformItem)

        if region != nil { add("Refresh Screenshot", action: #selector(refreshScreenshot)) }
        add("Scan QR Codes and Barcodes", action: #selector(scanCodes))
        add("OCR and Translation…", action: #selector(showAssistant))
        menu.addItem(.separator())
        add("Close Screenshot", action: #selector(close))
        return menu
    }

    private func placeToolbar() {
        guard let area = (panel.screen ?? NSScreen.main)?.visibleFrame else { return }
        let frame = panel.frame
        let size = toolbar.frame.size
        let below = frame.minY - size.height - 8
        let preferredY = below >= area.minY ? below : frame.maxY + 8
        toolbar.setFrameOrigin(CGPoint(x: min(max(frame.maxX - size.width, area.minX), area.maxX - size.width),
                                       y: min(preferredY, area.maxY - size.height)))
    }

    private func configureTextOverlay() {
        guard ImageAnalyzer.isSupported else { return }
        if overlay.superview == nil {
            attachTextOverlay()
        }
        overlay.isHidden = isThumbnail
        analyzeImage()
    }

    private func attachTextOverlay() {
        overlay.frame = imageView.bounds
        overlay.autoresizingMask = [.width, .height]
        overlay.trackingImageView = imageView
        overlay.delegate = self
        overlay.preferredInteractionTypes = .textSelection
        overlay.isSupplementaryInterfaceHidden = true
        imageView.addSubview(overlay)
        if #available(macOS 14.0, *) {
            selectionActions.translatesAutoresizingMaskIntoConstraints = false
            imageView.addSubview(selectionActions, positioned: .above, relativeTo: overlay)
            NSLayoutConstraint.activate([
                selectionActions.trailingAnchor.constraint(equalTo: imageView.trailingAnchor, constant: -7),
                selectionActions.bottomAnchor.constraint(equalTo: imageView.bottomAnchor, constant: -7)
            ])
        }
    }

    private func analyzeImage() {
        textButton.isEnabled = false
        analysisTask = Task { [weak self, displayImage] in
            let configuration = ImageAnalyzer.Configuration(.text)
            let analysis = try? await Self.analyzer.analyze(displayImage, orientation: .up, configuration: configuration)
            guard !Task.isCancelled else { return }
            self?.overlay.analysis = analysis
            self?.textButton.isEnabled = true
        }
    }

    func overlayView(_ overlayView: ImageAnalysisOverlayView, shouldBeginAt point: CGPoint,
                     forAnalysisType analysisType: ImageAnalysisOverlayView.InteractionTypes) -> Bool {
        if NSApp.currentEvent?.modifierFlags.contains(.option) == true { return false }
        return overlayView.hasText(at: point) || overlayView.hasActiveTextSelection
    }

    private var selectedText: String? {
        if #available(macOS 14.0, *) {
            let text = overlay.selectedText
            return text.isEmpty ? nil : text
        }
        return nil
    }

    @available(macOS 14.0, *)
    func textSelectionDidChange(_ overlayView: ImageAnalysisOverlayView) {
        refreshTextSelection()
    }

    @available(macOS 14.0, *)
    private func refreshTextSelection() {
        let hasSelection = selectedText != nil
        let title = String(localized: hasSelection ? "Copy Selected Text" : "Select Text in Image")
        textButton.toolTip = title
        textButton.setAccessibilityLabel(title)
        textButton.contentTintColor = hasSelection ? .controlAccentColor : .labelColor
        updateSelectionActions()
    }

    @available(macOS 14.0, *)
    private func updateSelectionActions() {
        let buttons = selectionActions.arrangedSubviews.map(\.fittingSize)
        let width = buttons.reduce(selectionActions.spacing) { $0 + $1.width }
        let height = buttons.map(\.height).max() ?? 0
        selectionActions.isHidden = editor != nil || selectedText == nil || width + 14 > imageView.bounds.width
            || height + 14 > imageView.bounds.height
    }

    @objc private func beginEditing() {
        enterEditing(initialTool: .rectangle)
    }

    @objc private func beginInPlaceTextEditing() {
        enterEditing(initialTool: .replaceText)
    }

    @objc private func showInPlaceTranslation() {
        guard #available(macOS 15.0, *), !actionInProgress, panel.attachedSheet == nil else { return }
        if isThumbnail { toggleThumbnail() }
        let baseImage = editor?.markup.image ?? markup.image
        let activeCrop = editor?.markup.crop ?? markup.crop
        let sheet = NSPanel(contentRect: .zero, styleMask: [.titled], backing: .buffered, defer: false)
        sheet.title = String(localized: "Translate Image Text In-Place")
        let view = InPlaceImageTranslationSheet(
            image: baseImage,
            crop: activeCrop,
            onApply: { [weak self, weak sheet] patches in
                guard let self else { return }
                if let sheet { self.panel.endSheet(sheet) }
                if self.editor == nil { self.enterEditing(initialTool: .replaceText) }
                self.editor?.applyInPlacePatches(patches)
                self.editor?.tool = .select
                self.updateEditControls()
            },
            onCancel: { [weak self, weak sheet] in
                if let sheet { self?.panel.endSheet(sheet) }
            }
        )
        sheet.contentViewController = NSHostingController(rootView: view)
        sheet.setContentSize(NSSize(width: 400, height: 200))
        panel.beginSheet(sheet)
    }

    private func enterEditing(initialTool: ScreenshotMarkupTool) {
        guard editor == nil, !actionInProgress, panel.attachedSheet == nil else { return }
        if isThumbnail { toggleThumbnail() }
        analysisTask?.cancel()
        overlay.resetSelection()
        overlay.isHidden = true
        selectionActions.isHidden = true
        imageView.menu = nil
        let canvas = ScreenshotMarkupView(markup: markup, frame: imageView.bounds)
        canvas.onChange = { [weak self] in self?.updateEditControls() }
        canvas.menu = makeEditingMenu()
        imageView.addSubview(canvas)
        imageView.setAccessibilityRole(.group)
        imageView.setAccessibilityChildren([canvas])
        editor = canvas
        canvas.tool = initialTool
        toolButtons = ScreenshotMarkupTool.allCases.map { tool in
            let control = button(tool.label, symbol: tool.symbol, action: #selector(selectTool(_:)))
            control.tag = tool.rawValue
            control.setButtonType(.pushOnPushOff)
            return control
        }
        var extraControls: [NSButton] = [markStyleButton, textStyleButton]
        if #available(macOS 15.0, *) {
            extraControls.append(button("Translate Image In-Place…", symbol: "globe", action: #selector(showInPlaceTranslation)))
        }
        let apply = button("Apply Screenshot Edits", symbol: "checkmark", action: #selector(applyEdits))
        let cancel = button("Cancel Screenshot Edits", symbol: "xmark", action: #selector(cancelEdits))
        let refresh = region == nil ? [] : [button("Refresh Screenshot", symbol: "arrow.clockwise", action: #selector(refreshScreenshot))]
        installControls(toolButtons + extraControls + refresh + [undoButton, redoButton, apply, cancel])
        updateEditControls()
        panel.makeKey()
        toolbar.orderFront(nil)
        onChange?()
    }

    private func makeEditingMenu() -> NSMenu {
        let menu = NSMenu()
        menu.autoenablesItems = false
        for tool in ScreenshotMarkupTool.allCases {
            let item = NSMenuItem(title: String(localized: tool.label), action: #selector(selectToolFromMenu(_:)),
                                  keyEquivalent: tool.shortcutKey ?? "")
            item.keyEquivalentModifierMask = []
            item.target = self
            item.tag = tool.rawValue
            menu.addItem(item)
        }
        menu.addItem(.separator())
        menu.addItem(withTitle: String(localized: "Annotation Style"), action: nil, keyEquivalent: "").tag = -2
        menu.addItem(withTitle: String(localized: "Annotation Text Style"), action: nil, keyEquivalent: "").tag = -1
        for (name, action) in [
            (String(localized: "Edit Selected Annotation Text"), #selector(editAnnotationText)),
            (String(localized: "Duplicate Selected Annotation"), #selector(duplicateAnnotation)),
            (String(localized: "Bring to Front"), #selector(bringAnnotationToFront)),
            (String(localized: "Send to Back"), #selector(sendAnnotationToBack)),
            (String(localized: "Delete Selected Annotation"), #selector(deleteAnnotation)),
            (String(localized: "Undo Edit"), #selector(undoEdit)),
            (String(localized: "Redo Edit"), #selector(redoEdit)),
            (String(localized: "Apply Screenshot Edits"), #selector(applyEdits)),
            (String(localized: "Cancel Screenshot Edits"), #selector(cancelEdits))
        ] {
            let item = menu.addItem(withTitle: name, action: action, keyEquivalent: "")
            item.target = self
        }
        return menu
    }

    @objc private func selectTool(_ sender: NSButton) { selectTool(withTag: sender.tag) }
    @objc private func selectToolFromMenu(_ sender: NSMenuItem) { selectTool(withTag: sender.tag) }

    private func selectTool(withTag tag: Int) {
        guard let tool = ScreenshotMarkupTool(rawValue: tag) else { return }
        editor?.tool = tool
        updateEditControls()
    }

    private func updateEditControls() {
        guard let editor else { return }
        for control in toolButtons {
            let selected = control.tag == editor.tool.rawValue
            control.state = selected ? .on : .off
            control.contentTintColor = selected ? .systemTeal : nil
        }
        undoButton.isEnabled = editor.markup.canUndo
        redoButton.isEnabled = editor.markup.canRedo
        textStyleButton.isEnabled = editor.canStyleText
        for item in editor.menu?.items ?? [] {
            if item.tag == -1 { item.isHidden = !editor.canStyleText }
            switch item.action {
            case #selector(selectToolFromMenu(_:)): item.state = item.tag == editor.tool.rawValue ? .on : .off
            case #selector(undoEdit): item.isEnabled = undoButton.isEnabled
            case #selector(redoEdit): item.isEnabled = redoButton.isEnabled
            case #selector(editAnnotationText): item.isEnabled = editor.hasSelectedText
            case #selector(duplicateAnnotation), #selector(bringAnnotationToFront),
                 #selector(sendAnnotationToBack), #selector(deleteAnnotation):
                item.isEnabled = editor.selectedIndex != nil
            default: break
            }
        }
    }

    @objc private func showMarkStyles(_ sender: NSButton) {
        guard let editor else { return }
        editor.markStyleMenu().popUp(positioning: nil, at: NSPoint(x: 0, y: sender.bounds.height + 3), in: sender)
    }

    @objc private func showTextStyles(_ sender: NSButton) {
        guard let editor else { return }
        editor.textStyleMenu().popUp(positioning: nil, at: NSPoint(x: 0, y: sender.bounds.height + 3), in: sender)
    }

    @objc private func undoEdit() { editor?.undo() }
    @objc private func redoEdit() { editor?.redo() }
    @objc private func cancelEdits() { endEditing() }
    @objc private func deleteAnnotation() { editor?.deleteSelection() }
    @objc private func duplicateAnnotation() { editor?.duplicateSelection() }
    @objc private func bringAnnotationToFront() { editor?.bringSelectionToFront() }
    @objc private func sendAnnotationToBack() { editor?.sendSelectionToBack() }
    @objc private func editAnnotationText() { editor?.editSelectedText() }

    @objc private func applyEdits() {
        guard !actionInProgress, let editor else { return }
        editor.finishTextInput()
        let markup = editor.markup
        guard markup.canUndo else { endEditing(); return }
        guard let committed = markup.committed(), let editedImage = committed.flattened() else {
            panel.presentError(CocoaError(.fileWriteUnknown, userInfo: [
                NSLocalizedDescriptionKey: String(localized: "Could not render the edited screenshot.")
            ]))
            return
        }
        let crop = committed.crop, original = self.markup.crop
        let frame = panel.frame
        let pointWidth = frame.width / original.width, pointHeight = frame.height / original.height
        let extraPad = committed.canvasFrame.padding * 2
        let editedFrame = CGRect(
            x: frame.minX + (crop.minX - original.minX) * pointWidth - extraPad * pointWidth / 2,
            y: frame.minY + (crop.minY - original.minY) * pointHeight - extraPad * pointHeight / 2,
            width: (crop.width + extraPad) * pointWidth,
            height: (crop.height + extraPad) * pointHeight
        )
        actualSize = CGSize(width: actualSize.width * (crop.width + extraPad) / original.width,
                            height: actualSize.height * (crop.height + extraPad) / original.height)
        self.markup = committed
        replacePreview(with: editedImage)
        panel.setFrame(editedFrame, display: true)
        endEditing()
    }

    private func replacePreview(with output: CGImage) {
        image = output
        rebuildFilteredDisplay()
        analysisTask?.cancel()
        overlay.resetSelection()
        overlay.analysis = nil
    }

    private func endEditing() {
        guard let editor else { return }
        editor.closeTextColors()
        editor.removeFromSuperview()
        imageView.setAccessibilityRole(.image)
        imageView.setAccessibilityChildren(nil)
        self.editor = nil
        toolButtons.removeAll()
        imageView.menu = makeImageMenu()
        configurePreviewControls()
        configureTextOverlay()
        onChange?()
    }

    @objc private func showAssistant() {
        guard editor == nil else { return }
        ImageTextWindow.shared.showAssistant(for: displayImage, text: selectedText ?? overlay.analysis?.transcript)
    }

    @objc private func highlightText() {
        if selectedText != nil {
            copySelection()
            return
        }
        guard overlay.analysis?.hasResults(for: .text) == true else {
            showAssistant()
            return
        }
        overlay.selectableItemsHighlighted.toggle()
    }

    @objc private func copySelection() {
        if let text = selectedText { copyText(text) }
    }

    private func copyText(_ text: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }

    @objc private func togglePin() {
        isPinned.toggle()
        updatePin()
        onChange?()
    }

    @objc private func showPinManager() { ScreenshotWindows.shared.showPinManager() }

    private func updatePin() {
        panel.hidesOnDeactivate = !isPinned
        toolbar.hidesOnDeactivate = true
        panel.title = String(localized: isPinned ? "Pinned Image" : "Screenshot Preview")
        pinButton.contentTintColor = isPinned ? .controlAccentColor : .labelColor
        let label = String(localized: isPinned ? "Unpin Image" : "Pin Image")
        pinButton.toolTip = label
        pinButton.setAccessibilityLabel(label)
    }

    @objc private func copyImageAction() { copyImage(forceClose: false) }

    private func copyImage(forceClose: Bool) {
        guard !isEditing else { return }
        let exportImage = displayImage
        let scale = panel.screen?.backingScaleFactor ?? 1
        performImageAction {
            let data = try await Task.detached { try ImageTextRecognition.pngData(from: exportImage) }.value
            try Task.checkCancellation()
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setData(data, forType: .png)
            ScreenshotExporter.autoSaveIfEnabled(exportImage, scaleFactor: scale)
            if forceClose || !self.isPinned { self.close() }
            else { self.showHUD(String(localized: "Copied")) }
        }
    }

    @objc private func refreshScreenshot() {
        guard let region, !actionInProgress, panel.attachedSheet == nil else { return }
        let includeCursor = ScreenshotPreferences.load().includeCursor
        performImageAction {
            let fresh = try await ScreenRegionCapture.capture(region, pixelSize: self.markup.imageBounds.size,
                                                              includeCursor: includeCursor)
            try Task.checkCancellation()
            guard let updated = self.markup.replacingBase(with: fresh), let output = updated.flattened() else {
                throw ScreenRegionCapture.Failure.noFrame
            }
            if let editor = self.editor, !editor.refreshBase(with: fresh) { throw ScreenRegionCapture.Failure.noFrame }
            self.markup = updated
            self.replacePreview(with: output)
            if self.editor == nil { self.configureTextOverlay() }
        }
    }

    @objc private func copyImageFile() {
        guard !isEditing else { return }
        let exportImage = displayImage
        performImageAction {
            try await ScreenshotClipboard.copyFile(exportImage)
            if !self.isPinned { self.close() }
            else { self.showHUD(String(localized: "Copied File")) }
        }
    }

    @objc private func scanCodes() {
        guard !isEditing else { return }
        let exportImage = displayImage
        performImageAction {
            let codes = try await ScreenshotCodes.recognize(in: exportImage)
            try Task.checkCancellation()
            ScreenshotCodePanel.present(codes, on: self.panel)
        }
    }

    private func performImageAction(_ work: @escaping @MainActor () async throws -> Void) {
        actionInProgress = true
        onChange?()
        imageAction = Task {
            defer {
                actionInProgress = false
                imageAction = nil
                onChange?()
            }
            do { try await work() }
            catch is CancellationError {}
            catch { panel.presentError(error) }
        }
    }

    @objc private func quickSaveImage() {
        guard !isEditing else { return }
        let exportImage = displayImage
        let prefs = ScreenshotPreferences.load()
        let scale = panel.screen?.backingScaleFactor ?? 1
        performImageAction {
            let url = try await Task.detached {
                try ScreenshotExporter.quickSave(exportImage, preferences: prefs, scaleFactor: scale)
            }.value
            self.showHUD(url.lastPathComponent)
        }
    }

    @objc private func saveImageAs() {
        guard !isEditing else { return }
        let prefs = ScreenshotPreferences.load()
        let exportImage = displayImage
        let scale = panel.screen?.backingScaleFactor ?? 1
        let picker = NSSavePanel()
        picker.allowedContentTypes = ScreenshotExportFormat.allCases.map(\.utType)
        picker.nameFieldStringValue = ScreenshotExporter.filename(
            template: prefs.filenameTemplate, format: prefs.exportFormat,
            pixelSize: CGSize(width: exportImage.width, height: exportImage.height)
        )
        picker.beginSheetModal(for: panel) { [weak self] response in
            guard response == .OK, let url = picker.url else { return }
            let ext = url.pathExtension.lowercased()
            let format: ScreenshotExportFormat = {
                switch ext {
                case "jpg", "jpeg": return .jpeg
                case "tif", "tiff": return .tiff
                case "heic": return .heic
                default: return .png
                }
            }()
            Task {
                do {
                    let data = try await Task.detached {
                        try ScreenshotExporter.encode(exportImage, format: format,
                                                      quality: prefs.compressionQuality,
                                                      scaleFactor: scale, exportScale: prefs.exportScale)
                    }.value
                    try data.write(to: url, options: .atomic)
                } catch {
                    self?.panel.presentError(error)
                }
            }
        }
    }

    private func zoom(by factor: CGFloat) {
        if isThumbnail { return }
        let current = panel.frame
        let target = CGSize(width: current.width * factor, height: current.height * factor)
        resize(to: target)
    }

    @objc private func resetZoom() {
        isThumbnail = false
        preThumbnailFrame = nil
        resize(to: actualSize)
        applyChrome()
    }

    private func resize(to target: CGSize, minimumZoom: CGFloat = 0.2, maximumZoom: CGFloat = 4) {
        guard let area = (panel.screen ?? NSScreen.main)?.visibleFrame else { return }
        let ratio = min(max(target.width / max(1, actualSize.width), minimumZoom), maximumZoom,
                        area.width / max(1, actualSize.width), area.height / max(1, actualSize.height))
        let size = CGSize(width: actualSize.width * ratio, height: actualSize.height * ratio)
        let old = panel.frame
        let origin = CGPoint(x: min(max(old.midX - size.width / 2, area.minX), area.maxX - size.width),
                             y: min(max(old.midY - size.height / 2, area.minY), area.maxY - size.height))
        panel.setFrame(CGRect(origin: origin, size: size), display: true)
        placeToolbar()
        onChange?()
    }

    private func handleKey(_ event: NSEvent) -> Bool {
        let key = event.charactersIgnoringModifiers?.lowercased()
        let command = event.modifierFlags.contains(.command)
        let shift = event.modifierFlags.contains(.shift)
        let noMods = event.modifierFlags.intersection([.command, .control, .option]).isEmpty

        if let editor, editor.canStyleText, command, shift, key == "t" {
            let point = editor.convert(event.locationInWindow, from: nil)
            let anchor = editor.bounds.contains(point) ? point : CGPoint(x: editor.bounds.midX, y: editor.bounds.midY)
            editor.textStyleMenu().popUp(positioning: nil, at: anchor, in: editor)
            return true
        }
        if let editor, editor.isEditingText { return editor.handleTextKey(event) }
        if event.keyCode == 96, region != nil { refreshScreenshot(); return true }
        if editor != nil {
            if event.keyCode == 53 { cancelEdits(); return true }
            if event.keyCode == 36 || event.keyCode == 76 { applyEdits(); return true }
            if event.keyCode == 51 || event.keyCode == 117 { deleteAnnotation(); return true }
            if command, key == "z" {
                if shift { redoEdit() } else { undoEdit() }
                return true
            }
            if command, key == "d" { duplicateAnnotation(); return true }
            if noMods, let key, let tool = ScreenshotMarkupTool.tool(forKey: key) {
                selectTool(withTag: tool.rawValue)
                return true
            }
            return false
        }

        // Preview / Pin mode shortcuts
        if event.keyCode == 53 {
            if overlay.hasActiveTextSelection { overlay.resetSelection() }
            else { close() }
            return true
        }
        if event.keyCode == 36, !overlay.hasActiveTextSelection {
            copyImage(forceClose: false)
            return true
        }
        if noMods, !overlay.hasActiveTextSelection {
            switch key {
            case "e": beginEditing(); return true
            case "r": beginInPlaceTextEditing(); return true
            case "1": rotateLeft(); return true
            case "2": rotateRight(); return true
            case "3": flipHorizontal(); return true
            case "4": flipVertical(); return true
            case "m": toggleThumbnail(); return true
            case "g": toggleGrayscale(); return true
            case "i": toggleInvert(); return true
            case "x": toggleClickThroughAction(); return true
            case "[": adjustOpacity(by: -0.1); return true
            case "]": adjustOpacity(by: 0.1); return true
            case "c":
                if sampleColorUnderCursor() { return true }
            default: break
            }
        }
        guard command else { return false }
        switch key {
        case "c" where shift: copyImageFile()
        case "c":
            if let text = selectedText { copyText(text) }
            else if overlay.hasActiveTextSelection { return false }
            else { copyImage(forceClose: false) }
        case "s" where shift: saveImageAs()
        case "s": quickSaveImage()
        case "t": togglePin()
        case "+", "=": zoom(by: 1.12)
        case "-": zoom(by: 1 / 1.12)
        case "0": resetZoom()
        case "w": close()
        default: return false
        }
        return true
    }
}

private extension Double {
    func rounded(toPlaces places: Int) -> Double {
        let factor = pow(10.0, Double(places))
        return (self * factor).rounded() / factor
    }
}

@MainActor private final class ScreenshotPanel: NSPanel {
    var onKey: ((NSEvent) -> Bool)?
    var onMouseSelection: (() -> Void)?
    var onContextMenu: ((NSEvent) -> Void)?
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { true }

    override func sendEvent(_ event: NSEvent) {
        if event.type == .keyDown, attachedSheet == nil, onKey?(event) == true { return }
        if attachedSheet == nil, let onContextMenu,
           event.type == .rightMouseDown || (event.type == .leftMouseDown && event.modifierFlags.contains(.control)) {
            onContextMenu(event)
            return
        }
        super.sendEvent(event)
        if event.type == .leftMouseDown || event.type == .leftMouseUp { onMouseSelection?() }
    }
}

@MainActor private final class FloatingImageView: NSImageView {
    var onZoom: ((CGFloat) -> Void)?
    var onAdjustOpacity: ((Double) -> Void)?
    var onDoubleClick: (() -> Void)?

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func mouseDown(with event: NSEvent) {
        if event.clickCount == 2 { onDoubleClick?() }
        else { window?.performDrag(with: event) }
    }

    override func magnify(with event: NSEvent) { onZoom?(max(0.1, 1 + event.magnification)) }

    override func scrollWheel(with event: NSEvent) {
        guard event.scrollingDeltaY != 0 else { return }
        if event.modifierFlags.contains(.command) || event.modifierFlags.contains(.option) {
            let delta = event.scrollingDeltaY > 0 ? 0.05 : -0.05
            onAdjustOpacity?(delta)
        } else {
            let delta = event.scrollingDeltaY * (event.hasPreciseScrollingDeltas ? 0.006 : 0.10)
            onZoom?(exp(max(-0.25, min(0.25, delta))))
        }
    }
}
