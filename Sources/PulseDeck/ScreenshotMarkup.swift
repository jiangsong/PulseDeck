import AppKit
import CoreImage
import CoreText

enum MagnifyShape: String, CaseIterable, Equatable {
    case circle, rectangle
}

struct ScreenshotMarkStyle: Equatable {
    var color: NSColor = NSColor(srgbRed: 0.96, green: 0.19, blue: 0.23, alpha: 1)
    var lineWidth: CGFloat? = nil
    var filled: Bool = false
    var dashed: Bool = false
    var cornerRadius: CGFloat = 0
    var opacity: CGFloat = 1.0
    var mosaicScale: CGFloat = 14
    var magnifyFactor: CGFloat = 2.0
    var magnifyShape: MagnifyShape = .circle

    static let `default` = ScreenshotMarkStyle()
    static let defaultHighlight = ScreenshotMarkStyle(
        color: NSColor(srgbRed: 1, green: 0.84, blue: 0, alpha: 0.48),
        opacity: 1.0
    )
    static let defaultRedact = ScreenshotMarkStyle(color: .black, filled: true)

    func resolvedLineWidth(defaultWeight: CGFloat) -> CGFloat {
        max(1, lineWidth ?? defaultWeight)
    }

    func scaled(by factor: CGFloat) -> ScreenshotMarkStyle {
        var copy = self
        if let lineWidth { copy.lineWidth = max(1, lineWidth * factor) }
        copy.cornerRadius *= factor
        return copy
    }
}

struct ScreenshotCanvasFrame: Equatable {
    var padding: CGFloat = 0
    var cornerRadius: CGFloat = 0
    var shadow: Bool = false
    var watermark: String = ""

    var isActive: Bool {
        padding > 0 || cornerRadius > 0 || shadow || !watermark.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }
}

struct ScreenshotMarkup {
    private static let ciContext = CIContext()

    enum PrivacyMaskKind: Equatable {
        case solid(CGColor)
        case mosaic(CGFloat)
        case blur(CGFloat)
    }

    struct PrivacyMask: Equatable {
        let kind: PrivacyMaskKind
        let rect: CGRect
    }

    enum Mark {
        case rectangle(CGRect)
        case ellipse(CGRect)
        case arrow(CGPoint, CGPoint)
        case line(CGPoint, CGPoint)
        case freehand([CGPoint])
        case highlight([CGPoint])
        case text(ScreenshotTextAnnotation)
        case replaceText(ScreenshotTextPatch)
        case redact(CGRect)
        case mosaic(CGRect)
        case blur(CGRect)
        case step(Int, CGPoint, CGFloat)
        case magnify(CGRect)

        var redaction: CGRect? {
            if case let .redact(rect) = self { return rect }
            return nil
        }

        var isPrivacyMask: Bool {
            switch self {
            case .redact, .mosaic, .blur: return true
            default: return false
            }
        }

        var rectGeometry: CGRect? {
            switch self {
            case let .rectangle(r), let .ellipse(r), let .redact(r), let .mosaic(r), let .blur(r), let .magnify(r):
                return r
            default:
                return nil
            }
        }

        var endpoints: (CGPoint, CGPoint)? {
            switch self {
            case let .arrow(a, b), let .line(a, b): return (a, b)
            default: return nil
            }
        }

        func replacingRect(_ rect: CGRect) -> Mark {
            switch self {
            case .rectangle: return .rectangle(rect)
            case .ellipse: return .ellipse(rect)
            case .redact: return .redact(rect)
            case .mosaic: return .mosaic(rect)
            case .blur: return .blur(rect)
            case .magnify: return .magnify(rect)
            default: return self
            }
        }

        func replacingEndpoints(_ start: CGPoint, _ end: CGPoint) -> Mark {
            switch self {
            case .arrow: return .arrow(start, end)
            case .line: return .line(start, end)
            default: return self
            }
        }

        var bounds: CGRect {
            switch self {
            case let .rectangle(rect), let .ellipse(rect), let .redact(rect),
                 let .mosaic(rect), let .blur(rect), let .magnify(rect):
                return rect
            case let .arrow(start, end), let .line(start, end):
                return Self.enclosing([start, end])
            case let .highlight(points), let .freehand(points):
                return Self.enclosing(points)
            case let .text(annotation):
                return annotation.bounds
            case let .replaceText(patch):
                return patch.bounds
            case let .step(_, center, radius):
                return CGRect(x: center.x - radius, y: center.y - radius, width: radius * 2, height: radius * 2)
            }
        }

        private static func enclosing(_ points: [CGPoint]) -> CGRect {
            guard let start = points.first else { return .zero }
            var minX = start.x, minY = start.y, maxX = start.x, maxY = start.y
            for point in points.dropFirst() {
                minX = min(minX, point.x)
                minY = min(minY, point.y)
                maxX = max(maxX, point.x)
                maxY = max(maxY, point.y)
            }
            return CGRect(x: minX, y: minY, width: maxX - minX, height: maxY - minY)
        }

        func transformed(_ transform: CGAffineTransform) -> Mark {
            switch self {
            case let .rectangle(rect): return .rectangle(rect.applying(transform))
            case let .ellipse(rect): return .ellipse(rect.applying(transform))
            case let .arrow(start, end): return .arrow(start.applying(transform), end.applying(transform))
            case let .line(start, end): return .line(start.applying(transform), end.applying(transform))
            case let .freehand(points): return .freehand(points.map { $0.applying(transform) })
            case let .highlight(points): return .highlight(points.map { $0.applying(transform) })
            case let .text(annotation): return .text(annotation.transformed(transform))
            case let .replaceText(patch): return .replaceText(patch.transformed(transform))
            case let .step(number, center, radius): return .step(number, center.applying(transform), radius * transform.a)
            case let .magnify(rect): return .magnify(rect.applying(transform))
            case let .redact(rect): return .redact(rect.applying(transform))
            case let .mosaic(rect): return .mosaic(rect.applying(transform))
            case let .blur(rect): return .blur(rect.applying(transform))
            }
        }

        static func line(_ text: String, size: CGFloat, color: CGColor = CGColor(gray: 0, alpha: 1)) -> CTLine {
            let font = CTFontCreateUIFontForLanguage(.emphasizedSystem, size, nil)
                ?? CTFontCreateWithName("Helvetica" as CFString, size, nil)
            return CTLineCreateWithAttributedString(NSAttributedString(string: text, attributes: [
                NSAttributedString.Key(kCTFontAttributeName as String): font,
                NSAttributedString.Key(kCTForegroundColorAttributeName as String): color
            ]))
        }
    }

    private struct State {
        var crop: CGRect
        var marks: [Mark] = []
        var styles: [ScreenshotMarkStyle] = []
        var frame = ScreenshotCanvasFrame()
    }

    private(set) var image: CGImage
    let imageBounds: CGRect
    private var sealedPrivacyMasks: [PrivacyMask] = []
    private var history: [State]
    private var index = 0
    var stepCounterStart: Int = 1

    init(image: CGImage) {
        self.image = image
        imageBounds = CGRect(x: 0, y: 0, width: image.width, height: image.height)
        history = [State(crop: imageBounds)]
    }

    var crop: CGRect { history[index].crop }
    var marks: [Mark] { history[index].marks }
    var styles: [ScreenshotMarkStyle] { history[index].styles }
    var canvasFrame: ScreenshotCanvasFrame { history[index].frame }
    var canUndo: Bool { index > 0 }
    var canRedo: Bool { index < history.count - 1 }

    func style(at markIndex: Int) -> ScreenshotMarkStyle {
        guard styles.indices.contains(markIndex) else { return .default }
        return styles[markIndex]
    }

    private static func defaultStyle(for mark: Mark) -> ScreenshotMarkStyle {
        switch mark {
        case .highlight: return .defaultHighlight
        case .redact: return .defaultRedact
        default: return .default
        }
    }

    mutating func add(_ mark: Mark, style: ScreenshotMarkStyle? = nil) {
        var state = history[index]
        state.marks.append(mark)
        state.styles.append(style ?? Self.defaultStyle(for: mark))
        record(state)
    }

    func textAnnotation(_ text: String = "", at point: CGPoint) -> ScreenshotTextAnnotation {
        let size = max(15, weight * 5)
        let minimumWidth = min(crop.width, size * 6)
        let defaultWidth = min(crop.width, max(minimumWidth, min(500, crop.width * 0.62)))
        let origin = CGPoint(x: max(crop.minX, min(point.x, crop.maxX - minimumWidth)),
                             y: min(crop.maxY, max(point.y, crop.minY + size * 1.65)))
        return ScreenshotTextAnnotation(text: text, origin: origin, width: min(defaultWidth, crop.maxX - origin.x),
                                        style: ScreenshotTextStyle(size: size))
    }

    mutating func addText(_ text: String, at point: CGPoint) {
        add(.text(textAnnotation(text, at: point)))
    }

    mutating func addReplacementPatches(_ patches: [ScreenshotTextPatch]) {
        guard !patches.isEmpty else { return }
        var state = history[index]
        for patch in patches {
            state.marks.append(.replaceText(patch))
            state.styles.append(.default)
        }
        record(state)
    }

    mutating func addStep(at point: CGPoint, style: ScreenshotMarkStyle? = nil) {
        let highest = marks.reduce(stepCounterStart - 1) { maximum, mark in
            if case let .step(number, _, _) = mark { return max(maximum, number) }
            return maximum
        }
        add(.step(highest + 1, point, max(10, weight * 3.5)), style: style)
    }

    mutating func replaceMark(at markIndex: Int, with replacement: Mark?, style: ScreenshotMarkStyle? = nil) {
        guard marks.indices.contains(markIndex) else { return }
        var state = history[index]
        if let replacement {
            state.marks[markIndex] = replacement
            if let style { state.styles[markIndex] = style }
        } else {
            state.marks.remove(at: markIndex)
            if state.styles.indices.contains(markIndex) { state.styles.remove(at: markIndex) }
        }
        record(state)
    }

    mutating func setStyle(_ style: ScreenshotMarkStyle, at markIndex: Int) {
        guard marks.indices.contains(markIndex) else { return }
        var state = history[index]
        while state.styles.count < state.marks.count { state.styles.append(.default) }
        state.styles[markIndex] = style
        record(state)
    }

    mutating func setCanvasFrame(_ frame: ScreenshotCanvasFrame) {
        guard frame != canvasFrame else { return }
        var state = history[index]
        state.frame = frame
        record(state)
    }

    mutating func bringToFront(at markIndex: Int) -> Int? {
        guard marks.indices.contains(markIndex), markIndex < marks.count - 1 else { return nil }
        var state = history[index]
        let mark = state.marks.remove(at: markIndex)
        let style = state.styles.remove(at: markIndex)
        state.marks.append(mark)
        state.styles.append(style)
        record(state)
        return state.marks.count - 1
    }

    mutating func sendToBack(at markIndex: Int) -> Int? {
        guard marks.indices.contains(markIndex), markIndex > 0 else { return nil }
        var state = history[index]
        let mark = state.marks.remove(at: markIndex)
        let style = state.styles.remove(at: markIndex)
        state.marks.insert(mark, at: 0)
        state.styles.insert(style, at: 0)
        record(state)
        return 0
    }

    mutating func duplicateMark(at markIndex: Int, offset: CGPoint = CGPoint(x: 16, y: -16)) -> Int? {
        guard marks.indices.contains(markIndex) else { return nil }
        let mark = marks[markIndex].transformed(CGAffineTransform(translationX: offset.x, y: offset.y))
        let style = self.style(at: markIndex)
        add(mark, style: style)
        return marks.count - 1
    }

    private func privacyMasks(from marks: [Mark], styles: [ScreenshotMarkStyle]) -> [PrivacyMask] {
        zip(marks, styles).compactMap { mark, style in
            switch mark {
            case let .redact(rect):
                return PrivacyMask(kind: .solid(style.color.cgColor), rect: rect)
            case let .mosaic(rect):
                return PrivacyMask(kind: .mosaic(max(4, style.mosaicScale)), rect: rect)
            case let .blur(rect):
                return PrivacyMask(kind: .blur(max(2, style.mosaicScale)), rect: rect)
            default:
                return nil
            }
        }
    }

    func committed() -> ScreenshotMarkup? {
        var result = self
        let alignedStyles = alignedStylesFor(marks: marks, styles: styles)
        let privacy = privacyMasks(from: marks, styles: alignedStyles)
        if !privacy.isEmpty {
            guard let sealed = Self.burn(privacy, into: image) else { return nil }
            result.image = sealed
            result.sealedPrivacyMasks.append(contentsOf: privacy)
        }
        var keptMarks: [Mark] = []
        var keptStyles: [ScreenshotMarkStyle] = []
        for (mark, style) in zip(marks, alignedStyles) where !mark.isPrivacyMask {
            keptMarks.append(mark)
            keptStyles.append(style)
        }
        result.history = [State(crop: crop, marks: keptMarks, styles: keptStyles, frame: canvasFrame)]
        result.index = 0
        return result
    }

    func replacingBase(with fresh: CGImage) -> ScreenshotMarkup? {
        guard fresh.width == image.width, fresh.height == image.height else { return nil }
        var result = self
        if sealedPrivacyMasks.isEmpty { result.image = fresh }
        else {
            guard let sealed = Self.burn(sealedPrivacyMasks, into: fresh) else { return nil }
            result.image = sealed
        }
        return result
    }

    mutating func crop(to rect: CGRect) {
        let region = crop.intersection(rect).integral
        guard !region.isEmpty, region != crop else { return }
        var state = history[index]
        state.crop = region
        record(state)
    }

    private mutating func record(_ state: State) {
        history.removeSubrange((index + 1)..<history.count)
        history.append(state)
        index += 1
    }

    mutating func undo() { if canUndo { index -= 1 } }
    mutating func redo() { if canRedo { index += 1 } }

    private func alignedStylesFor(marks: [Mark], styles: [ScreenshotMarkStyle]) -> [ScreenshotMarkStyle] {
        if styles.count == marks.count { return styles }
        return marks.enumerated().map { idx, mark in
            styles.indices.contains(idx) ? styles[idx] : Self.defaultStyle(for: mark)
        }
    }

    func draw(in context: CGContext, pending: (Mark, ScreenshotMarkStyle)? = nil,
              moving: (Int, Mark, ScreenshotMarkStyle)? = nil, hiding hidden: Int? = nil) {
        context.saveGState()
        context.clip(to: crop)
        var visibleMarks = marks
        var visibleStyles = alignedStylesFor(marks: marks, styles: styles)
        if let (idx, mark, style) = moving, visibleMarks.indices.contains(idx) {
            visibleMarks[idx] = mark
            visibleStyles[idx] = style
        }
        if let (mark, style) = pending {
            visibleMarks.append(mark)
            visibleStyles.append(style)
        }
        let privacy = privacyMasks(from: visibleMarks, styles: visibleStyles)
        let maskedBase = privacy.isEmpty ? image : (Self.burn(privacy, into: image) ?? image)
        context.draw(maskedBase, in: imageBounds)
        for (idx, mark) in visibleMarks.enumerated() where idx != hidden && !mark.isPrivacyMask {
            draw(mark, style: visibleStyles[idx], in: context, baseImage: maskedBase)
        }
        context.restoreGState()
    }

    func flattened() -> CGImage? {
        let baseRendered: CGImage?
        if marks.isEmpty {
            if crop == imageBounds { baseRendered = image }
            else {
                baseRendered = image.cropping(to: CGRect(x: crop.minX, y: imageBounds.height - crop.maxY,
                                                         width: crop.width, height: crop.height))
            }
        } else {
            guard let context = Self.bitmap(for: crop.size, image: image) else { return nil }
            context.translateBy(x: -crop.minX, y: -crop.minY)
            draw(in: context)
            baseRendered = context.makeImage()
        }
        guard let output = baseRendered else { return nil }
        guard canvasFrame.isActive else { return output }
        return Self.applyFrame(canvasFrame, to: output) ?? output
    }

    private static func applyFrame(_ frame: ScreenshotCanvasFrame, to image: CGImage) -> CGImage? {
        let pad = max(0, frame.padding.rounded())
        let outW = CGFloat(image.width) + pad * 2
        let outH = CGFloat(image.height) + pad * 2
        guard let context = bitmap(for: CGSize(width: outW, height: outH), image: image) else { return nil }

        if pad > 0 {
            context.setFillColor(NSColor.windowBackgroundColor.cgColor)
            context.fill(CGRect(x: 0, y: 0, width: outW, height: outH))
        }
        let contentRect = CGRect(x: pad, y: pad, width: CGFloat(image.width), height: CGFloat(image.height))
        let radius = min(frame.cornerRadius, min(contentRect.width, contentRect.height) / 2)

        context.saveGState()
        if frame.shadow && pad > 0 {
            context.setShadow(offset: CGSize(width: 0, height: -pad * 0.2), blur: pad * 0.75,
                              color: CGColor(gray: 0, alpha: 0.35))
        }
        let clipPath = CGPath(roundedRect: contentRect, cornerWidth: radius, cornerHeight: radius, transform: nil)
        context.beginTransparencyLayer(auxiliaryInfo: nil)
        context.addPath(clipPath)
        context.clip()
        context.draw(image, in: contentRect)
        context.endTransparencyLayer()
        context.restoreGState()

        let text = frame.watermark.trimmingCharacters(in: .whitespacesAndNewlines)
        if !text.isEmpty {
            let fontSize = max(14, min(36, CGFloat(image.height) * 0.03))
            let line = Mark.line(text, size: fontSize, color: CGColor(gray: 1, alpha: 0.55))
            let width = CGFloat(CTLineGetTypographicBounds(line, nil, nil, nil))
            context.saveGState()
            context.setShadow(offset: CGSize(width: 1, height: -1), blur: 3, color: CGColor(gray: 0, alpha: 0.5))
            context.textMatrix = .identity
            context.textPosition = CGPoint(x: contentRect.maxX - width - 14, y: contentRect.minY + 14)
            CTLineDraw(line, context)
            context.restoreGState()
        }
        return context.makeImage()
    }

    private static func bitmap(for size: CGSize, image: CGImage) -> CGContext? {
        let space = image.colorSpace.flatMap { $0.model == .rgb && !$0.isWideGamutRGB ? $0 : nil }
            ?? CGColorSpace(name: CGColorSpace.sRGB)!
        return CGContext(data: nil, width: max(1, Int(size.width)), height: max(1, Int(size.height)), bitsPerComponent: 8,
                         bytesPerRow: 0, space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
    }

    private static func burn(_ masks: [PrivacyMask], into image: CGImage) -> CGImage? {
        let extent = CGRect(x: 0, y: 0, width: image.width, height: image.height)
        guard let context = bitmap(for: extent.size, image: image) else { return nil }
        context.draw(image, in: extent)

        for mask in masks {
            let rect = mask.rect.integral.intersection(extent)
            guard !rect.isNull, rect.width >= 1, rect.height >= 1 else { continue }
            switch mask.kind {
            case let .solid(color):
                context.saveGState()
                context.setFillColor(color)
                context.setShouldAntialias(false)
                context.fill(rect)
                context.restoreGState()
            case let .mosaic(scale):
                if let current = context.makeImage(), let filtered = filteredRegion(in: current, rect: rect, filterName: "CIPixellate", value: scale, key: kCIInputScaleKey) {
                    context.draw(filtered, in: rect)
                }
            case let .blur(radius):
                if let current = context.makeImage(), let filtered = filteredRegion(in: current, rect: rect, filterName: "CIGaussianBlur", value: radius, key: kCIInputRadiusKey) {
                    context.draw(filtered, in: rect)
                }
            }
        }
        return context.makeImage()
    }

    private static func filteredRegion(in image: CGImage, rect: CGRect, filterName: String,
                                       value: CGFloat, key: String) -> CGImage? {
        let ciImage = CIImage(cgImage: image)
        let clamped = ciImage.clampedToExtent()
        guard let filter = CIFilter(name: filterName) else { return nil }
        filter.setValue(clamped, forKey: kCIInputImageKey)
        filter.setValue(value, forKey: key)
        guard let output = filter.outputImage?.cropped(to: rect) else { return nil }
        return ciContext.createCGImage(output, from: rect)
    }

    var weight: CGFloat { max(2, min(12, min(imageBounds.width, imageBounds.height) * 0.009)) }

    private func draw(_ mark: Mark, style: ScreenshotMarkStyle, in context: CGContext, baseImage: CGImage) {
        context.saveGState()
        defer { context.restoreGState() }
        let lineWidth = style.resolvedLineWidth(defaultWeight: weight)
        let strokeColor = style.color.withAlphaComponent(style.color.alphaComponent * style.opacity).cgColor
        context.setStrokeColor(strokeColor)
        context.setFillColor(strokeColor)
        context.setLineWidth(lineWidth)
        context.setLineCap(.round)
        context.setLineJoin(.round)
        if style.dashed {
            context.setLineDash(phase: 0, lengths: [lineWidth * 3, lineWidth * 2])
        }

        switch mark {
        case let .rectangle(rect):
            let radius = min(style.cornerRadius, min(rect.width, rect.height) / 2)
            let path = radius > 0
                ? CGPath(roundedRect: rect, cornerWidth: radius, cornerHeight: radius, transform: nil)
                : CGPath(rect: rect, transform: nil)
            context.addPath(path)
            if style.filled { context.fillPath() } else { context.strokePath() }

        case let .ellipse(rect):
            if style.filled { context.fillEllipse(in: rect) } else { context.strokeEllipse(in: rect) }

        case let .line(start, end):
            context.beginPath()
            context.move(to: start)
            context.addLine(to: end)
            context.strokePath()

        case let .arrow(start, end):
            let dx = end.x - start.x, dy = end.y - start.y
            let length = hypot(dx, dy)
            guard length > 0 else { return }
            let head = min(length * 0.45, lineWidth * 4)
            let base = CGPoint(x: end.x - dx / length * head, y: end.y - dy / length * head)
            let wing = CGPoint(x: dy / length * head * 0.48, y: -dx / length * head * 0.48)
            context.beginPath()
            context.move(to: start)
            context.addLine(to: base)
            context.strokePath()
            context.setLineDash(phase: 0, lengths: [])
            context.beginPath()
            context.move(to: end)
            context.addLine(to: CGPoint(x: base.x + wing.x, y: base.y + wing.y))
            context.addLine(to: CGPoint(x: base.x - wing.x, y: base.y - wing.y))
            context.closePath()
            context.fillPath()

        case let .freehand(points):
            guard points.count > 1 else { return }
            context.beginPath()
            context.addLines(between: points)
            context.strokePath()

        case let .highlight(points):
            guard points.count > 1 else { return }
            let baseAlpha = style.color.alphaComponent < 0.99 ? style.color.alphaComponent : 0.48
            context.setStrokeColor(style.color.withAlphaComponent(baseAlpha * style.opacity).cgColor)
            context.setLineWidth(lineWidth * 5)
            context.setLineDash(phase: 0, lengths: [])
            context.beginPath()
            context.addLines(between: points)
            context.strokePath()

        case let .text(annotation):
            annotation.draw(in: context)

        case let .replaceText(patch):
            patch.draw(in: context)

        case let .step(number, center, radius):
            context.fillEllipse(in: mark.bounds)
            let size = radius * 1.25
            let line = Mark.line(String(number), size: size, color: CGColor(gray: 1, alpha: 1))
            let width = CGFloat(CTLineGetTypographicBounds(line, nil, nil, nil))
            context.textMatrix = .identity
            context.textPosition = CGPoint(x: center.x - width / 2, y: center.y - size * 0.35)
            CTLineDraw(line, context)

        case let .magnify(rect):
            let factor = max(1.25, min(6, style.magnifyFactor))
            context.saveGState()
            if style.magnifyShape == .circle {
                context.addEllipse(in: rect)
            } else {
                context.addRect(rect)
            }
            context.clip()
            context.translateBy(x: rect.midX - rect.midX * factor, y: rect.midY - rect.midY * factor)
            context.scaleBy(x: factor, y: factor)
            context.draw(baseImage, in: imageBounds)
            context.restoreGState()
            if style.magnifyShape == .circle {
                context.strokeEllipse(in: rect)
            } else {
                context.stroke(rect)
            }

        case .redact, .mosaic, .blur:
            break
        }
    }
}

enum ScreenshotMarkupTool: Int, CaseIterable {
    case crop, rectangle, ellipse, arrow, line, freehand, highlight, text, replaceText, mosaic, blur, redact, step, magnify, eraser, select

    var label: String.LocalizationValue {
        switch self {
        case .crop: return "Crop Image"
        case .rectangle: return "Draw Rectangle"
        case .ellipse: return "Draw Ellipse"
        case .arrow: return "Draw Arrow"
        case .line: return "Draw Line"
        case .freehand: return "Freehand Pen"
        case .highlight: return "Highlight Image"
        case .text: return "Add Text"
        case .replaceText: return "Edit Text in Image"
        case .mosaic: return "Pixelate Mosaic"
        case .blur: return "Gaussian Blur"
        case .redact: return "Redact with Solid Fill"
        case .step: return "Numbered Steps"
        case .magnify: return "Magnifying Callout"
        case .eraser: return "Erase Annotation"
        case .select: return "Select Annotation"
        }
    }

    var symbol: String {
        switch self {
        case .crop: return "crop"
        case .rectangle: return "rectangle"
        case .ellipse: return "circle"
        case .arrow: return "arrow.up.right"
        case .line: return "line.diagonal"
        case .freehand: return "scribble"
        case .highlight: return "highlighter"
        case .text: return "textformat"
        case .replaceText: return "character.cursor.ibeam"
        case .mosaic: return "checkerboard.rectangle"
        case .blur: return "drop"
        case .redact: return "rectangle.fill"
        case .step: return "1.circle"
        case .magnify: return "plus.magnifyingglass"
        case .eraser: return "eraser"
        case .select: return "cursorarrow"
        }
    }

    var shortcutKey: String? {
        switch self {
        case .crop: return "1"
        case .rectangle: return "2"
        case .arrow: return "3"
        case .highlight: return "4"
        case .text: return "5"
        case .redact: return "6"
        case .step: return "7"
        case .magnify: return "8"
        case .select: return "9"
        case .replaceText: return "r"
        case .ellipse: return "o"
        case .line: return "l"
        case .freehand: return "p"
        case .mosaic: return "m"
        case .blur: return "b"
        case .eraser: return "x"
        }
    }

    static func tool(forKey key: String) -> ScreenshotMarkupTool? {
        allCases.first { $0.shortcutKey == key }
    }
}

@MainActor final class ScreenshotMarkupView: NSView {
    private enum ColorTarget {
        case textForeground, textBackground, textOutline, markColor

        var label: String.LocalizationValue {
            switch self {
            case .textForeground: return "Annotation Text Color"
            case .textBackground: return "Annotation Background Fill"
            case .textOutline: return "Annotation Outline Color"
            case .markColor: return "Annotation Stroke Color"
            }
        }
    }

    private enum RectHandle: Int, CaseIterable {
        case bottomLeft, left, topLeft, top, topRight, right, bottomRight, bottom
    }

    private enum SelectionDrag {
        case move(CGPoint)
        case resizeProportional(pointer: CGPoint, handle: CGPoint, anchor: CGPoint)
        case resizeRect(handle: RectHandle, initial: CGRect)
        case moveEndpoint(isStart: Bool)
        case rotate(initialAngle: CGFloat, center: CGPoint)
    }

    private static weak var colorPanelOwner: ScreenshotMarkupView?
    private var colorTarget: ColorTarget?

    private(set) var markup: ScreenshotMarkup
    var onChange: (() -> Void)?
    private var textInput: ScreenshotTextInput?
    private var preferredTextStyle: ScreenshotTextStyle?
    var activeMarkStyle = ScreenshotMarkStyle.default
    private(set) var selectedIndex: Int?
    private var selectionDrag: SelectionDrag?
    private var movingMark: ScreenshotMarkup.Mark?
    private var dragConstrained = false
    private(set) var detectedTextRegions: [DetectedTextRegion] = []
    private var textDetectionTask: Task<Void, Never>?
    private var detectedForCrop: CGRect?
    private var hoveredRegionID: UUID?
    private var hoverTrackingArea: NSTrackingArea?

    var tool = ScreenshotMarkupTool.rectangle {
        didSet {
            if oldValue != tool { finishTextInput() }
            if tool != .select { selectedIndex = nil }
            if tool == .replaceText { ensureDetectedTextRegions() }
            needsDisplay = true
            window?.invalidateCursorRects(for: self)
            setAccessibilityHelp(String(localized: tool.label))
        }
    }
    private var stroke: [CGPoint] = []

    init(markup: ScreenshotMarkup, frame: CGRect) {
        self.markup = markup
        super.init(frame: frame)
        autoresizingMask = [.width, .height]
        setAccessibilityElement(true)
        setAccessibilityRole(.group)
        setAccessibilityLabel(String(localized: "Screenshot Editing Canvas"))
    }

    required init?(coder: NSCoder) { nil }

    private var scale: CGFloat { min(bounds.width / markup.crop.width, bounds.height / markup.crop.height) }

    private var imageRect: CGRect {
        let width = markup.crop.width * scale, height = markup.crop.height * scale
        return CGRect(x: bounds.midX - width / 2, y: bounds.midY - height / 2, width: width, height: height)
    }

    override func resetCursorRects() {
        let cursor: NSCursor = (tool == .text || tool == .replaceText) ? .iBeam : (tool == .select ? .arrow : .crosshair)
        addCursorRect(imageRect, cursor: cursor)
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let hoverTrackingArea { removeTrackingArea(hoverTrackingArea) }
        let area = NSTrackingArea(rect: bounds, options: [.mouseMoved, .activeInKeyWindow, .inVisibleRect], owner: self)
        addTrackingArea(area)
        hoverTrackingArea = area
    }

    override func mouseMoved(with event: NSEvent) {
        guard tool == .replaceText, textInput == nil, scale > 0 else { return }
        let point = convert(event.locationInWindow, from: nil)
        let pixel = imagePoint(point)
        let nextHover = detectedTextRegions.first { $0.rect.insetBy(dx: -3 / scale, dy: -3 / scale).contains(pixel) }?.id
        if nextHover != hoveredRegionID {
            hoveredRegionID = nextHover
            needsDisplay = true
        }
    }

    func setDetectedTextRegions(_ regions: [DetectedTextRegion]) {
        textDetectionTask?.cancel()
        detectedTextRegions = regions
        detectedForCrop = markup.crop
        needsDisplay = true
    }

    func ensureDetectedTextRegions(force: Bool = false) {
        if !force, detectedForCrop == markup.crop, !detectedTextRegions.isEmpty { return }
        textDetectionTask?.cancel()
        let image = markup.image
        let crop = markup.crop
        textDetectionTask = Task { @MainActor [weak self] in
            let regions = (try? await ScreenshotTextDetector.detect(in: image, crop: crop)) ?? []
            guard !Task.isCancelled, let self, self.markup.crop == crop else { return }
            self.detectedTextRegions = regions
            self.detectedForCrop = crop
            self.needsDisplay = true
        }
    }

    func applyInPlacePatches(_ patches: [ScreenshotTextPatch]) {
        finishTextInput()
        markup.addReplacementPatches(patches)
        updated()
    }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func resizeSubviews(withOldSize oldSize: NSSize) {
        super.resizeSubviews(withOldSize: oldSize)
        placeTextInput()
    }

    private func imagePoint(_ viewPoint: CGPoint) -> CGPoint {
        let rect = imageRect, crop = markup.crop
        return CGPoint(x: min(max((viewPoint.x - rect.minX) / scale + crop.minX, crop.minX), crop.maxX),
                       y: min(max((viewPoint.y - rect.minY) / scale + crop.minY, crop.minY), crop.maxY))
    }

    private var selection: CGRect? {
        guard let start = stroke.first, let end = stroke.last else { return nil }
        var dx = end.x - start.x, dy = end.y - start.y
        if dragConstrained && (tool == .rectangle || tool == .ellipse || tool == .magnify) {
            let side = max(abs(dx), abs(dy))
            dx = dx >= 0 ? side : -side
            dy = dy >= 0 ? side : -side
        }
        guard abs(dx) >= 1, abs(dy) >= 1 else { return nil }
        let target = CGPoint(x: start.x + dx, y: start.y + dy)
        return CGRect(x: min(start.x, target.x), y: min(start.y, target.y),
                      width: abs(dx), height: abs(dy)).intersection(markup.crop)
    }

    private var constrainedEnd: CGPoint? {
        guard let start = stroke.first, let end = stroke.last else { return nil }
        guard dragConstrained else { return end }
        let dx = end.x - start.x, dy = end.y - start.y
        let length = hypot(dx, dy)
        guard length > 0 else { return end }
        let angle = (atan2(dy, dx) / (.pi / 4)).rounded() * (.pi / 4)
        return CGPoint(x: start.x + cos(angle) * length, y: start.y + sin(angle) * length)
    }

    private func styleForTool(_ tool: ScreenshotMarkupTool) -> ScreenshotMarkStyle {
        var style = activeMarkStyle
        if tool == .highlight && style.color == ScreenshotMarkStyle.default.color {
            style.color = ScreenshotMarkStyle.defaultHighlight.color
        } else if tool == .redact && style.color == ScreenshotMarkStyle.default.color {
            style.color = .black
            style.filled = true
        }
        return style
    }

    private var pendingMark: (ScreenshotMarkup.Mark, ScreenshotMarkStyle)? {
        let style = styleForTool(tool)
        switch tool {
        case .rectangle: return selection.map { (.rectangle($0), style) }
        case .ellipse: return selection.map { (.ellipse($0), style) }
        case .redact: return selection.map { (.redact($0), style) }
        case .mosaic: return selection.map { (.mosaic($0), style) }
        case .blur: return selection.map { (.blur($0), style) }
        case .magnify: return selection.map { (.magnify($0), style) }
        case .arrow:
            guard let start = stroke.first, let end = constrainedEnd, hypot(start.x - end.x, start.y - end.y) >= 1
            else { return nil }
            return (.arrow(start, end), style)
        case .line:
            guard let start = stroke.first, let end = constrainedEnd, hypot(start.x - end.x, start.y - end.y) >= 1
            else { return nil }
            return (.line(start, end), style)
        case .freehand:
            return stroke.count > 1 ? (.freehand(stroke), style) : nil
        case .highlight:
            return stroke.count > 1 ? (.highlight(stroke), style) : nil
        case .crop, .text, .replaceText, .step, .eraser, .select:
            return nil
        }
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let context = NSGraphicsContext.current?.cgContext, scale > 0 else { return }
        context.saveGState()
        defer { context.restoreGState() }
        let rect = imageRect, crop = markup.crop
        context.setFillColor(NSColor.windowBackgroundColor.cgColor)
        context.fill(bounds)
        context.translateBy(x: rect.minX, y: rect.minY)
        context.scaleBy(x: scale, y: scale)
        context.translateBy(x: -crop.minX, y: -crop.minY)
        let replacement = selectedIndex.flatMap { idx in movingMark.map { (idx, $0, markup.style(at: idx)) } }
        markup.draw(in: context, pending: pendingMark, moving: replacement, hiding: textInput?.markIndex)
        if tool == .crop, let selection {
            context.addRect(crop)
            context.addRect(selection)
            context.setFillColor(CGColor(gray: 0, alpha: 0.5))
            context.fillPath(using: .evenOdd)
            context.setStrokeColor(NSColor.controlAccentColor.cgColor)
            context.setLineWidth(2 / scale)
            context.stroke(selection)
        }
        if tool == .replaceText, textInput == nil {
            drawDetectedTextRegions(in: context)
        }
        if textInput == nil, let mark = movingMark ?? selectedMark {
            drawSelection(around: mark, in: context)
        }
    }

    private func drawDetectedTextRegions(in context: CGContext) {
        context.saveGState()
        defer { context.restoreGState() }
        for region in detectedTextRegions {
            let isHovered = region.id == hoveredRegionID
            let fill = isHovered
                ? NSColor.systemCyan.withAlphaComponent(0.22).cgColor
                : NSColor.systemCyan.withAlphaComponent(0.08).cgColor
            let stroke = isHovered
                ? NSColor.systemCyan.cgColor
                : NSColor.systemCyan.withAlphaComponent(0.65).cgColor
            let rect = region.rect.insetBy(dx: -2 / scale, dy: -2 / scale)
            context.setFillColor(fill)
            context.fill(rect)
            context.setStrokeColor(stroke)
            context.setLineWidth((isHovered ? 1.8 : 1.0) / scale)
            if !isHovered {
                context.setLineDash(phase: 0, lengths: [4 / scale, 3 / scale])
            } else {
                context.setLineDash(phase: 0, lengths: [])
            }
            context.stroke(rect)
        }
    }

    override func mouseDown(with event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)
        guard imageRect.contains(point), scale > 0 else { return }
        finishTextInput()
        let pixel = imagePoint(point)
        dragConstrained = event.modifierFlags.contains(.shift)
        switch tool {
        case .text:
            var annotation = markup.textAnnotation(at: pixel)
            if let preferredTextStyle { annotation.style = preferredTextStyle }
            beginTextInput(annotation, replacing: nil)
        case .replaceText:
            beginInPlaceTextEdit(at: pixel)
        case .step:
            markup.addStep(at: pixel, style: activeMarkStyle)
            updated()
        case .eraser:
            eraseMark(at: pixel)
        case .select:
            beginSelection(at: pixel, editText: event.clickCount == 2)
        default:
            stroke = [pixel]
            needsDisplay = true
        }
    }

    override func mouseDragged(with event: NSEvent) {
        let point = imagePoint(convert(event.locationInWindow, from: nil))
        dragConstrained = event.modifierFlags.contains(.shift)
        if tool == .eraser {
            eraseMark(at: point)
            return
        }
        if selectionDrag != nil {
            dragSelection(to: point, constrained: dragConstrained)
            return
        }
        guard !stroke.isEmpty else { return }
        guard stroke.last != point else { return }
        if tool != .highlight && tool != .freehand, stroke.count > 1 { stroke.removeLast() }
        stroke.append(point)
        needsDisplay = true
    }

    override func mouseUp(with event: NSEvent) {
        if selectionDrag != nil {
            if event.type == .leftMouseUp, movingMark != nil {
                dragSelection(to: imagePoint(convert(event.locationInWindow, from: nil)),
                              constrained: event.modifierFlags.contains(.shift))
            }
            if let index = selectedIndex, let movingMark { markup.replaceMark(at: index, with: movingMark) }
            selectionDrag = nil
            movingMark = nil
            updated()
            return
        }
        guard !stroke.isEmpty else { return }
        mouseDragged(with: event)
        if tool == .crop, let selection { markup.crop(to: selection) }
        if let (mark, style) = pendingMark { markup.add(mark, style: style) }
        stroke.removeAll(keepingCapacity: true)
        dragConstrained = false
        updated()
    }

    private func eraseMark(at point: CGPoint) {
        if let index = hitMarkIndex(at: point) {
            markup.replaceMark(at: index, with: nil)
            if selectedIndex == index { selectedIndex = nil }
            updated()
        }
    }

    private func hitMarkIndex(at point: CGPoint) -> Int? {
        let margin = 6 / scale
        return markup.marks.indices.reversed().first { index in
            let mark = markup.marks[index]
            if case let .text(annotation) = mark {
                return annotation.box.insetBy(dx: -margin, dy: -margin)
                    .contains(point.applying(annotation.transform.inverted()))
            }
            if case let .replaceText(patch) = mark {
                return patch.bounds.insetBy(dx: -margin, dy: -margin).contains(point)
            }
            if let (a, b) = mark.endpoints {
                return distanceFromPoint(point, toSegment: (a, b)) <= max(margin, markup.weight)
            }
            return mark.bounds.insetBy(dx: -margin, dy: -margin).contains(point)
        }
    }

    private func distanceFromPoint(_ p: CGPoint, toSegment seg: (CGPoint, CGPoint)) -> CGFloat {
        let dx = seg.1.x - seg.0.x, dy = seg.1.y - seg.0.y
        let lenSq = dx * dx + dy * dy
        guard lenSq > 0 else { return hypot(p.x - seg.0.x, p.y - seg.0.y) }
        let t = max(0, min(1, ((p.x - seg.0.x) * dx + (p.y - seg.0.y) * dy) / lenSq))
        return hypot(p.x - (seg.0.x + t * dx), p.y - (seg.0.y + t * dy))
    }

    private var selectedMark: ScreenshotMarkup.Mark? {
        selectedIndex.flatMap { index in markup.marks.indices.contains(index) ? markup.marks[index] : nil }
    }

    var hasSelectedText: Bool {
        switch selectedMark {
        case .text?, .replaceText?: return true
        default: return false
        }
    }

    func editSelectedText() {
        switch selectedMark {
        case let .text(annotation)?:
            beginTextInput(annotation, replacing: selectedIndex)
        case let .replaceText(patch)?:
            beginTextInput(patch.annotation, replacing: selectedIndex, patch: patch)
        default:
            break
        }
    }

    var isEditingText: Bool { textInput != nil }
    var canStyleText: Bool { isEditingText || hasSelectedText || tool == .text || tool == .replaceText }

    private func beginInPlaceTextEdit(at pixel: CGPoint) {
        let margin = 4 / scale
        // 1. Reopen an existing replaceText mark if clicked
        if let existingIndex = markup.marks.indices.reversed().first(where: { idx in
            guard case let .replaceText(patch) = markup.marks[idx] else { return false }
            return patch.bounds.insetBy(dx: -margin, dy: -margin).contains(pixel)
        }), case let .replaceText(patch) = markup.marks[existingIndex] {
            selectedIndex = existingIndex
            beginTextInput(patch.annotation, replacing: existingIndex, patch: patch)
            return
        }
        // 2. Hit-test detected OCR text regions
        if let region = detectedTextRegions.first(where: { $0.rect.insetBy(dx: -margin, dy: -margin).contains(pixel) }) {
            let patch = region.makePatch(in: markup.crop)
            beginTextInput(patch.annotation, replacing: nil, patch: patch)
        }
    }

    private func beginTextInput(_ annotation: ScreenshotTextAnnotation, replacing index: Int?,
                                patch: ScreenshotTextPatch? = nil) {
        finishTextInput()
        let input = ScreenshotTextInput(annotation, replacing: index, patch: patch)
        textInput = input
        input.onResize = { [weak self] in self?.placeTextInput() }
        addSubview(input)
        setAccessibilityChildren([input])
        placeTextInput()
        window?.makeFirstResponder(input.textView)
        input.textView.setSelectedRange(NSRange(location: (annotation.text as NSString).length, length: 0))
        updated()
    }

    private func placeTextInput() {
        if scale > 0 { textInput?.place(in: imageRect, crop: markup.crop, scale: scale) }
    }

    func finishTextInput() {
        guard let input = textInput else { return }
        textInput = nil
        input.textView.unmarkText()
        if window?.firstResponder === input.textView { window?.makeFirstResponder(nil) }
        input.removeFromSuperview()
        setAccessibilityChildren([])
        var annotation = input.annotation
        annotation.text = input.textView.string
        let empty = annotation.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        if var patch = input.originalPatch {
            patch.annotation = annotation
            if let index = input.markIndex {
                if empty {
                    markup.replaceMark(at: index, with: nil)
                    selectedIndex = nil
                } else if annotation != input.original {
                    markup.replaceMark(at: index, with: .replaceText(patch))
                }
            } else if !empty {
                markup.add(.replaceText(patch))
            }
        } else if let index = input.markIndex {
            if empty {
                markup.replaceMark(at: index, with: nil)
                selectedIndex = nil
            } else if annotation != input.original {
                markup.replaceMark(at: index, with: .text(annotation))
            }
        } else if !empty {
            markup.add(.text(annotation))
        }
        updated()
    }

    func handleTextKey(_ event: NSEvent) -> Bool {
        guard let input = textInput, !input.textView.hasMarkedText() else { return false }
        let confirm = event.modifierFlags.contains(.command) && (event.keyCode == 36 || event.keyCode == 76)
        if event.keyCode == 53 || confirm {
            finishTextInput()
            return true
        }
        return false
    }

    private var textStyle: ScreenshotTextStyle {
        if let textInput { return textInput.annotation.style }
        if case let .text(annotation)? = selectedMark { return annotation.style }
        if case let .replaceText(patch)? = selectedMark { return patch.annotation.style }
        return preferredTextStyle ?? markup.textAnnotation(at: markup.crop.origin).style
    }

    private func changeTextStyle(_ edit: (inout ScreenshotTextStyle) -> Void) {
        let previous = textStyle
        var style = previous
        edit(&style)
        guard style != previous else { return }
        preferredTextStyle = style
        if let textInput { textInput.setStyle(style) }
        else if let index = selectedIndex, case var .text(annotation)? = selectedMark {
            annotation.style = style
            markup.replaceMark(at: index, with: .text(annotation))
        } else if let index = selectedIndex, case var .replaceText(patch)? = selectedMark {
            patch.annotation.style = style
            markup.replaceMark(at: index, with: .replaceText(patch))
        }
        updated()
    }

    private var currentMarkStyle: ScreenshotMarkStyle {
        if let index = selectedIndex { return markup.style(at: index) }
        return activeMarkStyle
    }

    func changeMarkStyle(_ edit: (inout ScreenshotMarkStyle) -> Void) {
        var style = currentMarkStyle
        let previous = style
        edit(&style)
        guard style != previous else { return }
        activeMarkStyle = style
        if let index = selectedIndex {
            markup.setStyle(style, at: index)
        }
        updated()
    }

    func markStyleMenu() -> NSMenu {
        let style = currentMarkStyle
        let menu = NSMenu()
        func item(_ title: String, in targetMenu: NSMenu, checked: Bool = false, action: @escaping () -> Void) {
            let entry = targetMenu.addItem(withTitle: title, action: #selector(runMenuAction(_:)), keyEquivalent: "")
            entry.target = self
            entry.state = checked ? .on : .off
            entry.representedObject = action
        }
        func submenu(_ label: String.LocalizationValue) -> NSMenu {
            let child = NSMenu()
            menu.addItem(withTitle: String(localized: label), action: nil, keyEquivalent: "").submenu = child
            return child
        }

        // Stroke / Fill Color
        let colors = submenu("Annotation Stroke Color")
        for (name, color) in [
            ("Annotation Red" as String.LocalizationValue, NSColor(srgbRed: 0.96, green: 0.19, blue: 0.23, alpha: 1)),
            ("Annotation Orange", .systemOrange),
            ("Annotation Yellow", .systemYellow),
            ("Annotation Green", .systemGreen),
            ("Annotation Blue", .systemBlue),
            ("Annotation Purple", .systemPurple),
            ("Annotation Black", .black),
            ("Annotation White", .white)
        ] {
            let rgb = color.usingColorSpace(.sRGB) ?? color
            item(String(localized: name), in: colors, checked: style.color == rgb) { [weak self] in
                self?.changeMarkStyle { $0.color = rgb }
            }
        }
        item(String(localized: "Choose Annotation Color…"), in: colors) { [weak self] in
            self?.showColorPanel(for: .markColor)
        }

        // Line Width
        let widths = submenu("Stroke Width")
        item(String(localized: "Auto"), in: widths, checked: style.lineWidth == nil) { [weak self] in
            self?.changeMarkStyle { $0.lineWidth = nil }
        }
        for width in [2, 3, 4, 6, 8, 12, 16] {
            item("\(width) px", in: widths, checked: style.lineWidth == CGFloat(width)) { [weak self] in
                self?.changeMarkStyle { $0.lineWidth = CGFloat(width) }
            }
        }

        // Shape options
        item(String(localized: "Filled Shape"), in: menu, checked: style.filled) { [weak self] in
            self?.changeMarkStyle { $0.filled.toggle() }
        }
        item(String(localized: "Dashed Stroke"), in: menu, checked: style.dashed) { [weak self] in
            self?.changeMarkStyle { $0.dashed.toggle() }
        }
        let corners = submenu("Corner Radius")
        for r in [0, 6, 12, 20] {
            item(r == 0 ? String(localized: "Sharp") : "\(r) px", in: corners, checked: Int(style.cornerRadius) == r) { [weak self] in
                self?.changeMarkStyle { $0.cornerRadius = CGFloat(r) }
            }
        }

        menu.addItem(.separator())

        // Mosaic & Blur strength
        let strength = submenu("Mosaic & Blur Strength")
        for s in [6, 10, 14, 22, 32] {
            item("\(s) px", in: strength, checked: Int(style.mosaicScale) == s) { [weak self] in
                self?.changeMarkStyle { $0.mosaicScale = CGFloat(s) }
            }
        }

        // Magnifier options
        let mag = submenu("Magnifier Options")
        for f in [1.5, 2.0, 3.0, 4.0] {
            item(String(format: "%.1fx", f), in: mag, checked: abs(style.magnifyFactor - f) < 0.05) { [weak self] in
                self?.changeMarkStyle { $0.magnifyFactor = f }
            }
        }
        mag.addItem(.separator())
        item(String(localized: "Circle Magnifier"), in: mag, checked: style.magnifyShape == .circle) { [weak self] in
            self?.changeMarkStyle { $0.magnifyShape = .circle }
        }
        item(String(localized: "Rectangle Magnifier"), in: mag, checked: style.magnifyShape == .rectangle) { [weak self] in
            self?.changeMarkStyle { $0.magnifyShape = .rectangle }
        }

        // Step counter start
        let steps = submenu("Step Start Number")
        for n in [1, 2, 3, 4, 5, 10] {
            item("\(n)", in: steps, checked: markup.stepCounterStart == n) { [weak self] in
                self?.markup.stepCounterStart = n
            }
        }

        menu.addItem(.separator())

        // Canvas Frame / Beautify / Watermark
        let frameMenu = submenu("Frame & Watermark")
        let frame = markup.canvasFrame
        item(String(localized: "Add Padding & Shadow"), in: frameMenu, checked: frame.padding > 0 && frame.shadow) { [weak self] in
            guard let self else { return }
            var next = self.markup.canvasFrame
            if next.padding > 0 {
                next.padding = 0; next.shadow = false; next.cornerRadius = 0
            } else {
                next.padding = 28; next.shadow = true; next.cornerRadius = 12
            }
            self.markup.setCanvasFrame(next)
            self.updated()
        }
        item(String(localized: "Set Watermark…"), in: frameMenu, checked: !frame.watermark.isEmpty) { [weak self] in
            self?.promptWatermark()
        }

        return menu
    }

    private func promptWatermark() {
        let alert = NSAlert()
        alert.messageText = String(localized: "Canvas Watermark")
        alert.informativeText = String(localized: "Leave blank to remove watermark.")
        let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 240, height: 24))
        field.stringValue = markup.canvasFrame.watermark
        alert.accessoryView = field
        alert.addButton(withTitle: String(localized: "Apply"))
        alert.addButton(withTitle: String(localized: "Cancel"))
        if alert.runModal() == .alertFirstButtonReturn {
            var next = markup.canvasFrame
            next.watermark = field.stringValue
            markup.setCanvasFrame(next)
            updated()
        }
    }

    func textStyleMenu() -> NSMenu {
        let style = textStyle
        let menu = NSMenu()
        func item(_ title: String, in menu: NSMenu, checked: Bool = false, action: @escaping () -> Void) {
            let item = menu.addItem(withTitle: title, action: #selector(runMenuAction(_:)), keyEquivalent: "")
            item.target = self
            item.state = checked ? .on : .off
            item.representedObject = action
        }
        func submenu(_ label: String.LocalizationValue) -> NSMenu {
            let child = NSMenu()
            menu.addItem(withTitle: String(localized: label), action: nil, keyEquivalent: "").submenu = child
            return child
        }

        let familyMenu = submenu("Annotation Font")
        item(String(localized: "System Font"), in: familyMenu, checked: style.family == nil) { [weak self] in
            self?.changeTextStyle { $0.family = nil }
        }
        familyMenu.addItem(.separator())
        for family in NSFontManager.shared.availableFontFamilies {
            item(family, in: familyMenu, checked: style.family == family) { [weak self] in
                self?.changeTextStyle { $0.family = family }
            }
        }
        let sizes = submenu("Annotation Font Size")
        for size in Set([8, 10, 12, 14, 16, 18, 20, 24, 28, 32, 40, 48, 56, 64, 80, 96, 120, 144, Int(style.size.rounded())]).sorted() {
            item("\(size) px", in: sizes, checked: Int(style.size.rounded()) == size) { [weak self] in
                self?.changeTextStyle { $0.size = CGFloat(size) }
            }
        }
        item(String(localized: "Annotation Bold"), in: menu, checked: style.bold) { [weak self] in
            self?.changeTextStyle { $0.bold.toggle() }
        }
        item(String(localized: "Annotation Italic"), in: menu, checked: style.italic) { [weak self] in
            self?.changeTextStyle { $0.italic.toggle() }
        }
        menu.addItem(.separator())
        for target in [ColorTarget.textForeground, .textBackground, .textOutline] {
            let colors = submenu(target.label)
            if target != .textForeground {
                item(String(localized: "No Annotation Color"), in: colors, checked: colorValue(for: target, from: style) == nil) { [weak self] in
                    self?.applyPickedColor(nil, for: target)
                }
            }
            for (name, color) in [
                ("Annotation Black" as String.LocalizationValue, NSColor.black), ("Annotation White", .white),
                ("Annotation Red", .systemRed), ("Annotation Blue", .systemBlue), ("Annotation Yellow", .systemYellow)
            ] {
                let rgb = color.usingColorSpace(.sRGB) ?? color
                item(String(localized: name), in: colors, checked: colorValue(for: target, from: style) == rgb) { [weak self] in
                    self?.applyPickedColor(rgb, for: target)
                }
            }
            item(String(localized: "Choose Annotation Color…"), in: colors) { [weak self] in
                self?.showColorPanel(for: target)
            }
        }
        let widths = submenu("Annotation Outline Width")
        for width in Set([0, 1, 2, 3, 4, 6, 8, 12, Int(style.outlineWidth.rounded())]).sorted() {
            let title = width == 0 ? String(localized: "No Annotation Color") : "\(width) px"
            item(title, in: widths, checked: Int(style.outlineWidth.rounded()) == width) { [weak self] in
                self?.changeTextStyle { $0.outlineWidth = CGFloat(width) }
            }
        }
        return menu
    }

    private func colorValue(for target: ColorTarget, from style: ScreenshotTextStyle) -> NSColor? {
        switch target {
        case .textForeground: return style.foreground
        case .textBackground: return style.background
        case .textOutline: return style.outlineWidth > 0 ? style.outline : nil
        case .markColor: return currentMarkStyle.color
        }
    }

    @objc private func runMenuAction(_ sender: NSMenuItem) { (sender.representedObject as? () -> Void)?() }

    private func showColorPanel(for target: ColorTarget) {
        let picker = NSColorPanel.shared
        colorTarget = target
        Self.colorPanelOwner = self
        picker.setTarget(nil)
        picker.showsAlpha = true
        picker.color = colorValue(for: target, from: textStyle) ?? (target == .textBackground ? .white : .black)
        picker.setTarget(self)
        picker.setAction(#selector(changePickedColor(_:)))
        picker.orderFront(nil)
    }

    @objc private func changePickedColor(_ sender: NSColorPanel) {
        if let colorTarget { applyPickedColor(sender.color, for: colorTarget) }
    }

    private func applyPickedColor(_ selected: NSColor?, for target: ColorTarget) {
        let color = selected?.usingColorSpace(.sRGB) ?? selected
        if target == .markColor {
            if let color { changeMarkStyle { $0.color = color } }
            return
        }
        changeTextStyle {
            switch target {
            case .textForeground: if let color { $0.foreground = color }
            case .textBackground: $0.background = color
            case .textOutline:
                if let color {
                    $0.outline = color
                    if $0.outlineWidth == 0 { $0.outlineWidth = 1 }
                } else {
                    $0.outlineWidth = 0
                }
            case .markColor: break
            }
        }
    }

    func closeTextColors() {
        guard Self.colorPanelOwner === self else { return }
        Self.colorPanelOwner = nil
        colorTarget = nil
        let picker = NSColorPanel.shared
        picker.setTarget(nil)
        picker.orderOut(nil)
    }

    override func scrollWheel(with event: NSEvent) {
        guard event.scrollingDeltaY != 0 else { super.scrollWheel(with: event); return }
        let increment: CGFloat = event.scrollingDeltaY > 0 ? 1 : -1
        if canStyleText {
            changeTextStyle { $0.size = max(4, min(256, $0.size + increment)) }
        } else {
            changeMarkStyle {
                let current = $0.lineWidth ?? markup.weight
                $0.lineWidth = max(1, min(32, current + increment))
            }
        }
    }

    func deleteSelection() {
        guard let index = selectedIndex else { return }
        markup.replaceMark(at: index, with: nil)
        selectedIndex = nil
        updated()
    }

    func duplicateSelection() {
        guard let index = selectedIndex else { return }
        if let newIndex = markup.duplicateMark(at: index) {
            selectedIndex = newIndex
            updated()
        }
    }

    func bringSelectionToFront() {
        guard let index = selectedIndex else { return }
        if let newIndex = markup.bringToFront(at: index) {
            selectedIndex = newIndex
            updated()
        }
    }

    func sendSelectionToBack() {
        guard let index = selectedIndex else { return }
        if let newIndex = markup.sendToBack(at: index) {
            selectedIndex = newIndex
            updated()
        }
    }

    func refreshBase(with image: CGImage) -> Bool {
        guard let refreshed = markup.replacingBase(with: image) else { return false }
        markup = refreshed
        updated()
        return true
    }

    func undo() {
        finishTextInput()
        markup.undo()
        selectedIndex = nil
        updated()
    }

    func redo() {
        finishTextInput()
        markup.redo()
        selectedIndex = nil
        updated()
    }

    private func rectHandlePoint(_ handle: RectHandle, in rect: CGRect) -> CGPoint {
        switch handle {
        case .bottomLeft: return CGPoint(x: rect.minX, y: rect.minY)
        case .left: return CGPoint(x: rect.minX, y: rect.midY)
        case .topLeft: return CGPoint(x: rect.minX, y: rect.maxY)
        case .top: return CGPoint(x: rect.midX, y: rect.maxY)
        case .topRight: return CGPoint(x: rect.maxX, y: rect.maxY)
        case .right: return CGPoint(x: rect.maxX, y: rect.midY)
        case .bottomRight: return CGPoint(x: rect.maxX, y: rect.minY)
        case .bottom: return CGPoint(x: rect.midX, y: rect.minY)
        }
    }

    private func handles(around mark: ScreenshotMarkup.Mark) -> (corners: [CGPoint], rotation: (CGPoint, CGPoint)?) {
        let margin = 5 / scale
        let box: CGRect
        let transform: CGAffineTransform
        let rotatable: Bool
        switch mark {
        case let .text(annotation):
            box = annotation.box.insetBy(dx: -margin, dy: -margin)
            transform = annotation.transform
            rotatable = true
        case let .replaceText(patch):
            box = patch.annotation.box.insetBy(dx: -margin, dy: -margin)
            transform = patch.annotation.transform
            rotatable = true
        default:
            box = mark.bounds.insetBy(dx: -margin, dy: -margin)
            transform = .identity
            rotatable = false
        }
        let corners = [
            CGPoint(x: box.minX, y: box.minY), CGPoint(x: box.minX, y: box.maxY),
            CGPoint(x: box.maxX, y: box.maxY), CGPoint(x: box.maxX, y: box.minY)
        ].map { $0.applying(transform) }
        guard rotatable else { return (corners, nil) }
        let spacing = 18 / scale
        let candidates: [(CGPoint, CGPoint)] = [
            (CGPoint(x: box.midX, y: box.maxY), CGPoint(x: box.midX, y: box.maxY + spacing)),
            (CGPoint(x: box.midX, y: box.minY), CGPoint(x: box.midX, y: box.minY - spacing)),
            (CGPoint(x: box.maxX, y: box.midY), CGPoint(x: box.maxX + spacing, y: box.midY)),
            (CGPoint(x: box.minX, y: box.midY), CGPoint(x: box.minX - spacing, y: box.midY))
        ]
        let available = markup.crop.insetBy(dx: margin, dy: margin)
        let rotation = candidates.lazy.map { ($0.0.applying(transform), $0.1.applying(transform)) }
            .first { available.contains($0.1) }
        return (corners, rotation)
    }

    private func drawSelection(around mark: ScreenshotMarkup.Mark, in context: CGContext) {
        let size = 6 / scale
        let color = NSColor.controlAccentColor.cgColor
        context.setStrokeColor(color)
        context.setFillColor(color)
        context.setLineWidth(1 / scale)

        // Endpoints for arrow/line
        if let (start, end) = mark.endpoints {
            for pt in [start, end] {
                let circle = CGRect(x: pt.x - size * 0.75, y: pt.y - size * 0.75, width: size * 1.5, height: size * 1.5)
                context.setFillColor(CGColor(gray: 1, alpha: 1))
                context.fillEllipse(in: circle)
                context.setStrokeColor(color)
                context.strokeEllipse(in: circle)
            }
            return
        }

        // 8-handle free-resize box for rectangular marks
        if let rect = mark.rectGeometry {
            context.stroke(rect)
            for handle in RectHandle.allCases {
                let pt = rectHandlePoint(handle, in: rect)
                let box = CGRect(x: pt.x - size / 2, y: pt.y - size / 2, width: size, height: size)
                context.setFillColor(CGColor(gray: 1, alpha: 1))
                context.fill(box)
                context.setStrokeColor(color)
                context.stroke(box)
            }
            return
        }

        let geometry = handles(around: mark)
        context.beginPath()
        context.addLines(between: geometry.corners)
        context.closePath()
        context.strokePath()
        context.setFillColor(color)
        for handle in geometry.corners {
            context.fill(CGRect(x: handle.x - size / 2, y: handle.y - size / 2, width: size, height: size))
        }
        if let (anchor, handle) = geometry.rotation {
            context.strokeLineSegments(between: [anchor, handle])
            context.fillEllipse(in: CGRect(x: handle.x - size * 0.7, y: handle.y - size * 0.7,
                                          width: size * 1.4, height: size * 1.4))
        }
    }

    private func beginSelection(at point: CGPoint, editText: Bool) {
        if let mark = selectedMark, !editText {
            let hitRadius = 8 / scale
            if let (start, end) = mark.endpoints {
                if hypot(start.x - point.x, start.y - point.y) <= hitRadius {
                    selectionDrag = .moveEndpoint(isStart: true)
                    return
                }
                if hypot(end.x - point.x, end.y - point.y) <= hitRadius {
                    selectionDrag = .moveEndpoint(isStart: false)
                    return
                }
            } else if let rect = mark.rectGeometry {
                if let handle = RectHandle.allCases.first(where: {
                    let pt = rectHandlePoint($0, in: rect)
                    return hypot(pt.x - point.x, pt.y - point.y) <= hitRadius
                }) {
                    selectionDrag = .resizeRect(handle: handle, initial: rect)
                    return
                }
            } else {
                let geometry = handles(around: mark)
                if let (_, handle) = geometry.rotation, hypot(handle.x - point.x, handle.y - point.y) <= hitRadius {
                    let center = CGPoint(x: mark.bounds.midX, y: mark.bounds.midY)
                    selectionDrag = .rotate(initialAngle: atan2(point.y - center.y, point.x - center.x), center: center)
                    return
                }
                if let index = geometry.corners.firstIndex(where: { hypot($0.x - point.x, $0.y - point.y) <= 7 / scale }) {
                    selectionDrag = .resizeProportional(pointer: point, handle: geometry.corners[index],
                                                        anchor: geometry.corners[(index + 2) % 4])
                    return
                }
            }
        }
        selectedIndex = hitMarkIndex(at: point)
        if editText { editSelectedText() }
        else if selectedIndex != nil { selectionDrag = .move(point) }
        updated()
    }

    private func dragSelection(to point: CGPoint, constrained: Bool) {
        guard let selectionDrag, let mark = selectedMark else { return }
        switch selectionDrag {
        case let .move(start):
            let transform = CGAffineTransform(translationX: point.x - start.x, y: point.y - start.y)
            movingMark = transform.isIdentity ? nil : mark.transformed(transform)

        case let .moveEndpoint(isStart):
            guard let (start, end) = mark.endpoints else { return }
            let anchor = isStart ? end : start
            var moved = point
            if constrained {
                let dx = moved.x - anchor.x, dy = moved.y - anchor.y
                let length = hypot(dx, dy)
                if length > 0 {
                    let angle = (atan2(dy, dx) / (.pi / 4)).rounded() * (.pi / 4)
                    moved = CGPoint(x: anchor.x + cos(angle) * length, y: anchor.y + sin(angle) * length)
                }
            }
            movingMark = isStart ? mark.replacingEndpoints(moved, end) : mark.replacingEndpoints(start, moved)

        case let .resizeRect(handle, initial):
            var minX = initial.minX, minY = initial.minY, maxX = initial.maxX, maxY = initial.maxY
            switch handle {
            case .bottomLeft: minX = point.x; minY = point.y
            case .left: minX = point.x
            case .topLeft: minX = point.x; maxY = point.y
            case .top: maxY = point.y
            case .topRight: maxX = point.x; maxY = point.y
            case .right: maxX = point.x
            case .bottomRight: maxX = point.x; minY = point.y
            case .bottom: minY = point.y
            }
            var rect = CGRect(x: min(minX, maxX), y: min(minY, maxY),
                              width: max(4, abs(maxX - minX)), height: max(4, abs(maxY - minY)))
            if constrained && initial.height > 0 {
                let ratio = initial.width / initial.height
                rect.size.height = max(4, rect.width / ratio)
            }
            movingMark = mark.replacingRect(rect)

        case let .resizeProportional(pointer, handle, anchor):
            let dx = handle.x - anchor.x, dy = handle.y - anchor.y
            let fraction = ((point.x - pointer.x) * dx + (point.y - pointer.y) * dy) / (dx * dx + dy * dy)
            let factor = max(0.2, min(8, 1 + fraction))
            let transform = CGAffineTransform(a: factor, b: 0, c: 0, d: factor,
                                              tx: anchor.x * (1 - factor), ty: anchor.y * (1 - factor))
            let resized = mark.transformed(transform)
            if constrained, case let .text(annotation) = resized, annotation.angle != 0 {
                movingMark = .text(annotation.rotated(by: -annotation.angle, around: anchor))
            } else {
                movingMark = transform.isIdentity ? nil : resized
            }

        case let .rotate(initialAngle, center):
            let currentAngle: CGFloat
            switch mark {
            case let .text(annotation): currentAngle = annotation.angle
            case let .replaceText(patch): currentAngle = patch.annotation.angle
            default: return
            }
            let delta = atan2(point.y - center.y, point.x - center.x) - initialAngle
            let angle = currentAngle + delta
            let increment = CGFloat.pi / 12
            let target = constrained ? (angle / increment).rounded() * increment : angle
            switch mark {
            case let .text(annotation):
                movingMark = .text(annotation.rotated(by: target - currentAngle, around: center))
            case let .replaceText(patch):
                movingMark = .replaceText(patch.rotated(by: target - currentAngle, around: center))
            default: break
            }
        }
        needsDisplay = true
    }

    private func updated() {
        needsDisplay = true
        window?.invalidateCursorRects(for: self)
        onChange?()
    }
}
