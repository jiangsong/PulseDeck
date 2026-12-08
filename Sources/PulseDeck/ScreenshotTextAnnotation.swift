import AppKit
import CoreText

struct ScreenshotTextStyle: Equatable {
    var family: String?
    var size: CGFloat
    var bold = true
    var italic = false
    var monospaced = false
    var kern: CGFloat = 0
    var foreground = NSColor(srgbRed: 0.96, green: 0.19, blue: 0.23, alpha: 1)
    var background: NSColor?
    var outline = NSColor.black
    var outlineWidth: CGFloat = 0

    func font(at scale: CGFloat = 1) -> NSFont {
        let pointSize = max(1, size * scale)
        if family == nil && monospaced {
            let mono = NSFont.monospacedSystemFont(ofSize: pointSize, weight: bold ? .bold : .regular)
            return italic ? NSFontManager.shared.convert(mono, toHaveTrait: .italicFontMask) : mono
        }
        let system = NSFont.systemFont(ofSize: pointSize, weight: bold ? .semibold : .regular)
        var traits: NSFontTraitMask = []
        if bold { traits.insert(.boldFontMask) }
        if italic { traits.insert(.italicFontMask) }
        if let family,
           let font = NSFontManager.shared.font(withFamily: family, traits: traits, weight: bold ? 9 : 5, size: pointSize) {
            return font
        }
        let base = family.flatMap { NSFont(name: $0, size: pointSize) } ?? system
        return traits.isEmpty ? base : NSFontManager.shared.convert(base, toHaveTrait: traits)
    }
}

struct ScreenshotTextAnnotation: Equatable {
    var text: String
    var origin: CGPoint
    var width: CGFloat
    var angle: CGFloat = 0
    var style: ScreenshotTextStyle

    var padding: CGFloat { max(2, style.size * 0.20, style.outlineWidth) }
    var horizontalPadding: CGFloat { min(padding, max(0, (width - 1) / 2)) }

    private var attributedText: NSAttributedString {
        var attributes: [NSAttributedString.Key: Any] = [
            .init(kCTFontAttributeName as String): style.font() as CTFont,
            .init(kCTForegroundColorAttributeName as String): style.foreground.cgColor
        ]
        if abs(style.kern) > 0.01 {
            attributes[.init(kCTKernAttributeName as String)] = style.kern
        }
        if style.outlineWidth > 0 {
            attributes[.init(kCTStrokeColorAttributeName as String)] = style.outline.cgColor
            attributes[.init(kCTStrokeWidthAttributeName as String)] = -100 * style.outlineWidth / style.size
        }
        return NSAttributedString(string: text, attributes: attributes)
    }

    var box: CGRect {
        layout(for: CTFramesetterCreateWithAttributedString(attributedText)).box
    }

    var transform: CGAffineTransform {
        CGAffineTransform(translationX: origin.x, y: origin.y).rotated(by: angle)
    }

    var bounds: CGRect { box.applying(transform) }

    func transformed(_ transform: CGAffineTransform) -> Self {
        var output = self
        output.origin = origin.applying(transform)
        output.width *= transform.a
        output.style.size *= transform.a
        output.style.kern *= transform.a
        output.style.outlineWidth *= transform.a
        return output
    }

    func rotated(by delta: CGFloat, around center: CGPoint) -> Self {
        var output = self
        let offset = CGPoint(x: origin.x - center.x, y: origin.y - center.y)
            .applying(CGAffineTransform(rotationAngle: delta))
        output.origin = CGPoint(x: center.x + offset.x, y: center.y + offset.y)
        output.angle = (angle + delta).truncatingRemainder(dividingBy: .pi * 2)
        return output
    }

    private func layout(for setter: CTFramesetter) -> (box: CGRect, content: CGRect) {
        let textWidth = max(1, width - horizontalPadding * 2)
        let dimensions = CTFramesetterSuggestFrameSizeWithConstraints(
            setter, CFRangeMake(0, 0), nil, CGSize(width: textWidth, height: .greatestFiniteMagnitude), nil
        )
        // Core Text's suggested height can omit a final empty line, which the input still displays.
        let font = style.font()
        let lineHeight = ceil(font.ascender - font.descender + font.leading)
        let contentHeight = max(lineHeight, ceil(dimensions.height)) + (text.hasSuffix("\n") ? lineHeight : 0)
        let content = CGRect(x: horizontalPadding, y: -contentHeight - padding, width: textWidth, height: contentHeight)
        let boxWidth = min(width, max(1, ceil(dimensions.width)) + horizontalPadding * 2)
        let box = CGRect(x: 0, y: -contentHeight - padding * 2, width: boxWidth, height: contentHeight + padding * 2)
        return (box, content)
    }

    func draw(in context: CGContext) {
        let setter = CTFramesetterCreateWithAttributedString(attributedText)
        let layout = layout(for: setter)
        context.saveGState()
        defer { context.restoreGState() }
        context.concatenate(transform)
        if let background = style.background {
            context.setFillColor(background.cgColor)
            context.fill(layout.box)
        }
        let path = CGPath(rect: layout.content, transform: nil)
        let frame = CTFramesetterCreateFrame(setter, CFRangeMake(0, 0), path, nil)
        context.textMatrix = .identity
        CTFrameDraw(frame, context)
    }

    /// Returns the exact tight glyph ink bounds of the first rendered line in local coordinates
    /// (relative to `origin`), matching where `CTFrameDraw` actually paints the glyphs.
    func firstLineGlyphBounds() -> CGRect? {
        guard !text.isEmpty else { return nil }
        let setter = CTFramesetterCreateWithAttributedString(attributedText)
        let layout = layout(for: setter)
        let path = CGPath(rect: layout.content, transform: nil)
        let frame = CTFramesetterCreateFrame(setter, CFRangeMake(0, 0), path, nil)
        let lines = CTFrameGetLines(frame) as? [CTLine] ?? []
        guard let firstLine = lines.first else { return nil }
        var lineOrigin = CGPoint.zero
        CTFrameGetLineOrigins(frame, CFRangeMake(0, 1), &lineOrigin)
        let glyphRect = CTLineGetBoundsWithOptions(firstLine, .useGlyphPathBounds)
        return CGRect(
            x: layout.content.minX + lineOrigin.x + glyphRect.minX,
            y: layout.content.minY + lineOrigin.y + glyphRect.minY,
            width: glyphRect.width,
            height: glyphRect.height
        )
    }
}
