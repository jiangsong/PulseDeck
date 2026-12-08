import AppKit

@MainActor final class ScreenshotTextInput: NSScrollView, NSTextViewDelegate {
    let textView = NSTextView()
    let markIndex: Int?
    let original: ScreenshotTextAnnotation
    let originalPatch: ScreenshotTextPatch?
    private(set) var annotation: ScreenshotTextAnnotation
    var onResize: (() -> Void)?
    private var displayedStyle: ScreenshotTextStyle?
    private var displayedScale: CGFloat = 0

    init(_ annotation: ScreenshotTextAnnotation, replacing index: Int?, patch: ScreenshotTextPatch? = nil) {
        self.annotation = annotation
        self.original = annotation
        self.originalPatch = patch
        markIndex = index
        super.init(frame: .zero)
        borderType = patch != nil ? .noBorder : .lineBorder
        if patch != nil {
            wantsLayer = true
            layer?.borderWidth = 1
            layer?.borderColor = NSColor.systemCyan.withAlphaComponent(0.9).cgColor
        }
        drawsBackground = false
        hasVerticalScroller = true
        scrollerStyle = .overlay
        autohidesScrollers = true
        textView.isRichText = false
        textView.importsGraphics = false
        textView.allowsUndo = true
        textView.isVerticallyResizable = true
        textView.isHorizontallyResizable = false
        textView.autoresizingMask = [.width]
        textView.maxSize = CGSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        textView.textContainer?.widthTracksTextView = true
        textView.textContainer?.lineFragmentPadding = 0
        textView.string = annotation.text
        textView.delegate = self
        textView.setAccessibilityLabel(String(localized: "Annotation Text"))
        documentView = textView
    }

    required init?(coder: NSCoder) { nil }

    func setStyle(_ style: ScreenshotTextStyle) {
        annotation.style = style
        onResize?()
    }

    func textDidChange(_ notification: Notification) {
        annotation.text = textView.string
        onResize?()
    }

    func place(in imageRect: CGRect, crop: CGRect, scale: CGFloat) {
        let style = annotation.style
        if displayedStyle != style || displayedScale != scale {
            var attributes: [NSAttributedString.Key: Any] = [
                .font: style.font(at: scale), .foregroundColor: style.foreground
            ]
            if abs(style.kern) > 0.01 {
                attributes[.kern] = style.kern * scale
            }
            if style.outlineWidth > 0 {
                attributes[.strokeWidth] = -100 * style.outlineWidth / style.size
                attributes[.strokeColor] = style.outline
            }
            if let storage = textView.textStorage {
                storage.setAttributes(attributes, range: NSRange(location: 0, length: storage.length))
            }
            textView.typingAttributes = attributes
            textView.insertionPointColor = NSColor.controlAccentColor
            let fallbackBg = originalPatch?.background.primaryColor.nsColor
                ?? NSColor.textBackgroundColor.withAlphaComponent(0.87)
            textView.backgroundColor = style.background ?? fallbackBg
            textView.textContainerInset = NSSize(width: annotation.horizontalPadding * scale,
                                                 height: annotation.padding * scale)
            displayedStyle = style
            displayedScale = scale
        }

        let size = annotation.box.size
        let frame: CGRect
        if originalPatch != nil {
            // Borderless scroll view with layer outline: inner content maps 1:1 to annotation.box
            // with zero border-inset shift and zero downward-only clamping!
            let height = min(imageRect.height, max(10, size.height * scale))
            let bottomLeft = CGPoint(x: 0, y: -height / scale).applying(annotation.transform)
            let origin = CGPoint(x: imageRect.minX + (bottomLeft.x - crop.minX) * scale,
                                 y: imageRect.minY + (bottomLeft.y - crop.minY) * scale)
            frame = CGRect(origin: origin, size: CGSize(width: max(16, annotation.width * scale), height: height))
        } else {
            let height = max(24, min(size.height * scale + 3, imageRect.height))
            let bottomLeft = CGPoint(x: 0, y: -height / scale).applying(annotation.transform)
            let origin = CGPoint(x: imageRect.minX + (bottomLeft.x - crop.minX) * scale,
                                 y: imageRect.minY + (bottomLeft.y - crop.minY) * scale)
            frame = CGRect(origin: origin, size: CGSize(width: max(16, annotation.width * scale), height: height))
        }
        if abs(frameRotation - annotation.angle * 180 / .pi) > 0.01 || self.frame.origin != frame.origin
            || abs(bounds.height - frame.height) > 0.5 || abs(bounds.width - frame.width) > 0.5 {
            frameRotation = 0
            self.frame = frame
            textView.frame = CGRect(origin: .zero, size: contentSize)
            textView.textContainer?.containerSize = NSSize(
                width: max(1, contentSize.width - annotation.horizontalPadding * 2 * scale),
                height: .greatestFiniteMagnitude
            )
            frameRotation = annotation.angle * 180 / .pi
        }
    }
}
