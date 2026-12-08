import AppKit
import CoreGraphics
import ImageIO
import UniformTypeIdentifiers

enum ColorCopyFormat: Int, CaseIterable {
    case hex, rgb, hsv, hsl

    var label: String {
        switch self {
        case .hex: return "HEX"
        case .rgb: return "RGB"
        case .hsv: return "HSV"
        case .hsl: return "HSL"
        }
    }

    var next: ColorCopyFormat {
        ColorCopyFormat(rawValue: (rawValue + 1) % Self.allCases.count) ?? .hex
    }
}

struct PixelColor: Equatable, Hashable, Sendable {
    let red: UInt8
    let green: UInt8
    let blue: UInt8
    let alpha: UInt8

    init(red: UInt8, green: UInt8, blue: UInt8, alpha: UInt8 = 255) {
        self.red = red
        self.green = green
        self.blue = blue
        self.alpha = alpha
    }

    var nsColor: NSColor {
        NSColor(srgbRed: CGFloat(red) / 255, green: CGFloat(green) / 255,
                blue: CGFloat(blue) / 255, alpha: CGFloat(alpha) / 255)
    }

    var cgColor: CGColor { nsColor.cgColor }

    var hexString: String {
        if alpha < 255 {
            return String(format: "#%02X%02X%02X%02X", red, green, blue, alpha)
        }
        return String(format: "#%02X%02X%02X", red, green, blue)
    }

    var rgbString: String {
        if alpha < 255 {
            let a = String(format: "%.2f", Double(alpha) / 255.0)
            return "rgba(\(red), \(green), \(blue), \(a))"
        }
        return "rgb(\(red), \(green), \(blue))"
    }

    var hsvComponents: (h: Int, s: Int, v: Int) {
        let r = Double(red) / 255.0, g = Double(green) / 255.0, b = Double(blue) / 255.0
        let maxC = max(r, max(g, b)), minC = min(r, min(g, b))
        let delta = maxC - minC
        var h = 0.0
        if delta > 0 {
            if maxC == r { h = 60 * (((g - b) / delta).truncatingRemainder(dividingBy: 6)) }
            else if maxC == g { h = 60 * (((b - r) / delta) + 2) }
            else { h = 60 * (((r - g) / delta) + 4) }
            if h < 0 { h += 360 }
        }
        let s = maxC == 0 ? 0 : (delta / maxC) * 100
        let v = maxC * 100
        return (Int(h.rounded()) % 360, Int(s.rounded()), Int(v.rounded()))
    }

    var hsvString: String {
        let c = hsvComponents
        return "hsv(\(c.h)°, \(c.s)%, \(c.v)%)"
    }

    var hslComponents: (h: Int, s: Int, l: Int) {
        let r = Double(red) / 255.0, g = Double(green) / 255.0, b = Double(blue) / 255.0
        let maxC = max(r, max(g, b)), minC = min(r, min(g, b))
        let delta = maxC - minC
        let l = (maxC + minC) / 2
        let s = delta == 0 ? 0 : delta / (1 - abs(2 * l - 1))
        let h = hsvComponents.h
        return (h, Int((s * 100).rounded()), Int((l * 100).rounded()))
    }

    var hslString: String {
        let c = hslComponents
        return "hsl(\(c.h)°, \(c.s)%, \(c.l)%)"
    }

    func formatted(as format: ColorCopyFormat) -> String {
        switch format {
        case .hex: return hexString
        case .rgb: return rgbString
        case .hsv: return hsvString
        case .hsl: return hslString
        }
    }

    var isLight: Bool {
        (0.299 * Double(red) + 0.587 * Double(green) + 0.114 * Double(blue)) > 160
    }

    static func sample(from image: CGImage, x: Int, y: Int) -> PixelColor? {
        guard x >= 0, y >= 0, x < image.width, y < image.height else { return nil }
        guard let crop = image.cropping(to: CGRect(x: x, y: y, width: 1, height: 1)) else { return nil }
        var pixel: [UInt8] = [0, 0, 0, 255]
        guard let context = CGContext(
            data: &pixel, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4,
            space: CGColorSpace(name: CGColorSpace.sRGB)!,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else { return nil }
        context.draw(crop, in: CGRect(x: 0, y: 0, width: 1, height: 1))
        let alpha = pixel[3]
        if alpha > 0 && alpha < 255 {
            let scale = 255.0 / Double(alpha)
            return PixelColor(
                red: UInt8(min(255, Int((Double(pixel[0]) * scale).rounded()))),
                green: UInt8(min(255, Int((Double(pixel[1]) * scale).rounded()))),
                blue: UInt8(min(255, Int((Double(pixel[2]) * scale).rounded()))),
                alpha: alpha
            )
        }
        return PixelColor(red: pixel[0], green: pixel[1], blue: pixel[2], alpha: alpha)
    }

    static func parse(_ input: String) -> PixelColor? {
        let text = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, text.count <= 64 else { return nil }

        // Hex: #RGB, #RGBA, #RRGGBB, #RRGGBBAA
        if text.hasPrefix("#") {
            let hex = String(text.dropFirst())
            guard hex.allSatisfy({ $0.isHexDigit }) else { return nil }
            switch hex.count {
            case 3, 4:
                let chars = Array(hex)
                guard let r = UInt8(String([chars[0], chars[0]]), radix: 16),
                      let g = UInt8(String([chars[1], chars[1]]), radix: 16),
                      let b = UInt8(String([chars[2], chars[2]]), radix: 16) else { return nil }
                let a = hex.count == 4 ? (UInt8(String([chars[3], chars[3]]), radix: 16) ?? 255) : 255
                return PixelColor(red: r, green: g, blue: b, alpha: a)
            case 6, 8:
                let chars = Array(hex)
                guard let r = UInt8(String(chars[0...1]), radix: 16),
                      let g = UInt8(String(chars[2...3]), radix: 16),
                      let b = UInt8(String(chars[4...5]), radix: 16) else { return nil }
                let a = hex.count == 8 ? (UInt8(String(chars[6...7]), radix: 16) ?? 255) : 255
                return PixelColor(red: r, green: g, blue: b, alpha: a)
            default:
                return nil
            }
        }

        // rgb(r, g, b) / rgba(r, g, b, a)
        let lower = text.lowercased()
        if (lower.hasPrefix("rgb(") || lower.hasPrefix("rgba(")), lower.hasSuffix(")") {
            let inner = lower.drop(while: { $0 != "(" }).dropFirst().dropLast()
            let parts = inner.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }
            guard parts.count == 3 || parts.count == 4,
                  let r = Int(parts[0]), let g = Int(parts[1]), let b = Int(parts[2]),
                  (0...255).contains(r), (0...255).contains(g), (0...255).contains(b) else { return nil }
            var a = 255
            if parts.count == 4 {
                guard let alphaFloat = Double(parts[3]), (0.0...1.0).contains(alphaFloat) else { return nil }
                a = Int((alphaFloat * 255).rounded())
            }
            return PixelColor(red: UInt8(r), green: UInt8(g), blue: UInt8(b), alpha: UInt8(a))
        }

        // Plain "R, G, B"
        let commaParts = text.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }
        if commaParts.count == 3,
           let r = Int(commaParts[0]), let g = Int(commaParts[1]), let b = Int(commaParts[2]),
           (0...255).contains(r), (0...255).contains(g), (0...255).contains(b) {
            return PixelColor(red: UInt8(r), green: UInt8(g), blue: UInt8(b))
        }

        return nil
    }
}

enum ClipboardPinContent {
    case image(CGImage)
    case colorCard(PixelColor, CGImage)
    case richTextCard(CGImage)
    case plainTextCard(String, CGImage)

    var image: CGImage {
        switch self {
        case .image(let img), .colorCard(_, let img), .richTextCard(let img), .plainTextCard(_, let img):
            return img
        }
    }
}

enum ScreenshotPasteboard {
    @MainActor static func readPinContent(from pasteboard: NSPasteboard = .general) -> ClipboardPinContent? {
        // 1. Direct bitmap image types
        let imageTypes: [NSPasteboard.PasteboardType] = [
            .png, .tiff, .init(UTType.jpeg.identifier), .init(UTType.heic.identifier)
        ]
        if let data = imageTypes.lazy.compactMap({ pasteboard.data(forType: $0) }).first,
           let image = decodeImage(from: data) {
            return .image(image)
        }

        // 2. Local image file URL
        if let files = pasteboard.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL],
           let imageURL = files.first(where: { UTType(filenameExtension: $0.pathExtension)?.conforms(to: .image) == true }),
           let data = try? Data(contentsOf: imageURL),
           let image = decodeImage(from: data) {
            return .image(image)
        }

        // 3. Color value string -> Color swatch card
        if let plain = pasteboard.string(forType: .string)?.trimmingCharacters(in: .whitespacesAndNewlines),
           let color = PixelColor.parse(plain),
           let card = renderColorCard(color) {
            return .colorCard(color, card)
        }

        // 4. HTML or RTF rich text -> rendered card
        if let html = pasteboard.data(forType: .html),
           let attributed = try? NSAttributedString(
               data: html,
               options: [.documentType: NSAttributedString.DocumentType.html,
                         .characterEncoding: String.Encoding.utf8.rawValue],
               documentAttributes: nil
           ),
           !attributed.string.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
           let card = renderAttributedCard(attributed) {
            return .richTextCard(card)
        }

        if let rtf = pasteboard.data(forType: .rtf),
           let attributed = try? NSAttributedString(
               data: rtf,
               options: [.documentType: NSAttributedString.DocumentType.rtf],
               documentAttributes: nil
           ),
           !attributed.string.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
           let card = renderAttributedCard(attributed) {
            return .richTextCard(card)
        }

        // 5. Plain text -> rendered text card
        if let text = pasteboard.string(forType: .string),
           !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
           let card = renderPlainTextCard(text) {
            return .plainTextCard(text, card)
        }

        return nil
    }

    static func decodeImage(from data: Data) -> CGImage? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
        return CGImageSourceCreateImageAtIndex(source, 0, nil)
    }

    static func renderColorCard(_ color: PixelColor, scale: CGFloat = 2) -> CGImage? {
        let size = CGSize(width: 260, height: 146)
        return renderBitmap(size: size, scale: scale) { context in
            let bounds = CGRect(origin: .zero, size: size)
            context.setFillColor(NSColor.windowBackgroundColor.cgColor)
            context.fill(bounds)

            // Swatch header
            let swatch = CGRect(x: 0, y: size.height - 64, width: size.width, height: 64)
            context.setFillColor(color.cgColor)
            context.fill(swatch)

            let titleColor: NSColor = color.isLight ? .black : .white
            let hexAttrs: [NSAttributedString.Key: Any] = [
                .font: NSFont.monospacedSystemFont(ofSize: 20, weight: .bold),
                .foregroundColor: titleColor
            ]
            NSString(string: color.hexString).draw(at: NSPoint(x: 14, y: size.height - 44), withAttributes: hexAttrs)

            // Details rows
            let rowAttrs: [NSAttributedString.Key: Any] = [
                .font: NSFont.monospacedSystemFont(ofSize: 12, weight: .medium),
                .foregroundColor: NSColor.labelColor
            ]
            let rows = [color.rgbString, color.hsvString, color.hslString]
            for (index, line) in rows.enumerated() {
                let y = CGFloat(size.height - 88 - CGFloat(index) * 20)
                NSString(string: line).draw(at: NSPoint(x: 14, y: y), withAttributes: rowAttrs)
            }
        }
    }

    static func renderPlainTextCard(_ text: String, scale: CGFloat = 2) -> CGImage? {
        let trimmed = text.count > 4000 ? String(text.prefix(4000)) + "…" : text
        let paragraph = NSMutableParagraphStyle()
        paragraph.lineSpacing = 4
        let attributes: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: 14, weight: .regular),
            .foregroundColor: NSColor.labelColor,
            .paragraphStyle: paragraph
        ]
        return renderAttributedCard(NSAttributedString(string: trimmed, attributes: attributes), scale: scale)
    }

    static func renderAttributedCard(_ attributed: NSAttributedString, scale: CGFloat = 2) -> CGImage? {
        let padding: CGFloat = 18
        let maxWidth: CGFloat = 560
        let maxHeight: CGFloat = 720
        let measured = attributed.boundingRect(
            with: NSSize(width: maxWidth - padding * 2, height: maxHeight - padding * 2),
            options: [.usesLineFragmentOrigin, .usesFontLeading]
        )
        let width = max(140, min(maxWidth, ceil(measured.width) + padding * 2))
        let height = max(56, min(maxHeight, ceil(measured.height) + padding * 2))
        let size = CGSize(width: width, height: height)

        return renderBitmap(size: size, scale: scale, flipped: true) { _ in
            NSColor.windowBackgroundColor.setFill()
            NSBezierPath(rect: CGRect(origin: .zero, size: size)).fill()
            let drawRect = CGRect(x: padding, y: padding, width: width - padding * 2, height: height - padding * 2)
            attributed.draw(with: drawRect, options: [.usesLineFragmentOrigin, .usesFontLeading])
        }
    }

    private static func renderBitmap(size: CGSize, scale: CGFloat, flipped: Bool = false,
                                     draw: (CGContext) -> Void) -> CGImage? {
        let width = max(1, Int((size.width * scale).rounded()))
        let height = max(1, Int((size.height * scale).rounded()))
        guard let context = CGContext(
            data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpace(name: CGColorSpace.sRGB)!,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else { return nil }
        context.scaleBy(x: scale, y: scale)
        if flipped {
            context.translateBy(x: 0, y: size.height)
            context.scaleBy(x: 1, y: -1)
        }
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(cgContext: context, flipped: flipped)
        draw(context)
        NSGraphicsContext.restoreGraphicsState()
        return context.makeImage()
    }
}
