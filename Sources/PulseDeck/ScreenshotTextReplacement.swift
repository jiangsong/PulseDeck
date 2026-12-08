import AppKit
import CoreGraphics
import CoreText
import Foundation
import NaturalLanguage
import SwiftUI
import Translation
import Vision

enum TextPatchBackground: Equatable, Sendable {
    case solid(PixelColor)
    case verticalGradient(top: PixelColor, bottom: PixelColor)

    var primaryColor: PixelColor {
        switch self {
        case .solid(let c): return c
        case .verticalGradient(let top, let bottom):
            return PixelColor(
                red: UInt8((Int(top.red) + Int(bottom.red)) / 2),
                green: UInt8((Int(top.green) + Int(bottom.green)) / 2),
                blue: UInt8((Int(top.blue) + Int(bottom.blue)) / 2)
            )
        }
    }

    func interpolatedColor(atFractionFromBottom t: CGFloat) -> PixelColor {
        switch self {
        case .solid(let c): return c
        case .verticalGradient(let top, let bottom):
            let clamped = max(0, min(1, t))
            let r = CGFloat(bottom.red) + (CGFloat(top.red) - CGFloat(bottom.red)) * clamped
            let g = CGFloat(bottom.green) + (CGFloat(top.green) - CGFloat(bottom.green)) * clamped
            let b = CGFloat(bottom.blue) + (CGFloat(top.blue) - CGFloat(bottom.blue)) * clamped
            return PixelColor(red: UInt8(r.rounded()), green: UInt8(g.rounded()), blue: UInt8(b.rounded()))
        }
    }

    func fill(_ rect: CGRect, in context: CGContext) {
        context.saveGState()
        defer { context.restoreGState() }
        switch self {
        case .solid(let color):
            context.setFillColor(color.cgColor)
            context.fill(rect)
        case .verticalGradient(let top, let bottom):
            let space = CGColorSpace(name: CGColorSpace.sRGB)!
            let colors = [bottom.cgColor, top.cgColor] as CFArray
            if let gradient = CGGradient(colorsSpace: space, colors: colors, locations: [0, 1]) {
                context.clip(to: rect)
                context.drawLinearGradient(
                    gradient,
                    start: CGPoint(x: rect.midX, y: rect.minY),
                    end: CGPoint(x: rect.midX, y: rect.maxY),
                    options: [.drawsBeforeStartLocation, .drawsAfterEndLocation]
                )
            } else {
                context.setFillColor(primaryColor.cgColor)
                context.fill(rect)
            }
        }
    }
}

struct TextRegionAppearance: Equatable, Sendable {
    let background: TextPatchBackground
    let foreground: PixelColor
    let estimatedFontSize: CGFloat
    let estimatedBold: Bool
    let estimatedMonospaced: Bool
    let estimatedKern: CGFloat
    let inkRect: CGRect
}

struct DetectedTextRegion: Identifiable, Equatable, Sendable {
    let id: UUID
    let text: String
    /// Pixel-space rectangle using CoreGraphics bottom-left origin (matching ScreenshotMarkup coordinates).
    let rect: CGRect
    let angle: CGFloat
    let appearance: TextRegionAppearance

    init(id: UUID = UUID(), text: String, rect: CGRect, angle: CGFloat = 0, appearance: TextRegionAppearance) {
        self.id = id
        self.text = text
        self.rect = rect
        self.angle = angle
        self.appearance = appearance
    }

    func makePatch(newText: String? = nil, in imageBounds: CGRect) -> ScreenshotTextPatch {
        let replacement = newText ?? text
        let fontSize = appearance.estimatedFontSize
        let style = ScreenshotTextStyle(
            family: nil,
            size: fontSize,
            bold: appearance.estimatedBold,
            italic: false,
            monospaced: appearance.estimatedMonospaced,
            kern: appearance.estimatedKern,
            foreground: appearance.foreground.nsColor,
            background: nil,
            outline: .black,
            outlineWidth: 0
        )
        let font = style.font()
        let padding = max(2, fontSize * 0.20)
        let targetInk = appearance.inkRect.isEmpty ? rect : appearance.inkRect

        // Measure single-line natural width (including solved kern/monospace) so clicking a line never wraps prematurely.
        var lineAttrs: [NSAttributedString.Key: Any] = [
            NSAttributedString.Key(kCTFontAttributeName as String): font as CTFont
        ]
        if abs(style.kern) > 0.01 {
            lineAttrs[NSAttributedString.Key(kCTKernAttributeName as String)] = style.kern
        }
        let naturalLine = CTLineCreateWithAttributedString(NSAttributedString(string: replacement, attributes: lineAttrs))
        let measuredWidth = ceil(CGFloat(CTLineGetTypographicBounds(naturalLine, nil, nil, nil))) + padding * 2 + 4
        let desiredWidth = max(targetInk.width + padding * 2, measuredWidth)
        let maxAvailWidth = max(16, imageBounds.maxX - max(imageBounds.minX, targetInk.minX - padding))
        let availableWidth = max(min(maxAvailWidth, desiredWidth), min(targetInk.width + padding * 2, imageBounds.width))

        // Build annotation at origin .zero, measure exact CoreText first-line glyph bounds,
        // and solve origin so rendered glyphs land pixel-for-pixel on top of targetInk!
        var annotation = ScreenshotTextAnnotation(
            text: replacement,
            origin: .zero,
            width: availableWidth,
            angle: angle,
            style: style
        )
        if let glyphRect = annotation.firstLineGlyphBounds() {
            let solvedX = targetInk.minX - glyphRect.minX
            let solvedY = targetInk.midY - glyphRect.midY
            annotation.origin = CGPoint(
                x: max(imageBounds.minX, min(imageBounds.maxX - 16, solvedX)),
                y: min(imageBounds.maxY, max(imageBounds.minY + 8, solvedY))
            )
        } else {
            let desiredOriginY = targetInk.midY + padding + font.ascender - font.capHeight / 2
            annotation.origin = CGPoint(
                x: max(imageBounds.minX, targetInk.minX - padding),
                y: min(imageBounds.maxY, desiredOriginY)
            )
        }
        return ScreenshotTextPatch(
            originalRect: rect.union(targetInk),
            originalText: text,
            background: appearance.background,
            annotation: annotation
        )
    }
}

struct ScreenshotTextPatch: Equatable {
    var originalRect: CGRect
    var originalText: String
    var background: TextPatchBackground
    var annotation: ScreenshotTextAnnotation
    var erasePadding: CGFloat = 1.0

    var eraseRect: CGRect {
        let base = originalRect.insetBy(dx: -1.5, dy: -erasePadding)
        guard annotation.style.background == nil else { return base }
        let isMultiline = annotation.text.contains("\n")
        if isMultiline {
            let trimY = max(0, annotation.padding - erasePadding)
            let tightText = annotation.bounds.insetBy(dx: 0, dy: min(trimY, annotation.bounds.height * 0.25))
            return base.union(tightText)
        }
        // Single-line replacement: only expand horizontally if the new text is wider;
        // keep vertical erasure strictly within originalRect ± erasePadding so adjacent lines are never clipped.
        let minX = min(base.minX, annotation.bounds.minX)
        let maxX = max(base.maxX, annotation.bounds.maxX)
        return CGRect(x: minX, y: base.minY, width: maxX - minX, height: base.height)
    }

    var bounds: CGRect {
        eraseRect.union(annotation.bounds)
    }

    func transformed(_ transform: CGAffineTransform) -> ScreenshotTextPatch {
        var copy = self
        // Keep originalRect anchored over the old text when translating, scale both when resizing
        if abs(transform.a - 1) > 0.001 || abs(transform.d - 1) > 0.001 {
            copy.originalRect = originalRect.applying(transform)
        }
        copy.annotation = annotation.transformed(transform)
        return copy
    }

    func rotated(by delta: CGFloat, around center: CGPoint) -> ScreenshotTextPatch {
        var copy = self
        copy.annotation = annotation.rotated(by: delta, around: center)
        return copy
    }

    func draw(in context: CGContext) {
        context.saveGState()
        defer { context.restoreGState() }
        // 1. Always erase the full original text area with the sampled solid/gradient background
        background.fill(eraseRect.integral, in: context)
        // 2. Render the replacement text on top
        annotation.draw(in: context)
    }
}

enum ScreenshotTextDetector {
    static func detect(in image: CGImage, crop: CGRect? = nil,
                       autoDetectLanguages: Bool? = nil) async throws -> [DetectedTextRegion] {
        let autoDetect = autoDetectLanguages ?? ScreenshotPreferences.load().ocrAutoDetectLanguages
        let bounds = CGRect(x: 0, y: 0, width: image.width, height: image.height)
        let activeCrop = crop?.intersection(bounds) ?? bounds

        return try await Task.detached(priority: .userInitiated) {
            let request = VNRecognizeTextRequest()
            request.recognitionLevel = .accurate
            request.usesLanguageCorrection = true
            let supported = Set(try request.supportedRecognitionLanguages())
            if autoDetect {
                request.automaticallyDetectsLanguage = true
                let preferred = ["zh-Hans", "zh-Hant", "en-US", "ja-JP", "ko-KR", "fr-FR", "de-DE", "es-ES"]
                    .filter(supported.contains)
                if !preferred.isEmpty { request.recognitionLanguages = preferred }
            } else {
                let languages = ["zh-Hans", "zh-Hant", "en-US"].filter(supported.contains)
                if !languages.isEmpty { request.recognitionLanguages = languages }
            }
            try VNImageRequestHandler(cgImage: image, orientation: .up).perform([request])
            let observations = request.results ?? []
            var regions: [DetectedTextRegion] = []
            let imgW = CGFloat(image.width), imgH = CGFloat(image.height)

            for obs in observations {
                guard let candidate = obs.topCandidates(1).first else { continue }
                let text = candidate.string.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !text.isEmpty else { continue }

                let box = obs.boundingBox
                let pixelRect = CGRect(
                    x: box.minX * imgW,
                    y: box.minY * imgH,
                    width: box.width * imgW,
                    height: box.height * imgH
                ).intersection(bounds)
                guard pixelRect.width >= 4, pixelRect.height >= 4 else { continue }
                guard activeCrop.intersects(pixelRect) else { continue }

                let dx = (obs.topRight.x - obs.topLeft.x) * imgW
                let dy = (obs.topRight.y - obs.topLeft.y) * imgH
                let rawAngle = atan2(dy, dx)
                let angle: CGFloat = abs(rawAngle) < (.pi / 90) ? 0 : rawAngle // snap < 2° to horizontal

                let appearance = analyzeAppearance(in: image, rect: pixelRect, text: text)
                regions.append(DetectedTextRegion(text: text, rect: pixelRect, angle: angle, appearance: appearance))
            }

            // Sort top-to-bottom (higher CG y first), then left-to-right
            return regions.sorted { lhs, rhs in
                let rowThreshold = max(lhs.rect.height, rhs.rect.height) * 0.5
                if abs(lhs.rect.midY - rhs.rect.midY) <= rowThreshold {
                    return lhs.rect.minX < rhs.rect.minX
                }
                return lhs.rect.midY > rhs.rect.midY
            }
        }.value
    }

    /// Analyzes the local pixel neighborhood around and inside a text rect (in CoreGraphics bottom-left coordinates)
    /// to reconstruct background fill (solid or vertical gradient), foreground ink color, font size, and weight.
    static func analyzeAppearance(in image: CGImage, rect: CGRect, text: String = "") -> TextRegionAppearance {
        let imgW = image.width, imgH = image.height
        let pad = 4
        // Convert CG bottom-left rect to top-left bitmap coordinates for CGImage.cropping
        let topLeftX = max(0, Int(floor(rect.minX)) - pad)
        let topLeftY = max(0, imgH - Int(ceil(rect.maxY)) - pad)
        let rightX = min(imgW, Int(ceil(rect.maxX)) + pad)
        let bottomY = min(imgH, imgH - Int(floor(rect.minY)) + pad)
        let patchW = max(1, rightX - topLeftX)
        let patchH = max(1, bottomY - topLeftY)

        let cropRect = CGRect(x: topLeftX, y: topLeftY, width: patchW, height: patchH)
        guard let sub = image.cropping(to: cropRect),
              let ctx = CGContext(
                data: nil, width: patchW, height: patchH, bitsPerComponent: 8, bytesPerRow: patchW * 4,
                space: CGColorSpace(name: CGColorSpace.sRGB)!,
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
              ),
              let rawPtr = ctx.data else {
            return TextRegionAppearance(
                background: .solid(PixelColor(red: 255, green: 255, blue: 255)),
                foreground: PixelColor(red: 0, green: 0, blue: 0),
                estimatedFontSize: max(9, rect.height.rounded()),
                estimatedBold: false,
                estimatedMonospaced: false,
                estimatedKern: 0,
                inkRect: rect
            )
        }
        ctx.draw(sub, in: CGRect(x: 0, y: 0, width: patchW, height: patchH))
        let bytes = rawPtr.assumingMemoryBound(to: UInt8.self)

        func pixelAt(_ x: Int, _ y: Int) -> PixelColor {
            let offset = (y * patchW + x) * 4
            return PixelColor(red: bytes[offset], green: bytes[offset + 1], blue: bytes[offset + 2], alpha: bytes[offset + 3])
        }

        // Local bounds of the text rect inside our top-left patch buffer
        let innerMinX = max(0, Int(floor(rect.minX)) - topLeftX)
        let innerMaxX = min(patchW - 1, Int(ceil(rect.maxX)) - topLeftX - 1)
        let innerMinY = max(0, (imgH - Int(ceil(rect.maxY))) - topLeftY)
        let innerMaxY = min(patchH - 1, (imgH - Int(floor(rect.minY))) - topLeftY - 1)

        var topRing: [PixelColor] = []
        var bottomRing: [PixelColor] = []
        var sideRing: [PixelColor] = []

        if innerMinY > 0 {
            for y in 0..<innerMinY {
                for x in innerMinX...max(innerMinX, innerMaxX) { topRing.append(pixelAt(x, y)) }
            }
        }
        if innerMaxY + 1 < patchH {
            for y in (innerMaxY + 1)..<patchH {
                for x in innerMinX...max(innerMinX, innerMaxX) { bottomRing.append(pixelAt(x, y)) }
            }
        }
        for y in innerMinY...max(innerMinY, innerMaxY) {
            for x in 0..<innerMinX { sideRing.append(pixelAt(x, y)) }
            if innerMaxX + 1 < patchW {
                for x in (innerMaxX + 1)..<patchW { sideRing.append(pixelAt(x, y)) }
            }
        }

        let allBorder = topRing + bottomRing + sideRing
        let fallbackBg = allBorder.isEmpty ? pixelAt(0, 0) : medianColor(allBorder)
        let topColor = topRing.isEmpty ? fallbackBg : medianColor(topRing)
        let bottomColor = bottomRing.isEmpty ? fallbackBg : medianColor(bottomRing)

        let topBottomDiff = colorDistance(topColor, bottomColor)
        let topSpread = averageDistance(in: topRing, to: topColor)
        let bottomSpread = averageDistance(in: bottomRing, to: bottomColor)

        let background: TextPatchBackground
        if !topRing.isEmpty && !bottomRing.isEmpty
            && topBottomDiff >= 12 && topBottomDiff <= 180
            && topSpread <= 18 && bottomSpread <= 18 {
            background = .verticalGradient(top: topColor, bottom: bottomColor)
        } else {
            background = .solid(fallbackBg)
        }

        // Adaptive noise floor from the border ring (handles lossless PNGs and compressed JPEGs alike)
        let borderDistances = allBorder.map { colorDistance($0, fallbackBg) }.sorted()
        let noiseFloor: Double
        if borderDistances.isEmpty {
            noiseFloor = 6.0
        } else {
            let p85 = borderDistances[min(borderDistances.count - 1, Int(Double(borderDistances.count) * 0.85))]
            noiseFloor = max(6.0, min(20.0, p85 * 1.5))
        }

        // Foreground extraction using adaptive contrast above background noise
        var fgCandidates: [(PixelColor, Double)] = []
        let heightSpan = max(1, innerMaxY - innerMinY)
        for y in innerMinY...max(innerMinY, innerMaxY) {
            let t = 1.0 - CGFloat(y - innerMinY) / CGFloat(heightSpan)
            let localBg = background.interpolatedColor(atFractionFromBottom: t)
            for x in innerMinX...max(innerMinX, innerMaxX) {
                let px = pixelAt(x, y)
                let dist = colorDistance(px, localBg)
                if dist > noiseFloor + 14.0 {
                    fgCandidates.append((px, dist))
                }
            }
        }

        let foreground: PixelColor
        if !fgCandidates.isEmpty {
            fgCandidates.sort { $0.1 > $1.1 }
            let coreCount = max(1, Int(Double(fgCandidates.count) * 0.30))
            foreground = medianColor(fgCandidates.prefix(coreCount).map(\.0))
        } else {
            foreground = background.primaryColor.isLight
                ? PixelColor(red: 20, green: 20, blue: 20)
                : PixelColor(red: 245, green: 245, blue: 245)
        }

        // Continuous contrast-energy profile: immune to stray 1px noise, link underlines,
        // JPEG compression artifacts, and adjacent tight lines.
        let obsProfile = extractEnergyProfile(
            bytes: bytes,
            strideW: patchW,
            x0: innerMinX,
            x1: max(innerMinX, innerMaxX),
            y0: innerMinY,
            y1: max(innerMinY, innerMaxY),
            background: background,
            foreground: foreground,
            noiseFloor: noiseFloor
        )

        let inkRect: CGRect
        if obsProfile.hasInk {
            let cgMinX = topLeftX + innerMinX + obsProfile.minX
            let cgMaxX = topLeftX + innerMinX + obsProfile.maxX
            let cgMinY = imgH - 1 - (topLeftY + innerMinY + obsProfile.botRow)
            let cgMaxY = imgH - 1 - (topLeftY + innerMinY + obsProfile.topRow)
            inkRect = CGRect(
                x: CGFloat(cgMinX),
                y: CGFloat(cgMinY),
                width: CGFloat(max(1, cgMaxX - cgMinX + 1)),
                height: CGFloat(max(1, cgMaxY - cgMinY + 1))
            )
        } else {
            inkRect = rect
        }

        let (estimatedFontSize, estimatedBold, estimatedMonospaced, estimatedKern) = solveTypography(
            text: text,
            observed: obsProfile,
            background: background.primaryColor,
            foreground: foreground,
            fallbackHeight: inkRect.height
        )

        return TextRegionAppearance(
            background: background,
            foreground: foreground,
            estimatedFontSize: estimatedFontSize,
            estimatedBold: estimatedBold,
            estimatedMonospaced: estimatedMonospaced,
            estimatedKern: estimatedKern,
            inkRect: inkRect
        )
    }

    private struct EnergyProfile {
        let hasInk: Bool
        /// Continuous cumulative vertical energy quantile span (p95 - p05) in pixels.
        let qSpan: Double
        /// Valley-isolated main text band rows (local 0-based top-down coordinates).
        let topRow: Int
        let botRow: Int
        /// Horizontal extent of ink within the isolated band (local 0-based coordinates).
        let minX: Int
        let maxX: Int
        /// Scale- and tracking-invariant continuous stroke thickness: 2 * totalEnergy / perimeterEnergy.
        let strokeWidth: Double

        var inkWidth: Double { Double(max(1, maxX - minX + 1)) }
    }

    private static func quantilePosition(_ weights: [Double], q: Double) -> Double {
        let total = weights.reduce(0, +)
        guard total > 0 else { return Double(weights.count) * q }
        let target = total * q
        var acc = 0.0
        for (idx, weight) in weights.enumerated() {
            if acc + weight >= target {
                let frac = weight > 1e-9 ? (target - acc) / weight : 0.5
                return Double(idx) + frac
            }
            acc += weight
        }
        return Double(weights.count)
    }

    private static func extractEnergyProfile(bytes: UnsafePointer<UInt8>,
                                             strideW: Int,
                                             x0: Int, x1: Int,
                                             y0: Int, y1: Int,
                                             background: TextPatchBackground,
                                             foreground: PixelColor,
                                             noiseFloor: Double) -> EnergyProfile {
        let h = max(1, y1 - y0 + 1)
        let w = max(1, x1 - x0 + 1)
        let fgContrast = colorDistance(foreground, background.primaryColor)
        let denom = max(20.0, fgContrast - noiseFloor)

        var eGrid = Array(repeating: 0.0, count: w * h)
        var rowEnergy = Array(repeating: 0.0, count: h)
        var maxHorizontalRun = Array(repeating: 0, count: h)

        for ry in 0..<h {
            let t = h > 1 ? 1.0 - CGFloat(ry) / CGFloat(h - 1) : 0.5
            let localBg = background.interpolatedColor(atFractionFromBottom: t)
            var currentRun = 0
            var bestRun = 0
            for rx in 0..<w {
                let off = ((y0 + ry) * strideW + (x0 + rx)) * 4
                let px = PixelColor(red: bytes[off], green: bytes[off + 1], blue: bytes[off + 2], alpha: bytes[off + 3])
                let dist = colorDistance(px, localBg)
                let e = max(0.0, min(1.0, (dist - noiseFloor) / denom))
                eGrid[ry * w + rx] = e
                rowEnergy[ry] += e
                if e >= 0.25 {
                    currentRun += 1
                    if currentRun > bestRun { bestRun = currentRun }
                } else {
                    currentRun = 0
                }
            }
            maxHorizontalRun[ry] = bestRun
        }

        // Suppress horizontal link underlines and box/table borders in top/bottom fringe rows.
        if h >= 8 {
            let runThreshold = max(18, Int(Double(h) * 1.6))
            let topFringe = max(1, h / 5)
            let bottomFringeStart = h - max(2, Int(Double(h) * 0.28))
            for ry in 0..<h {
                let isFringe = (ry <= topFringe) || (ry >= bottomFringeStart)
                if isFringe && maxHorizontalRun[ry] >= runThreshold {
                    rowEnergy[ry] = 0
                    for rx in 0..<w { eGrid[ry * w + rx] = 0 }
                }
            }
        }

        // Partition into contiguous vertical bands above a scale-invariant valley floor and pick the band
        // with the largest total integrated energy (immune to a thin sliver of an adjacent line at top/bottom).
        let globalPeak = rowEnergy.max() ?? 0
        guard globalPeak > 0.1 else {
            return EnergyProfile(hasInk: false, qSpan: Double(h), topRow: 0, botRow: h - 1,
                                 minX: 0, maxX: w - 1, strokeWidth: 0)
        }

        let valleyFloor = globalPeak * 0.03
        var bestTop = 0
        var bestBot = h - 1
        var bestEnergy = -1.0
        var scanRow = 0
        while scanRow < h {
            if rowEnergy[scanRow] >= valleyFloor {
                let start = scanRow
                var sumE = 0.0
                while scanRow < h && rowEnergy[scanRow] >= valleyFloor {
                    sumE += rowEnergy[scanRow]
                    scanRow += 1
                }
                let end = scanRow - 1
                if sumE > bestEnergy {
                    bestEnergy = sumE
                    bestTop = start
                    bestBot = end
                }
            } else {
                scanRow += 1
            }
        }
        let topR = bestTop
        let botR = bestBot

        let bandEnergy = Array(rowEnergy[topR...botR])
        let p05 = quantilePosition(bandEnergy, q: 0.05)
        let p95 = quantilePosition(bandEnergy, q: 0.95)

        var colEnergy = Array(repeating: 0.0, count: w)
        var totalEnergy = 0.0
        var perimeterEnergy = 0.0
        for ry in topR...botR {
            for rx in 0..<w {
                let e = eGrid[ry * w + rx]
                colEnergy[rx] += e
                totalEnergy += e
                let rightE = rx + 1 < w ? eGrid[ry * w + rx + 1] : 0.0
                let downE = ry + 1 <= botR ? eGrid[(ry + 1) * w + rx] : 0.0
                let leftEdge = rx == 0 ? e : 0.0
                let topEdge = ry == topR ? e : 0.0
                perimeterEnergy += abs(e - rightE) + abs(e - downE) + leftEdge + topEdge
            }
        }
        let colPeak = colEnergy.max() ?? 0
        let colFloor = max(0.35, colPeak * 0.04)
        var minX = 0
        while minX < w && colEnergy[minX] < colFloor { minX += 1 }
        var maxX = w - 1
        while maxX > minX && colEnergy[maxX] < colFloor { maxX -= 1 }
        if minX >= w {
            minX = 0
            maxX = w - 1
        }
        let strokeWidth = perimeterEnergy > 1.0 ? (2.0 * totalEnergy / perimeterEnergy) : 0.0
        return EnergyProfile(
            hasInk: true,
            qSpan: max(1.0, p95 - p05),
            topRow: topR,
            botRow: botR,
            minX: minX,
            maxX: maxX,
            strokeWidth: strokeWidth
        )
    }

    private static func lineGlyphWidth(text: String, size: CGFloat, bold: Bool, monospaced: Bool) -> Double {
        let style = ScreenshotTextStyle(
            family: nil,
            size: size,
            bold: bold,
            italic: false,
            monospaced: monospaced,
            kern: 0,
            foreground: .white,
            background: nil,
            outline: .black,
            outlineWidth: 0
        )
        let line = CTLineCreateWithAttributedString(NSAttributedString(string: text, attributes: [
            NSAttributedString.Key(kCTFontAttributeName as String): style.font() as CTFont
        ]))
        return Double(CTLineGetBoundsWithOptions(line, .useGlyphPathBounds).width)
    }

    private static func syntheticEnergyProfile(text: String,
                                               size: CGFloat,
                                               bold: Bool,
                                               background: PixelColor,
                                               foreground: PixelColor) -> EnergyProfile {
        let style = ScreenshotTextStyle(
            family: nil,
            size: size,
            bold: bold,
            italic: false,
            monospaced: false,
            kern: 0,
            foreground: foreground.nsColor,
            background: nil,
            outline: .black,
            outlineWidth: 0
        )
        let font = style.font()
        let line = CTLineCreateWithAttributedString(NSAttributedString(string: text, attributes: [
            NSAttributedString.Key(kCTFontAttributeName as String): font as CTFont,
            NSAttributedString.Key(kCTForegroundColorAttributeName as String): foreground.cgColor
        ]))
        let gb = CTLineGetBoundsWithOptions(line, .useGlyphPathBounds)
        let rw = max(8, min(1400, Int(ceil(gb.width)) + 12))
        let rh = max(8, min(256, Int(ceil(gb.height)) + 12))
        guard let ctx = CGContext(
            data: nil, width: rw, height: rh, bitsPerComponent: 8, bytesPerRow: rw * 4,
            space: CGColorSpace(name: CGColorSpace.sRGB)!,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ), let ptr = ctx.data?.assumingMemoryBound(to: UInt8.self) else {
            return EnergyProfile(hasInk: false, qSpan: Double(max(1, gb.height)), topRow: 0, botRow: rh - 1,
                                 minX: 0, maxX: rw - 1, strokeWidth: 0)
        }
        ctx.setFillColor(background.cgColor)
        ctx.fill(CGRect(x: 0, y: 0, width: rw, height: rh))
        ctx.textMatrix = .identity
        ctx.textPosition = CGPoint(x: 6 - gb.minX, y: 6 - gb.minY)
        CTLineDraw(line, ctx)
        return extractEnergyProfile(
            bytes: ptr,
            strideW: rw,
            x0: 0, x1: rw - 1,
            y0: 0, y1: rh - 1,
            background: .solid(background),
            foreground: foreground,
            noiseFloor: 4.0
        )
    }

    /// Self-calibrating font-size, weight, monospace, and letter-spacing (kern) solver:
    /// matches the observed continuous vertical energy quantile span (p95 - p05), stroke thickness,
    /// and horizontal ink width directly against synthetic CoreText renders of the exact same string.
    private static func solveTypography(text: String,
                                        observed: EnergyProfile,
                                        background: PixelColor,
                                        foreground: PixelColor,
                                        fallbackHeight: CGFloat) -> (size: CGFloat, bold: Bool, monospaced: Bool, kern: CGFloat) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, observed.hasInk, observed.qSpan >= 2.0 else {
            let fallback = max(8, min(144, max(4, fallbackHeight).rounded()))
            return (fallback, false, false, 0)
        }

        let sample = trimmed.count > 36 ? String(trimmed.prefix(36)) : trimmed
        var size = max(8.0, min(144.0, CGFloat(observed.qSpan * 1.18)))
        for _ in 0..<4 {
            let syn = syntheticEnergyProfile(text: sample, size: size, bold: false,
                                             background: background, foreground: foreground)
            guard syn.qSpan > 1.0 else { break }
            size = max(8.0, min(144.0, size * CGFloat(observed.qSpan / syn.qSpan)))
        }

        let reg = syntheticEnergyProfile(text: sample, size: size, bold: false,
                                         background: background, foreground: foreground)
        let bld = syntheticEnergyProfile(text: sample, size: size, bold: true,
                                         background: background, foreground: foreground)
        let strokeMid = (reg.strokeWidth + bld.strokeWidth) / 2.0
        let estimatedBold = (bld.strokeWidth > reg.strokeWidth + 0.08) && (observed.strokeWidth > strokeMid + 0.03)

        var finalSize = size
        if estimatedBold {
            for _ in 0..<2 {
                let syn = syntheticEnergyProfile(text: sample, size: finalSize, bold: true,
                                                 background: background, foreground: foreground)
                guard syn.qSpan > 1.0 else { break }
                finalSize = max(8.0, min(144.0, finalSize * CGFloat(observed.qSpan / syn.qSpan)))
            }
        }
        let roundedSize = (finalSize * 2).rounded() / 2

        // Match horizontal character spacing: detect monospace ASCII/code lines and solve residual tracking (kern)
        // for terminal CJK grids or custom letter-spacing, while keeping standard proportional UI text at kern = 0.
        var estimatedMonospaced = false
        var estimatedKern: CGFloat = 0
        if trimmed.count >= 4 {
            let propW = lineGlyphWidth(text: trimmed, size: roundedSize, bold: estimatedBold, monospaced: false)
            let monoW = lineGlyphWidth(text: trimmed, size: roundedSize, bold: estimatedBold, monospaced: true)
            if monoW > propW * 1.07 && abs(observed.inkWidth - monoW) < abs(observed.inkWidth - propW) * 0.65 {
                estimatedMonospaced = true
            }
            let baseW = estimatedMonospaced ? monoW : propW
            let widthRatio = observed.inkWidth / max(1.0, baseW)
            if abs(widthRatio - 1.0) >= 0.04 {
                let gaps = Double(max(1, trimmed.count - 1))
                let rawKern = CGFloat((observed.inkWidth - baseW) / gaps)
                if abs(rawKern) >= 0.35 {
                    let clamped = max(-roundedSize * 0.08, min(roundedSize * 0.30, rawKern))
                    estimatedKern = (clamped * 10).rounded() / 10
                }
            }
        }
        return (roundedSize, estimatedBold, estimatedMonospaced, estimatedKern)
    }

    private static func medianColor(_ colors: [PixelColor]) -> PixelColor {
        guard !colors.isEmpty else { return PixelColor(red: 255, green: 255, blue: 255) }
        let reds = colors.map(\.red).sorted()
        let greens = colors.map(\.green).sorted()
        let blues = colors.map(\.blue).sorted()
        let mid = colors.count / 2
        return PixelColor(red: reds[mid], green: greens[mid], blue: blues[mid])
    }

    private static func colorDistance(_ a: PixelColor, _ b: PixelColor) -> Double {
        let dr = Double(a.red) - Double(b.red)
        let dg = Double(a.green) - Double(b.green)
        let db = Double(a.blue) - Double(b.blue)
        return sqrt(dr * dr + dg * dg + db * db)
    }

    private static func averageDistance(in colors: [PixelColor], to target: PixelColor) -> Double {
        guard !colors.isEmpty else { return 0 }
        let total = colors.reduce(0.0) { $0 + colorDistance($1, target) }
        return total / Double(colors.count)
    }
}

enum ScreenshotOverlayTranslator {
    /// Builds editable in-place replacement patches for translated strings, automatically adjusting font size
    /// downward when a translation is longer than the original bounding box width.
    static func buildReplacementPatches(from regions: [DetectedTextRegion],
                                        translatedTexts: [String],
                                        imageBounds: CGRect) -> [ScreenshotTextPatch] {
        zip(regions, translatedTexts).compactMap { region, translated in
            let cleaned = translated.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !cleaned.isEmpty, cleaned != region.text else { return nil }
            var patch = region.makePatch(newText: cleaned, in: imageBounds)
            // Keep width close to original region width (allowing slight breathing room) and auto-fit font size
            let targetWidth = max(region.rect.width + 8, min(imageBounds.maxX - patch.annotation.origin.x, region.rect.width * 1.2))
            patch.annotation.width = targetWidth
            let minSize = max(8, patch.annotation.style.size * 0.55)
            while patch.annotation.style.size > minSize && patch.annotation.box.height > region.rect.height * 1.45 {
                patch.annotation.style.size -= 1
            }
            return patch
        }
    }
}

@available(macOS 15.0, *)
@MainActor struct InPlaceImageTranslationSheet: View {
    let image: CGImage
    let crop: CGRect
    let onApply: ([ScreenshotTextPatch]) -> Void
    let onCancel: () -> Void

    @State private var targetLanguage: TranslationLanguage = .simplifiedChinese
    @State private var detectedRegions: [DetectedTextRegion] = []
    @State private var statusMessage: String?
    @State private var isWorking = false
    @State private var configuration: TranslationSession.Configuration?

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Translate Image Text In-Place")
                .font(.headline)
            Text("Detects text in the screenshot, translates each line on-device, and replaces the original text directly on the image.")
                .font(.caption)
                .foregroundStyle(.secondary)

            HStack {
                Text("Target Language")
                Picker("Target Language", selection: $targetLanguage) {
                    ForEach(TranslationLanguage.targetLanguages) { Text($0.title).tag($0) }
                }
                .labelsHidden()
            }

            if isWorking {
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text(statusMessage ?? String(localized: "Translating…"))
                        .foregroundStyle(.secondary)
                }
            } else if let statusMessage {
                Text(statusMessage)
                    .font(.caption)
                    .foregroundStyle(.orange)
            }

            HStack {
                Spacer()
                Button("Cancel", action: onCancel).keyboardShortcut(.cancelAction)
                Button("Translate & Overlay", action: beginTranslation)
                    .buttonStyle(.borderedProminent)
                    .disabled(isWorking)
                    .keyboardShortcut(.defaultAction)
            }
        }
        .padding(18)
        .frame(width: 400)
        .task {
            await preloadRegions()
        }
        .translationTask(configuration) { session in
            await runBatchTranslation(session: session)
        }
    }

    private func preloadRegions() async {
        isWorking = true
        statusMessage = String(localized: "Detecting text in image…")
        defer { isWorking = false }
        do {
            let regions = try await ScreenshotTextDetector.detect(in: image, crop: crop)
            detectedRegions = regions
            if regions.isEmpty {
                statusMessage = String(localized: "No text was recognized.")
            } else {
                let sampleText = regions.map(\.text).joined(separator: " ")
                targetLanguage = ImageTranslationDirection.suggestedTarget(for: sampleText)
                statusMessage = nil
            }
        } catch {
            statusMessage = error.localizedDescription
        }
    }

    private func beginTranslation() {
        guard !detectedRegions.isEmpty else {
            statusMessage = String(localized: "No text was recognized.")
            return
        }
        let sampleText = detectedRegions.map(\.text).joined(separator: " ")
        let src = TranslationLanguage.auto.resolvedSource(for: sampleText)
        let dst = targetLanguage.targetLocale
        isWorking = true
        statusMessage = String(localized: "Translating…")
        if configuration?.source == src, configuration?.target == dst {
            configuration?.invalidate()
        } else {
            configuration = TranslationSession.Configuration(source: src, target: dst)
        }
    }

    @MainActor private func runBatchTranslation(session: TranslationSession) async {
        defer { isWorking = false }
        guard !detectedRegions.isEmpty else { return }
        let sampleText = detectedRegions.map(\.text).joined(separator: " ")
        let src = TranslationLanguage.auto.resolvedSource(for: sampleText)
        let dst = targetLanguage.targetLocale
        let availability = await LanguageAvailability().status(from: src, to: dst)
        guard availability != .unsupported else {
            statusMessage = String(localized: "This translation direction is unavailable on this Mac.")
            return
        }
        do {
            if availability == .supported {
                statusMessage = String(localized: "Preparing translation languages…")
                try await session.prepareTranslation()
            }
            statusMessage = String(localized: "Translating…")
            let requests = detectedRegions.enumerated().map { idx, region in
                TranslationSession.Request(sourceText: region.text, clientIdentifier: String(idx))
            }
            let responses = try await session.translations(from: requests)
            let translated = responses.map(\.targetText)
            let patches = ScreenshotOverlayTranslator.buildReplacementPatches(
                from: detectedRegions,
                translatedTexts: translated,
                imageBounds: CGRect(x: 0, y: 0, width: image.width, height: image.height)
            )
            if patches.isEmpty {
                statusMessage = String(localized: "No text changes were produced.")
            } else {
                onApply(patches)
            }
        } catch {
            statusMessage = error.localizedDescription
        }
    }
}
