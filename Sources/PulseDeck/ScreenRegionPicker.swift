import AppKit
import Carbon

@MainActor final class ScreenRegionPicker {
    private var windows: [SelectionPanel] = []
    private var continuation: CheckedContinuation<ScreenPickOutcome, Error>?
    private var screensObserver: NSObjectProtocol?
    private var previousApp: NSRunningApplication?
    private let aspect: CaptureAspect?
    private let snapshots: [CGDirectDisplayID: CGImage]
    private let preferences: ScreenshotPreferences
    private let defaultAction: CaptureCompletionAction

    init(aspect: CaptureAspect?,
         snapshots: [CGDirectDisplayID: CGImage] = [:],
         preferences: ScreenshotPreferences = .load(),
         defaultAction: CaptureCompletionAction = .preview) {
        self.aspect = aspect
        self.snapshots = snapshots
        self.preferences = preferences
        self.defaultAction = defaultAction
    }

    func pick() async throws -> ScreenPickOutcome {
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                guard !Task.isCancelled else {
                    continuation.resume(throwing: CancellationError())
                    return
                }
                self.continuation = continuation
                present()
            }
        } onCancel: {
            Task { @MainActor in self.finish(.failure(CancellationError())) }
        }
    }

    private func present() {
        previousApp = NSWorkspace.shared.frontmostApplication
        let cursor = NSEvent.mouseLocation
        for screen in NSScreen.screens {
            guard let identifier = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber else {
                continue
            }
            let displayID = identifier.uint32Value
            let scale = screen.backingScaleFactor
            let detected = preferences.autoDetectWindows ? ScreenWindowDetector.windows(for: screen) : []
            let panel = SelectionPanel(contentRect: screen.frame, styleMask: [.borderless], backing: .buffered, defer: false)
            panel.title = String(localized: "Select Screenshot Area")
            panel.isOpaque = snapshots[displayID] != nil
            panel.backgroundColor = .clear
            panel.hasShadow = false
            panel.hidesOnDeactivate = false
            panel.isReleasedWhenClosed = false
            panel.level = .screenSaver
            panel.acceptsMouseMovedEvents = true
            panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
            let view = SelectionView(
                frame: CGRect(origin: .zero, size: screen.frame.size),
                displayID: displayID,
                scale: scale,
                snapshot: snapshots[displayID],
                detectedWindows: detected,
                aspect: aspect,
                preferences: preferences,
                defaultAction: defaultAction
            )
            view.onComplete = { [weak self] outcome in
                self?.finish(.success(outcome))
            }
            view.onCancel = { [weak self] in
                self?.finish(.failure(CancellationError()))
            }
            panel.onKey = { [weak view] event in view?.handleKey(event) ?? false }
            panel.onFlagsChanged = { [weak view] event in view?.handleFlagsChanged(event) }
            panel.onCancel = { [weak self] in self?.finish(.failure(CancellationError())) }
            panel.contentView = view
            windows.append(panel)
        }
        guard let keyPanel = windows.first(where: { $0.frame.contains(cursor) }) ?? windows.first else {
            finish(.failure(ScreenRegionCapture.Failure.display))
            return
        }
        screensObserver = NotificationCenter.default.addObserver(forName: NSApplication.didChangeScreenParametersNotification,
                                                                  object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in self?.finish(.failure(CancellationError())) }
        }
        NSApp.activate(ignoringOtherApps: true)
        for window in windows { window.orderFrontRegardless() }
        keyPanel.makeKeyAndOrderFront(nil)
    }

    private func finish(_ result: Result<ScreenPickOutcome, Error>) {
        guard let continuation else { return }
        self.continuation = nil
        if let screensObserver { NotificationCenter.default.removeObserver(screensObserver) }
        screensObserver = nil
        for window in windows { window.orderOut(nil) }
        windows.removeAll()
        if case .failure(let error) = result, error is CancellationError,
           let previousApp, previousApp != .current, NSApp.isActive {
            previousApp.activate()
        } else if case .success(.colorCopied) = result,
                  let previousApp, previousApp != .current, NSApp.isActive {
            previousApp.activate()
        }
        continuation.resume(with: result)
    }
}

@MainActor private final class SelectionPanel: NSPanel {
    var onCancel: (() -> Void)?
    var onKey: ((NSEvent) -> Bool)?
    var onFlagsChanged: ((NSEvent) -> Void)?
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }

    override func keyDown(with event: NSEvent) {
        if onKey?(event) == true { return }
        if event.keyCode == UInt16(kVK_Escape) {
            onCancel?()
        } else {
            super.keyDown(with: event)
        }
    }

    override func flagsChanged(with event: NSEvent) {
        onFlagsChanged?(event)
        super.flagsChanged(with: event)
    }

    override func cancelOperation(_ sender: Any?) { onCancel?() }
}

@MainActor private final class SelectionView: NSView {
    private enum DragMode {
        case create(start: CGPoint)
        case move(start: CGPoint, initial: CGRect)
        case resize(handle: SelectionHandle, initial: CGRect)
    }

    private enum SelectionHandle: CaseIterable {
        case topLeft, top, topRight, right, bottomRight, bottom, bottomLeft, left
    }

    private struct ActionButtonRect {
        let action: CaptureCompletionAction
        let symbol: String
        let title: String
        let frame: CGRect
    }

    private let displayID: CGDirectDisplayID
    private let displayScale: CGFloat
    private var snapshot: CGImage?
    private let initialSnapshot: CGImage?
    private let detectedWindows: [DetectedWindow]
    private let fixedAspect: CaptureAspect?
    private let preferences: ScreenshotPreferences
    private let defaultAction: CaptureCompletionAction

    private var hoveredWindow: DetectedWindow?
    private var selection: CGRect?
    private var dragMode: DragMode?
    private var cursorLocation: CGPoint?
    private var colorFormat: ColorCopyFormat = .hex
    private var lastShiftPressed = false
    private var historyIndex: Int?
    private var actionButtons: [ActionButtonRect] = []
    private var tracking: NSTrackingArea?

    var onComplete: ((ScreenPickOutcome) -> Void)?
    var onCancel: (() -> Void)?
    override var isFlipped: Bool { true }
    override var acceptsFirstResponder: Bool { true }

    init(frame: CGRect, displayID: CGDirectDisplayID, scale: CGFloat,
         snapshot: CGImage?, detectedWindows: [DetectedWindow],
         aspect: CaptureAspect?, preferences: ScreenshotPreferences,
         defaultAction: CaptureCompletionAction) {
        self.displayID = displayID
        self.displayScale = scale
        self.snapshot = snapshot
        self.initialSnapshot = snapshot
        self.detectedWindows = detectedWindows
        self.fixedAspect = aspect
        self.preferences = preferences
        self.defaultAction = defaultAction
        super.init(frame: frame)
    }

    required init?(coder: NSCoder) { nil }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let tracking { removeTrackingArea(tracking) }
        let area = NSTrackingArea(
            rect: bounds,
            options: [.mouseMoved, .mouseEnteredAndExited, .activeAlways, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        tracking = area
    }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override func resetCursorRects() { addCursorRect(bounds, cursor: .crosshair) }

    private var activeRect: CGRect? { selection ?? hoveredWindow?.frame }

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        guard let context = NSGraphicsContext.current?.cgContext else { return }

        if let snapshot {
            context.saveGState()
            // SelectionView is flipped (origin top-left), flip back to draw CGImage upright.
            context.translateBy(x: 0, y: bounds.height)
            context.scaleBy(x: 1, y: -1)
            context.draw(snapshot, in: bounds)
            context.restoreGState()
        } else {
            context.clear(dirtyRect)
        }

        // Dimmed overlay outside active selection / hovered window
        let shading = NSBezierPath(rect: bounds)
        if let active = activeRect { shading.appendRect(active) }
        shading.windingRule = .evenOdd
        NSColor.black.withAlphaComponent(0.34).setFill()
        shading.fill()

        let accent = preferences.borderColor
        if let active = activeRect {
            accent.setStroke()
            let border = NSBezierPath(rect: active)
            border.lineWidth = selection != nil ? 2 : 1.5
            if selection == nil {
                border.setLineDash([6, 4], count: 2, phase: 0)
            }
            border.stroke()

            if let selection {
                drawHandles(for: selection, accent: accent)
                drawActionBar(for: selection)
            } else {
                actionButtons = []
            }
            drawSizeBadge(for: active)
        } else {
            actionButtons = []
            drawTopHint()
        }

        if let cursorLocation, dragMode == nil || isCreatingOrResizing {
            drawMagnifier(at: cursorLocation, in: context)
        }
    }

    private var isCreatingOrResizing: Bool {
        switch dragMode {
        case .create, .resize: return true
        case .move, nil: return false
        }
    }

    private func drawHandles(for rect: CGRect, accent: NSColor) {
        let size: CGFloat = 7
        for handle in SelectionHandle.allCases {
            let point = handlePoint(handle, in: rect)
            let box = CGRect(x: point.x - size / 2, y: point.y - size / 2, width: size, height: size)
            NSColor.white.setFill()
            NSBezierPath(ovalIn: box).fill()
            accent.setStroke()
            let ring = NSBezierPath(ovalIn: box)
            ring.lineWidth = 1.5
            ring.stroke()
        }
    }

    private func drawSizeBadge(for rect: CGRect) {
        let pxW = Int((rect.width * displayScale).rounded())
        let pxH = Int((rect.height * displayScale).rounded())
        let labelText: String
        if displayScale > 1.01 {
            labelText = "\(Int(rect.width)) × \(Int(rect.height)) pt  (\(pxW) × \(pxH) px)"
        } else {
            labelText = "\(pxW) × \(pxH) px"
        }
        let extra = historyIndex.map { "  ·  #\($0 + 1)/\(ScreenshotHistory.shared.count)" } ?? ""
        let text = (labelText + extra) as NSString
        let style: [NSAttributedString.Key: Any] = [
            .font: NSFont.monospacedDigitSystemFont(ofSize: 12, weight: .semibold),
            .foregroundColor: NSColor.white
        ]
        let size = text.size(withAttributes: style)
        let padX: CGFloat = 9, padY: CGFloat = 4
        let badgeW = size.width + padX * 2, badgeH = size.height + padY * 2
        let y = rect.minY - badgeH - 6 >= 6 ? rect.minY - badgeH - 6 : min(bounds.height - badgeH - 6, rect.minY + 6)
        let x = min(max(6, rect.minX), bounds.width - badgeW - 6)
        let badge = CGRect(x: x, y: y, width: badgeW, height: badgeH)
        NSColor.black.withAlphaComponent(0.78).setFill()
        NSBezierPath(roundedRect: badge, xRadius: 6, yRadius: 6).fill()
        text.draw(at: CGPoint(x: badge.minX + padX, y: badge.minY + padY), withAttributes: style)
    }

    private func drawActionBar(for rect: CGRect) {
        let items: [(CaptureCompletionAction, String, String)] = [
            (.edit, "pencil.tip", String(localized: "Edit (E)")),
            (.pin, "pin", String(localized: "Pin (T)")),
            (.quickSave, "square.and.arrow.down", String(localized: "Save (⌘S)")),
            (.ocrClipboard, "text.viewfinder", String(localized: "OCR (O)")),
            (.copy, "doc.on.doc", String(localized: "Copy (Space)")),
            (.preview, "checkmark", String(localized: "Open (⏎)"))
        ]
        let btnW: CGFloat = 32, btnH: CGFloat = 28, spacing: CGFloat = 4, pad: CGFloat = 6
        let totalW = pad * 2 + CGFloat(items.count) * btnW + CGFloat(items.count - 1) * spacing
        let totalH = btnH + pad * 2
        let preferredY = rect.maxY + 8
        let y = preferredY + totalH <= bounds.height - 6
            ? preferredY
            : (rect.minY - totalH - 8 >= 6 ? rect.minY - totalH - 8 : max(6, rect.maxY - totalH - 8))
        let x = min(max(6, rect.maxX - totalW), bounds.width - totalW - 6)
        let bar = CGRect(x: x, y: y, width: totalW, height: totalH)
        NSColor.black.withAlphaComponent(0.82).setFill()
        NSBezierPath(roundedRect: bar, xRadius: 9, yRadius: 9).fill()
        NSColor.white.withAlphaComponent(0.18).setStroke()
        let outline = NSBezierPath(roundedRect: bar, xRadius: 9, yRadius: 9)
        outline.lineWidth = 1
        outline.stroke()

        var built: [ActionButtonRect] = []
        for (index, item) in items.enumerated() {
            let bx = bar.minX + pad + CGFloat(index) * (btnW + spacing)
            let frame = CGRect(x: bx, y: bar.minY + pad, width: btnW, height: btnH)
            if let cursorLocation, frame.contains(cursorLocation) {
                NSColor.white.withAlphaComponent(0.22).setFill()
                NSBezierPath(roundedRect: frame, xRadius: 6, yRadius: 6).fill()
            }
            if let image = NSImage(systemSymbolName: item.1, accessibilityDescription: item.2) {
                let config = NSImage.SymbolConfiguration(pointSize: 13, weight: .semibold)
                    .applying(.init(paletteColors: [item.0 == defaultAction ? preferences.borderColor : .white]))
                let tinted = image.withSymbolConfiguration(config) ?? image
                let iconSize = tinted.size
                let target = CGRect(
                    x: frame.midX - iconSize.width / 2,
                    y: frame.midY - iconSize.height / 2,
                    width: iconSize.width,
                    height: iconSize.height
                )
                tinted.draw(in: target)
            }
            built.append(ActionButtonRect(action: item.0, symbol: item.1, title: item.2, frame: frame))
        }
        actionButtons = built
    }

    private func drawTopHint() {
        let base = String(localized: "Drag or click a window · C copy color · Shift format · ,/. history · Esc cancel")
        let hint = (fixedAspect.map { "\($0.rawValue)  ·  \(base)" } ?? base) as NSString
        let style: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: 13.5, weight: .medium),
            .foregroundColor: NSColor.white
        ]
        let size = hint.size(withAttributes: style)
        let label = CGRect(x: bounds.midX - size.width / 2, y: 40, width: size.width, height: size.height)
        NSColor.black.withAlphaComponent(0.76).setFill()
        NSBezierPath(roundedRect: label.insetBy(dx: -14, dy: -8), xRadius: 9, yRadius: 9).fill()
        hint.draw(in: label, withAttributes: style)
    }

    private func drawMagnifier(at point: CGPoint, in context: CGContext) {
        guard let snapshot else { return }
        // Don't obscure action bar buttons when hovering over them
        if actionButtons.contains(where: { $0.frame.insetBy(dx: -8, dy: -8).contains(point) }) { return }

        let gridCount = 11 // 11x11 pixels around cursor
        let cellSize: CGFloat = 11
        let previewSide = CGFloat(gridCount) * cellSize
        let infoHeight: CGFloat = 54
        let loupeSize = CGSize(width: previewSide, height: previewSide + infoHeight)

        var origin = CGPoint(x: point.x + 22, y: point.y + 22)
        if origin.x + loupeSize.width > bounds.width - 8 { origin.x = point.x - loupeSize.width - 22 }
        if origin.y + loupeSize.height > bounds.height - 8 { origin.y = point.y - loupeSize.height - 22 }
        origin.x = max(8, min(bounds.width - loupeSize.width - 8, origin.x))
        origin.y = max(8, min(bounds.height - loupeSize.height - 8, origin.y))

        let container = CGRect(origin: origin, size: loupeSize)
        let previewRect = CGRect(x: container.minX, y: container.minY, width: previewSide, height: previewSide)

        let px = max(0, min(snapshot.width - 1, Int((point.x * displayScale).rounded())))
        let py = max(0, min(snapshot.height - 1, Int((point.y * displayScale).rounded())))
        let half = gridCount / 2
        let sampleRect = CGRect(x: px - half, y: py - half, width: gridCount, height: gridCount)

        context.saveGState()
        let clipPath = NSBezierPath(roundedRect: container, xRadius: 9, yRadius: 9)
        clipPath.addClip()

        NSColor.black.withAlphaComponent(0.88).setFill()
        NSBezierPath(rect: container).fill()

        // Draw magnified pixel grid
        let validSample = sampleRect.intersection(CGRect(x: 0, y: 0, width: snapshot.width, height: snapshot.height))
        if !validSample.isNull, let patch = snapshot.cropping(to: validSample) {
            let destX = previewRect.minX + (validSample.minX - sampleRect.minX) * cellSize
            let destY = previewRect.minY + (validSample.minY - sampleRect.minY) * cellSize
            let dest = CGRect(x: destX, y: destY, width: validSample.width * cellSize, height: validSample.height * cellSize)
            context.saveGState()
            context.interpolationQuality = .none
            context.translateBy(x: 0, y: dest.minY + dest.maxY)
            context.scaleBy(x: 1, y: -1)
            context.draw(patch, in: dest)
            context.restoreGState()
        }

        // Crosshair over center pixel
        let centerBox = CGRect(
            x: previewRect.minX + CGFloat(half) * cellSize,
            y: previewRect.minY + CGFloat(half) * cellSize,
            width: cellSize,
            height: cellSize
        )
        NSColor.white.withAlphaComponent(0.45).setStroke()
        let hLine = NSBezierPath()
        hLine.move(to: CGPoint(x: previewRect.minX, y: centerBox.midY))
        hLine.line(to: CGPoint(x: previewRect.maxX, y: centerBox.midY))
        hLine.move(to: CGPoint(x: centerBox.midX, y: previewRect.minY))
        hLine.line(to: CGPoint(x: centerBox.midX, y: previewRect.maxY))
        hLine.lineWidth = 1
        hLine.stroke()

        preferences.borderColor.setStroke()
        let focus = NSBezierPath(rect: centerBox)
        focus.lineWidth = 1.5
        focus.stroke()

        // Color + coordinates readout
        let sampled = PixelColor.sample(from: snapshot, x: px, y: py) ?? PixelColor(red: 0, green: 0, blue: 0)
        let infoTop = previewRect.maxY + 6
        let swatch = CGRect(x: container.minX + 8, y: infoTop + 2, width: 14, height: 14)
        sampled.nsColor.setFill()
        NSBezierPath(roundedRect: swatch, xRadius: 3, yRadius: 3).fill()
        NSColor.white.withAlphaComponent(0.6).setStroke()
        NSBezierPath(roundedRect: swatch, xRadius: 3, yRadius: 3).stroke()

        let valueAttrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.monospacedSystemFont(ofSize: 10.5, weight: .semibold),
            .foregroundColor: NSColor.white
        ]
        let metaAttrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.monospacedDigitSystemFont(ofSize: 10, weight: .regular),
            .foregroundColor: NSColor.white.withAlphaComponent(0.75)
        ]
        NSString(string: sampled.formatted(as: colorFormat))
            .draw(at: CGPoint(x: swatch.maxX + 6, y: infoTop + 1), withAttributes: valueAttrs)
        NSString(string: "(\(px), \(py))  \(colorFormat.label)")
            .draw(at: CGPoint(x: container.minX + 8, y: infoTop + 20), withAttributes: metaAttrs)
        NSString(string: String(localized: "C: Copy  ⇧: Format"))
            .draw(at: CGPoint(x: container.minX + 8, y: infoTop + 34), withAttributes: metaAttrs)

        context.restoreGState()
        NSColor.white.withAlphaComponent(0.28).setStroke()
        clipPath.lineWidth = 1
        clipPath.stroke()
    }

    private func handlePoint(_ handle: SelectionHandle, in rect: CGRect) -> CGPoint {
        switch handle {
        case .topLeft: return CGPoint(x: rect.minX, y: rect.minY)
        case .top: return CGPoint(x: rect.midX, y: rect.minY)
        case .topRight: return CGPoint(x: rect.maxX, y: rect.minY)
        case .right: return CGPoint(x: rect.maxX, y: rect.midY)
        case .bottomRight: return CGPoint(x: rect.maxX, y: rect.maxY)
        case .bottom: return CGPoint(x: rect.midX, y: rect.maxY)
        case .bottomLeft: return CGPoint(x: rect.minX, y: rect.maxY)
        case .left: return CGPoint(x: rect.minX, y: rect.midY)
        }
    }

    private func hitHandle(at point: CGPoint, in rect: CGRect) -> SelectionHandle? {
        for handle in SelectionHandle.allCases {
            let hp = handlePoint(handle, in: rect)
            if hypot(hp.x - point.x, hp.y - point.y) <= 9 { return handle }
        }
        return nil
    }

    override func mouseMoved(with event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)
        cursorLocation = point
        if selection == nil {
            hoveredWindow = ScreenWindowDetector.hitTest(at: point, in: detectedWindows)
        }
        needsDisplay = true
    }

    override func mouseExited(with event: NSEvent) {
        cursorLocation = nil
        needsDisplay = true
    }

    override func mouseDown(with event: NSEvent) {
        window?.makeKey()
        let point = convert(event.locationInWindow, from: nil)
        cursorLocation = point

        // 1. Click on inline action bar button
        if let hit = actionButtons.first(where: { $0.frame.contains(point) }) {
            confirmSelection(action: hit.action)
            return
        }

        // 2. Existing selection interaction (double click confirm, handle resize, or move)
        if let selection {
            if event.clickCount == 2 && selection.contains(point) {
                confirmSelection(action: defaultAction)
                return
            }
            if let handle = hitHandle(at: point, in: selection) {
                dragMode = .resize(handle: handle, initial: selection)
                return
            }
            if selection.contains(point) {
                dragMode = .move(start: point, initial: selection)
                return
            }
        }

        // 3. Start a brand new selection drag
        dragMode = .create(start: point)
        needsDisplay = true
    }

    override func mouseDragged(with event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)
        cursorLocation = point
        guard let dragMode else { return }
        switch dragMode {
        case let .create(start):
            let aspect: CaptureAspect? = fixedAspect ?? (event.modifierFlags.contains(.shift) ? .square : nil)
            selection = ScreenRegion.rectangle(from: start, to: point, in: bounds, aspect: aspect)
        case let .move(start, initial):
            let dx = point.x - start.x
            let dy = point.y - start.y
            selection = ScreenRegion.nudged(initial, dx: dx, dy: dy, in: bounds)
        case let .resize(handle, initial):
            selection = resizedRect(from: initial, handle: handle, to: point,
                                    keepRatio: event.modifierFlags.contains(.shift) || fixedAspect != nil)
        }
        needsDisplay = true
    }

    override func mouseUp(with event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)
        cursorLocation = point
        defer {
            dragMode = nil
            needsDisplay = true
        }
        guard let dragMode else { return }
        if case let .create(start) = dragMode {
            let aspect: CaptureAspect? = fixedAspect ?? (event.modifierFlags.contains(.shift) ? .square : nil)
            if let rect = ScreenRegion.rectangle(from: start, to: point, in: bounds, aspect: aspect) {
                selection = rect
            } else if let detected = hoveredWindow ?? ScreenWindowDetector.hitTest(at: point, in: detectedWindows) {
                // Single click selects the detected window!
                selection = detected.frame
            }
        }
    }

    override func rightMouseDown(with event: NSEvent) {
        if preferences.rightClickCaptureAction == .cancelOrReset, selection != nil {
            selection = nil
            historyIndex = nil
            snapshot = initialSnapshot
            needsDisplay = true
        } else {
            onCancel?()
        }
    }

    func handleFlagsChanged(_ event: NSEvent) {
        let shiftDown = event.modifierFlags.contains(.shift)
        if shiftDown && !lastShiftPressed && dragMode == nil {
            colorFormat = colorFormat.next
            needsDisplay = true
        }
        lastShiftPressed = shiftDown
    }

    func handleKey(_ event: NSEvent) -> Bool {
        let flags = event.modifierFlags
        let key = event.charactersIgnoringModifiers?.lowercased()
        let step: CGFloat = flags.contains(.shift) ? 10 : 1

        // Escape: clear selection or cancel
        if event.keyCode == UInt16(kVK_Escape) {
            onCancel?()
            return true
        }

        // C: copy pixel color under cursor (when not pressing Cmd)
        if key == "c" && !flags.contains(.command) && !flags.contains(.control) {
            if let cursorLocation, let snapshot {
                let px = max(0, min(snapshot.width - 1, Int((cursorLocation.x * displayScale).rounded())))
                let py = max(0, min(snapshot.height - 1, Int((cursorLocation.y * displayScale).rounded())))
                if let color = PixelColor.sample(from: snapshot, x: px, y: py) {
                    let formatted = color.formatted(as: colorFormat)
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(formatted, forType: .string)
                    onComplete?(.colorCopied(color, colorFormat))
                    return true
                }
            }
        }

        // , and . : cycle screenshot history
        if key == "," || key == "." {
            navigateHistory(delta: key == "," ? -1 : 1)
            return true
        }

        // G: exact coordinates/dimensions input dialog
        if key == "g" && !flags.contains(.command) {
            promptExactDimensions()
            return true
        }

        // Actions when a selection (or hovered window) exists
        if event.keyCode == UInt16(kVK_Return) || event.keyCode == UInt16(kVK_ANSI_KeypadEnter) {
            confirmSelection(action: defaultAction)
            return true
        }
        if event.keyCode == UInt16(kVK_Space) {
            confirmSelection(action: .copy)
            return true
        }
        if flags.contains(.command) && key == "c" {
            confirmSelection(action: .copy)
            return true
        }
        if flags.contains(.command) && key == "s" {
            confirmSelection(action: .quickSave)
            return true
        }
        if (key == "t" && !flags.contains(.control)) {
            confirmSelection(action: .pin)
            return true
        }
        if key == "e" && !flags.contains(.command) {
            confirmSelection(action: .edit)
            return true
        }
        if key == "o" && !flags.contains(.command) {
            confirmSelection(action: .ocrClipboard)
            return true
        }

        // Arrow keys & WASD: 1px nudge / Option+Arrow resize
        if let current = selection {
            var dx: CGFloat = 0, dy: CGFloat = 0, dw: CGFloat = 0, dh: CGFloat = 0
            let resizing = flags.contains(.option)
            switch Int(event.keyCode) {
            case kVK_LeftArrow: if resizing { dw = -step } else { dx = -step }
            case kVK_RightArrow: if resizing { dw = step } else { dx = step }
            case kVK_UpArrow: if resizing { dh = -step } else { dy = -step }
            case kVK_DownArrow: if resizing { dh = step } else { dy = step }
            default:
                if !flags.contains(.command) && !flags.contains(.control) {
                    switch key {
                    case "a": if resizing { dw = -step } else { dx = -step }
                    case "d": if resizing { dw = step } else { dx = step }
                    case "w": if resizing { dh = -step } else { dy = -step }
                    case "s": if resizing { dh = step } else { dy = step }
                    default: return false
                    }
                } else {
                    return false
                }
            }
            selection = ScreenRegion.nudged(current, dx: dx, dy: dy, dw: dw, dh: dh, in: bounds)
            needsDisplay = true
            return true
        }

        return false
    }

    private func confirmSelection(action: CaptureCompletionAction) {
        guard let rect = selection ?? hoveredWindow?.frame, rect.width >= 2, rect.height >= 2 else { return }
        let region = ScreenRegion(displayID: displayID, rect: rect, scale: displayScale)
        onComplete?(.region(region, snapshot: snapshot, action: action))
    }

    private func navigateHistory(delta: Int) {
        let history = ScreenshotHistory.shared
        guard history.count > 0 else { return }
        let next: Int
        if let current = historyIndex {
            next = max(0, min(history.count - 1, current + delta))
        } else {
            next = history.count - 1
        }
        guard let entry = history.entry(at: next) else { return }
        historyIndex = next
        selection = entry.region.rect.intersection(bounds)
        if let historicalSnapshot = entry.displaySnapshot, entry.region.displayID == displayID {
            snapshot = historicalSnapshot
        }
        needsDisplay = true
    }

    private func promptExactDimensions() {
        let current = selection ?? CGRect(x: 100, y: 100, width: 400, height: 300)
        let alert = NSAlert()
        alert.messageText = String(localized: "Set Exact Selection Area")
        alert.informativeText = String(localized: "Enter X, Y, Width, Height in points (e.g. 100, 100, 800, 600).")
        let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 240, height: 24))
        field.stringValue = "\(Int(current.minX)), \(Int(current.minY)), \(Int(current.width)), \(Int(current.height))"
        alert.accessoryView = field
        alert.addButton(withTitle: String(localized: "Apply"))
        alert.addButton(withTitle: String(localized: "Cancel"))
        if alert.runModal() == .alertFirstButtonReturn {
            let parts = field.stringValue.split(whereSeparator: { $0 == "," || $0 == " " || $0 == "x" || $0 == "×" })
                .compactMap { Double($0) }
            if parts.count == 4 {
                let rect = CGRect(x: parts[0], y: parts[1], width: max(2, parts[2]), height: max(2, parts[3]))
                    .intersection(bounds).integral
                if rect.width >= 2 && rect.height >= 2 {
                    selection = rect
                    needsDisplay = true
                }
            } else if parts.count == 2 {
                let rect = CGRect(x: current.minX, y: current.minY, width: max(2, parts[0]), height: max(2, parts[1]))
                    .intersection(bounds).integral
                if rect.width >= 2 && rect.height >= 2 {
                    selection = rect
                    needsDisplay = true
                }
            }
        }
    }

    private func resizedRect(from initial: CGRect, handle: SelectionHandle, to point: CGPoint, keepRatio: Bool) -> CGRect {
        let clamped = CGPoint(x: max(bounds.minX, min(bounds.maxX, point.x)),
                              y: max(bounds.minY, min(bounds.maxY, point.y)))
        var minX = initial.minX, minY = initial.minY, maxX = initial.maxX, maxY = initial.maxY
        switch handle {
        case .topLeft: minX = clamped.x; minY = clamped.y
        case .top: minY = clamped.y
        case .topRight: maxX = clamped.x; minY = clamped.y
        case .right: maxX = clamped.x
        case .bottomRight: maxX = clamped.x; maxY = clamped.y
        case .bottom: maxY = clamped.y
        case .bottomLeft: minX = clamped.x; maxY = clamped.y
        case .left: minX = clamped.x
        }
        var rect = CGRect(
            x: min(minX, maxX), y: min(minY, maxY),
            width: max(2, abs(maxX - minX)), height: max(2, abs(maxY - minY))
        )
        if keepRatio && initial.height > 0 {
            let ratio = fixedAspect.map { $0.units.width / $0.units.height } ?? (initial.width / initial.height)
            let adjustedHeight = max(2, rect.width / ratio)
            if rect.minY + adjustedHeight <= bounds.maxY {
                rect.size.height = adjustedHeight
            } else {
                rect.size.width = max(2, rect.height * ratio)
            }
        }
        return rect.integral.intersection(bounds)
    }
}
