import AppKit
import CoreGraphics
import CoreText
import ImageIO
import XCTest
@testable import PulseDeck

final class ScreenshotTextReplacementTests: XCTestCase {
    func testDetectsTextRegionsAndSamplesSolidBackgroundAndForegroundColors() async throws {
        // Two-band image: top half light gray with dark red text, bottom half dark navy with white text
        let image = try twoBandTextFixture()
        let regions = try await ScreenshotTextDetector.detect(in: image)
        XCTAssertGreaterThanOrEqual(regions.count, 2, "Expected 2 detected text lines, got: \(regions.map(\.text))")

        let topRegion = try XCTUnwrap(regions.first { $0.text.contains("Order") })
        let bottomRegion = try XCTUnwrap(regions.first { $0.text.contains("Status") })

        // Top band background ~ rgb(235, 238, 242), foreground ~ dark red (200, 30, 30)
        let topBg = topRegion.appearance.background.primaryColor
        XCTAssertGreaterThan(topBg.red, 215)
        XCTAssertGreaterThan(topBg.green, 215)
        XCTAssertGreaterThan(topBg.blue, 215)
        XCTAssertGreaterThan(topRegion.appearance.foreground.red, 140)
        XCTAssertLessThan(topRegion.appearance.foreground.blue, 80)

        // Bottom band background ~ dark navy (20, 32, 56), foreground ~ white (250, 250, 250)
        let bottomBg = bottomRegion.appearance.background.primaryColor
        XCTAssertLessThan(bottomBg.red, 45)
        XCTAssertLessThan(bottomBg.green, 55)
        XCTAssertLessThan(bottomBg.blue, 80)
        XCTAssertGreaterThan(bottomRegion.appearance.foreground.red, 200)
        XCTAssertGreaterThan(bottomRegion.appearance.foreground.green, 200)
        XCTAssertGreaterThan(bottomRegion.appearance.foreground.blue, 200)
    }

    func testDetectsVerticalGradientBackground() throws {
        let width = 420, height = 160
        let space = CGColorSpace(name: CGColorSpace.sRGB)!
        let ctx = try XCTUnwrap(CGContext(
            data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
            space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        let colors = [
            CGColor(srgbRed: 0.10, green: 0.25, blue: 0.70, alpha: 1),
            CGColor(srgbRed: 0.10, green: 0.75, blue: 0.85, alpha: 1)
        ] as CFArray
        let gradient = try XCTUnwrap(CGGradient(colorsSpace: space, colors: colors, locations: [0, 1]))
        ctx.drawLinearGradient(gradient, start: CGPoint(x: 0, y: 0), end: CGPoint(x: 0, y: height), options: [])
        drawLine("Gradient Banner", at: CGPoint(x: 40, y: 62), size: 36, color: CGColor(gray: 1, alpha: 1), in: ctx)
        let image = try XCTUnwrap(ctx.makeImage())

        let appearance = ScreenshotTextDetector.analyzeAppearance(in: image, rect: CGRect(x: 36, y: 54, width: 320, height: 48))
        guard case let .verticalGradient(top, bottom) = appearance.background else {
            return XCTFail("Expected verticalGradient background, got \(appearance.background)")
        }
        // Top of CG image has much higher green than bottom
        XCTAssertGreaterThan(Int(top.green) - Int(bottom.green), 20)
        XCTAssertGreaterThan(appearance.foreground.red, 200)
    }

    func testReplacingTextErasesOldTextRendersNewTextAndPassesOCR() async throws {
        let image = try twoBandTextFixture()
        let regions = try await ScreenshotTextDetector.detect(in: image)
        let target = try XCTUnwrap(regions.first { $0.text.contains("Order") })

        var doc = ScreenshotMarkup(image: image)
        let patch = target.makePatch(newText: "Invoice 7777", in: doc.imageBounds)
        doc.add(.replaceText(patch))
        let flattened = try XCTUnwrap(doc.committed()?.flattened())

        let ocr = try await ImageTextRecognition.recognize(.bitmap(flattened))
        XCTAssertTrue(ocr.text.contains("Invoice"), "Expected new text 'Invoice' in OCR output: \(ocr.text)")
        XCTAssertTrue(ocr.text.contains("7777"), "Expected '7777' in OCR output: \(ocr.text)")
        XCTAssertFalse(ocr.text.contains("Order"), "Old text 'Order' must be erased, got: \(ocr.text)")
        XCTAssertFalse(ocr.text.contains("9999"), "Old digits '9999' must be erased, got: \(ocr.text)")
        // Untouched second line must remain intact
        XCTAssertTrue(ocr.text.contains("Status"), "Untouched second line must survive: \(ocr.text)")
    }

    func testShorterReplacementLeavesNoTrailingOldGlyphPixels() throws {
        let width = 640, height = 140
        let bg = CGColor(srgbRed: 0.96, green: 0.96, blue: 0.96, alpha: 1)
        let ctx = try XCTUnwrap(CGContext(
            data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpace(name: CGColorSpace.sRGB)!,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        ctx.setFillColor(bg)
        ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))
        drawLine("ABCDEFGHIJKLMNOP", at: CGPoint(x: 40, y: 50), size: 42, color: CGColor(gray: 0, alpha: 1), in: ctx)
        let image = try XCTUnwrap(ctx.makeImage())

        let originalRect = CGRect(x: 38, y: 44, width: 470, height: 50)
        let appearance = ScreenshotTextDetector.analyzeAppearance(in: image, rect: originalRect)
        let region = DetectedTextRegion(text: "ABCDEFGHIJKLMNOP", rect: originalRect, appearance: appearance)

        var doc = ScreenshotMarkup(image: image)
        doc.add(.replaceText(region.makePatch(newText: "OK", in: doc.imageBounds)))
        let output = try XCTUnwrap(doc.flattened())

        // Right half of the original text area (x: 300..490, y: 48..88 in top-left coords) must be clean background, zero dark ink
        var darkPixels = 0
        for y in 48..<92 {
            for x in 300..<490 {
                if let px = PixelColor.sample(from: output, x: x, y: y), px.red < 180 {
                    darkPixels += 1
                }
            }
        }
        XCTAssertEqual(darkPixels, 0, "Old trailing characters should be completely erased")
    }

    func testBatchInPlaceTranslationOverlayAndUndoRedo() async throws {
        let image = try twoBandTextFixture()
        let regions = try await ScreenshotTextDetector.detect(in: image)
        XCTAssertGreaterThanOrEqual(regions.count, 2)

        let translations = regions.map { region in
            region.text.contains("Order") ? "订单 9999" : "状态：已批准"
        }
        let patches = ScreenshotOverlayTranslator.buildReplacementPatches(
            from: regions,
            translatedTexts: translations,
            imageBounds: CGRect(x: 0, y: 0, width: image.width, height: image.height)
        )
        XCTAssertEqual(patches.count, regions.count)

        var doc = ScreenshotMarkup(image: image)
        doc.addReplacementPatches(patches)
        XCTAssertEqual(doc.marks.count, regions.count)

        let flattened = try XCTUnwrap(doc.flattened())
        let ocr = try await ImageTextRecognition.recognize(.bitmap(flattened))
        XCTAssertTrue(ocr.text.contains("订单"), ocr.text)
        XCTAssertTrue(ocr.text.contains("状态"), ocr.text)

        // Single undo reverts entire batch translation
        doc.undo()
        XCTAssertTrue(doc.marks.isEmpty)
        doc.redo()
        XCTAssertEqual(doc.marks.count, regions.count)
    }

    @MainActor func testInteractiveCanvasClickOnDetectedRegionOpensInlineEditorAndCommits() async throws {
        _ = NSApplication.shared
        let image = try twoBandTextFixture()
        let regions = try await ScreenshotTextDetector.detect(in: image)
        let target = try XCTUnwrap(regions.first { $0.text.contains("Order") })

        let frame = CGRect(x: 0, y: 0, width: CGFloat(image.width), height: CGFloat(image.height))
        let canvas = ScreenshotMarkupView(markup: ScreenshotMarkup(image: image), frame: frame)
        let window = NSWindow(contentRect: frame, styleMask: [.borderless], backing: .buffered, defer: true)
        window.contentView = canvas
        canvas.tool = .replaceText
        canvas.setDetectedTextRegions(regions)

        let clickPoint = CGPoint(x: target.rect.midX, y: target.rect.midY)
        let down = try XCTUnwrap(NSEvent.mouseEvent(
            with: .leftMouseDown, location: canvas.convert(clickPoint, to: nil),
            modifierFlags: [], timestamp: 0, windowNumber: window.windowNumber,
            context: nil, eventNumber: 0, clickCount: 1, pressure: 1
        ))
        canvas.mouseDown(with: down)
        XCTAssertTrue(canvas.isEditingText)

        let input = try XCTUnwrap(canvas.subviews.compactMap { $0 as? ScreenshotTextInput }.first)
        XCTAssertNotNil(input.originalPatch)
        XCTAssertEqual(input.textView.string, target.text)

        input.textView.setSelectedRange(NSRange(location: 0, length: (input.textView.string as NSString).length))
        input.textView.insertText("Demo 1234", replacementRange: input.textView.selectedRange())
        canvas.finishTextInput()

        XCTAssertFalse(canvas.isEditingText)
        guard case let .replaceText(saved)? = canvas.markup.marks.first else {
            return XCTFail("Expected committed .replaceText mark")
        }
        XCTAssertEqual(saved.annotation.text, "Demo 1234")
        XCTAssertTrue(saved.originalRect.insetBy(dx: -0.5, dy: -0.5).contains(target.rect))

        // Clicking again in replaceText tool reopens the existing replacement patch
        canvas.mouseDown(with: down)
        XCTAssertTrue(canvas.isEditingText)
        let reopened = try XCTUnwrap(canvas.subviews.compactMap { $0 as? ScreenshotTextInput }.first)
        XCTAssertEqual(reopened.textView.string, "Demo 1234")
        XCTAssertEqual(reopened.markIndex, 0)
    }

    @MainActor func testInPlaceEditorAndRenderedTextDoNotShiftDownwardOnRetinaScale() async throws {
        _ = NSApplication.shared
        // Small Retina-scale text (24px tall in pixels, displayed at 0.5x = 12pt tall on screen)
        let width = 640, height = 200
        let ctx = try XCTUnwrap(CGContext(
            data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpace(name: CGColorSpace.sRGB)!,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        ctx.setFillColor(CGColor(gray: 1, alpha: 1))
        ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))
        drawLine("Retina Label 123", at: CGPoint(x: 80, y: 88), size: 28, color: CGColor(gray: 0, alpha: 1), in: ctx)
        let image = try XCTUnwrap(ctx.makeImage())

        let regions = try await ScreenshotTextDetector.detect(in: image)
        let target = try XCTUnwrap(regions.first { $0.text.contains("Retina") })

        // Render canvas at 0.5x (Retina display scale!)
        let displayFrame = CGRect(x: 0, y: 0, width: CGFloat(width) * 0.5, height: CGFloat(height) * 0.5)
        let canvas = ScreenshotMarkupView(markup: ScreenshotMarkup(image: image), frame: displayFrame)
        let window = NSWindow(contentRect: displayFrame, styleMask: [.borderless], backing: .buffered, defer: true)
        window.contentView = canvas
        canvas.tool = .replaceText
        canvas.setDetectedTextRegions(regions)

        let clickViewPoint = CGPoint(x: target.rect.midX * 0.5, y: target.rect.midY * 0.5)
        let down = try XCTUnwrap(NSEvent.mouseEvent(
            with: .leftMouseDown, location: canvas.convert(clickViewPoint, to: nil),
            modifierFlags: [], timestamp: 0, windowNumber: window.windowNumber,
            context: nil, eventNumber: 0, clickCount: 1, pressure: 1
        ))
        canvas.mouseDown(with: down)

        let input = try XCTUnwrap(canvas.subviews.compactMap { $0 as? ScreenshotTextInput }.first)
        // Editor box vertical center must align closely with detected text box vertical center (no downward jump!)
        let expectedMidY = target.rect.midY * 0.5
        XCTAssertEqual(input.frame.midY, expectedMidY, accuracy: 3.5,
                       "Inline text editor should not shift downward: frame=\(input.frame), expectedMidY=\(expectedMidY)")

        // Confirm without changing text and verify rendered ink vertical center matches original ink within 2.5px
        canvas.finishTextInput()
        let flattened = try XCTUnwrap(canvas.markup.flattened())
        let origCenterY = try inkCenterY(in: image)
        let newCenterY = try inkCenterY(in: flattened)
        XCTAssertEqual(newCenterY, origCenterY, accuracy: 2.0,
                       "Rendered replacement ink should stay aligned vertically: orig=\(origCenterY), new=\(newCenterY)")
    }

    func testRecoversTrueFontSizeAndExactPositionForMacOSDarkDialogText() async throws {
        // Reproduce a 13pt SF Pro white-on-dark-gray macOS alert line (like the user's macFUSE dialog)
        let width = 660, height = 120
        let ctx = try XCTUnwrap(CGContext(
            data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpace(name: CGColorSpace.sRGB)!,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        ctx.setFillColor(CGColor(srgbRed: 0.11, green: 0.11, blue: 0.12, alpha: 1))
        ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))

        let trueFont = NSFont.systemFont(ofSize: 13, weight: .regular)
        let text = "The system extension required for mounting volumes could not"
        let line = CTLineCreateWithAttributedString(NSAttributedString(string: text, attributes: [
            NSAttributedString.Key(kCTFontAttributeName as String): trueFont as CTFont,
            NSAttributedString.Key(kCTForegroundColorAttributeName as String): CGColor(gray: 0.92, alpha: 1)
        ]))
        ctx.textMatrix = .identity
        ctx.textPosition = CGPoint(x: 80, y: 54)
        CTLineDraw(line, ctx)
        let image = try XCTUnwrap(ctx.makeImage())

        let regions = try await ScreenshotTextDetector.detect(in: image)
        let target = try XCTUnwrap(regions.first { $0.text.contains("system extension") })

        // True font size is 13pt: recovered size must be within ±1.0pt (never shrunk to 10-11pt!)
        XCTAssertEqual(target.appearance.estimatedFontSize, 13.0, accuracy: 1.0,
                       "Expected ~13pt font size, got \(target.appearance.estimatedFontSize)")

        var doc = ScreenshotMarkup(image: image)
        doc.add(.replaceText(target.makePatch(newText: text, in: doc.imageBounds)))
        let flattened = try XCTUnwrap(doc.flattened())

        let origBox = try brightInkBox(in: image)
        let newBox = try brightInkBox(in: flattened)
        XCTAssertEqual(newBox.midY, origBox.midY, accuracy: 1.5,
                       "Vertical center must stay aligned: orig=\(origBox), new=\(newBox)")
        XCTAssertEqual(newBox.minX, origBox.minX, accuracy: 2.5,
                       "Horizontal start must stay aligned: orig=\(origBox), new=\(newBox)")
        XCTAssertEqual(newBox.height, origBox.height, accuracy: 1.5,
                       "Glyph height must stay matched: orig=\(origBox), new=\(newBox)")
    }

    func testMonospaceTerminalTextDoesNotInflateFontSizeOrClipNextLine() async throws {
        // Two tightly spaced 15pt monospace lines on black background (like a terminal screenshot)
        let width = 760, height = 100
        let ctx = try XCTUnwrap(CGContext(
            data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpace(name: CGColorSpace.sRGB)!,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        ctx.setFillColor(CGColor(gray: 0, alpha: 1))
        ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))

        let mono = NSFont.monospacedSystemFont(ofSize: 15, weight: .regular)
        let line1 = "Vision 13pt rect.height * 0.80 = 11px"
        let line2 = "Second tight terminal line below"
        for (text, y) in [(line1, 56.0), (line2, 34.0)] {
            let ct = CTLineCreateWithAttributedString(NSAttributedString(string: text, attributes: [
                NSAttributedString.Key(kCTFontAttributeName as String): mono as CTFont,
                NSAttributedString.Key(kCTForegroundColorAttributeName as String): CGColor(gray: 0.92, alpha: 1)
            ]))
            ctx.textMatrix = .identity
            ctx.textPosition = CGPoint(x: 40, y: y)
            CTLineDraw(ct, ctx)
        }
        let image = try XCTUnwrap(ctx.makeImage())

        let regions = try await ScreenshotTextDetector.detect(in: image)
        let first = try XCTUnwrap(regions.first { $0.text.contains("Vision") })
        // Must NOT inflate to 19-20pt because monospace is wider than SF Pro!
        XCTAssertEqual(first.appearance.estimatedFontSize, 15.0, accuracy: 1.5,
                       "Monospace font size must stay near 15pt, got \(first.appearance.estimatedFontSize)")

        var doc = ScreenshotMarkup(image: image)
        let patch = first.makePatch(newText: "Vision 13pt updated value", in: doc.imageBounds)
        doc.add(.replaceText(patch))
        let flattened = try XCTUnwrap(doc.flattened())

        // The second line below must remain intact and fully recognizable!
        let ocr = try await ImageTextRecognition.recognize(.bitmap(flattened))
        XCTAssertTrue(ocr.text.contains("Second tight terminal line below"),
                      "Adjacent tight terminal line must not be clipped: \(ocr.text)")
    }

    func testRegularChineseTextIsNotMisclassifiedAsBold() async throws {
        let width = 560, height = 180
        let ctx = try XCTUnwrap(CGContext(
            data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpace(name: CGColorSpace.sRGB)!,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        ctx.setFillColor(CGColor(gray: 1, alpha: 1))
        ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))

        let boldFont = NSFont.systemFont(ofSize: 22, weight: .bold)
        let regularFont = NSFont.systemFont(ofSize: 16, weight: .regular)
        for (text, font, y) in [
            ("先判断：你是哪类人", boldFont, 118.0),
            ("直接看终极方案与全流程检查", regularFont, 48.0)
        ] {
            let ct = CTLineCreateWithAttributedString(NSAttributedString(string: text, attributes: [
                NSAttributedString.Key(kCTFontAttributeName as String): font as CTFont,
                NSAttributedString.Key(kCTForegroundColorAttributeName as String): CGColor(gray: 0.1, alpha: 1)
            ]))
            ctx.textMatrix = .identity
            ctx.textPosition = CGPoint(x: 40, y: y)
            CTLineDraw(ct, ctx)
        }
        let image = try XCTUnwrap(ctx.makeImage())
        let regions = try await ScreenshotTextDetector.detect(in: image)
        let heading = try XCTUnwrap(regions.first { $0.text.contains("先判断") })
        let body = try XCTUnwrap(regions.first { $0.text.contains("直接看") })

        XCTAssertTrue(heading.appearance.estimatedBold, "Bold Chinese heading should be detected as bold")
        XCTAssertFalse(body.appearance.estimatedBold, "Regular Chinese body text must NOT be misclassified as bold")
    }

    func testStrayNoiseAndLinkUnderlineDoNotInflateFontSize() throws {
        // Reproduce a 15pt dark terminal line with a solid blue link underline and 1px stray border pixels
        let width = 620, height = 80
        let ctx = try XCTUnwrap(CGContext(
            data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpace(name: CGColorSpace.sRGB)!,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        ctx.setFillColor(CGColor(gray: 0, alpha: 1))
        ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))

        let text = "原因与修复 (PulseDeck/Sources/Test.swift)"
        let trueFont = NSFont.systemFont(ofSize: 15, weight: .regular)
        let line = CTLineCreateWithAttributedString(NSAttributedString(string: text, attributes: [
            NSAttributedString.Key(kCTFontAttributeName as String): trueFont as CTFont,
            NSAttributedString.Key(kCTForegroundColorAttributeName as String): CGColor(gray: 0.92, alpha: 1)
        ]))
        ctx.textMatrix = .identity
        ctx.textPosition = CGPoint(x: 36, y: 34)
        CTLineDraw(line, ctx)

        // Solid link underline directly under the text + 1px stray noise above and below inside the box
        ctx.setFillColor(CGColor(srgbRed: 0.35, green: 0.65, blue: 1.0, alpha: 1))
        ctx.fill(CGRect(x: 110, y: 29, width: 260, height: 1))
        ctx.setFillColor(CGColor(gray: 0.92, alpha: 1))
        for y in [25, 26, 27, 28, 50, 51, 52] {
            ctx.fill(CGRect(x: 40, y: y, width: 1, height: 1))
        }
        let image = try XCTUnwrap(ctx.makeImage())

        let noisyBox = CGRect(x: 32, y: 24, width: 360, height: 30)
        let appearance = ScreenshotTextDetector.analyzeAppearance(in: image, rect: noisyBox, text: text)

        XCTAssertEqual(appearance.estimatedFontSize, 15.0, accuracy: 1.0,
                       "Stray 1px noise and link underline must not inflate 15pt text, got \(appearance.estimatedFontSize)")
        XCTAssertFalse(appearance.estimatedBold, "Regular 15pt text should stay regular")
        XCTAssertLessThanOrEqual(appearance.inkRect.height, 18.0,
                                 "Clean ink band should exclude underline and stray edge pixels, got \(appearance.inkRect)")
    }

    func testRecoversLetterSpacingAndIgnoresAdjacentLineSliver() throws {
        // Reproduce a wide-tracked 15.5pt terminal CJK line (+2.6pt kern) with a 4px sliver of the next line below
        let width = 620, height = 90
        let ctx = try XCTUnwrap(CGContext(
            data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpace(name: CGColorSpace.sRGB)!,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        ctx.setFillColor(CGColor(gray: 0, alpha: 1))
        ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))

        let text = "间距无关的连续笔画厚度字重判断"
        let trueFont = NSFont.systemFont(ofSize: 15.5, weight: .bold)
        let line = CTLineCreateWithAttributedString(NSAttributedString(string: text, attributes: [
            NSAttributedString.Key(kCTFontAttributeName as String): trueFont as CTFont,
            NSAttributedString.Key(kCTForegroundColorAttributeName as String): CGColor(gray: 0.94, alpha: 1),
            NSAttributedString.Key(kCTKernAttributeName as String): CGFloat(2.6)
        ]))
        ctx.textMatrix = .identity
        ctx.textPosition = CGPoint(x: 36, y: 46)
        CTLineDraw(line, ctx)

        // Draw a tight next line below so its top 4px bleed into the bottom of Vision's bounding box
        let nextLine = CTLineCreateWithAttributedString(NSAttributedString(string: "紧邻的下一行文字干扰测试内容", attributes: [
            NSAttributedString.Key(kCTFontAttributeName as String): trueFont as CTFont,
            NSAttributedString.Key(kCTForegroundColorAttributeName as String): CGColor(gray: 0.94, alpha: 1),
            NSAttributedString.Key(kCTKernAttributeName as String): CGFloat(2.6)
        ]))
        ctx.textPosition = CGPoint(x: 36, y: 26)
        CTLineDraw(nextLine, ctx)

        let image = try XCTUnwrap(ctx.makeImage())
        // Bounding box intentionally overlaps 4px into the top of the second line (y=36..62)
        let overlappingBox = CGRect(x: 32, y: 36, width: 300, height: 26)
        let appearance = ScreenshotTextDetector.analyzeAppearance(in: image, rect: overlappingBox, text: text)

        XCTAssertEqual(appearance.estimatedFontSize, 15.5, accuracy: 1.0,
                       "Must isolate main text band instead of adjacent-line sliver, got \(appearance.estimatedFontSize)")
        XCTAssertEqual(appearance.estimatedKern, 2.6, accuracy: 0.6,
                       "Must preserve wide terminal letter spacing, got kern=\(appearance.estimatedKern)")

        // Verify replacement renders at virtually identical horizontal width (no narrowing!)
        let region = DetectedTextRegion(text: text, rect: overlappingBox, appearance: appearance)
        let doc = ScreenshotMarkup(image: image)
        let patch = region.makePatch(newText: text, in: doc.imageBounds)
        XCTAssertEqual(patch.annotation.style.kern, appearance.estimatedKern, accuracy: 0.01)
        let origWidth = appearance.inkRect.width
        let newWidth = patch.annotation.firstLineGlyphBounds()?.width ?? 0
        XCTAssertEqual(newWidth, origWidth, accuracy: 6.0,
                       "Replaced line width should match original tracking: orig=\(origWidth), new=\(newWidth)")
    }

    private func brightInkBox(in image: CGImage) throws -> CGRect {
        let w = image.width, h = image.height
        let ctx = try XCTUnwrap(CGContext(
            data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
            space: CGColorSpace(name: CGColorSpace.sRGB)!,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
        let ptr = try XCTUnwrap(ctx.data).assumingMemoryBound(to: UInt8.self)
        var minX = w, maxX = 0, minY = h, maxY = 0
        for row in 0..<h {
            for col in 0..<w {
                if ptr[(row * w + col) * 4] > 100 {
                    let cgY = h - 1 - row
                    minX = min(minX, col); maxX = max(maxX, col)
                    minY = min(minY, cgY); maxY = max(maxY, cgY)
                }
            }
        }
        return CGRect(x: minX, y: minY, width: maxX - minX + 1, height: maxY - minY + 1)
    }

    private func inkCenterY(in image: CGImage) throws -> CGFloat {
        let w = image.width, h = image.height
        let ctx = try XCTUnwrap(CGContext(
            data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
            space: CGColorSpace(name: CGColorSpace.sRGB)!,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
        let ptr = try XCTUnwrap(ctx.data).assumingMemoryBound(to: UInt8.self)
        var minY = h, maxY = 0
        for row in 0..<h {
            for col in 0..<w {
                if ptr[(row * w + col) * 4] < 180 {
                    let cgY = h - 1 - row
                    minY = min(minY, cgY)
                    maxY = max(maxY, cgY)
                }
            }
        }
        return CGFloat(minY + maxY) / 2
    }

    // MARK: - Fixtures

    private func twoBandTextFixture() throws -> CGImage {
        let width = 720, height = 280
        let ctx = try XCTUnwrap(CGContext(
            data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpace(name: CGColorSpace.sRGB)!,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        // Top half (CG y = 140..280): light gray with dark red text
        ctx.setFillColor(CGColor(srgbRed: 0.92, green: 0.93, blue: 0.95, alpha: 1))
        ctx.fill(CGRect(x: 0, y: 140, width: width, height: 140))
        drawLine("Order 9999", at: CGPoint(x: 48, y: 185), size: 46,
                 color: CGColor(srgbRed: 0.80, green: 0.12, blue: 0.12, alpha: 1), in: ctx)

        // Bottom half (CG y = 0..140): dark navy with white text
        ctx.setFillColor(CGColor(srgbRed: 0.08, green: 0.13, blue: 0.22, alpha: 1))
        ctx.fill(CGRect(x: 0, y: 0, width: width, height: 140))
        drawLine("Status: Approved", at: CGPoint(x: 48, y: 48), size: 44,
                 color: CGColor(gray: 1, alpha: 1), in: ctx)

        return try XCTUnwrap(ctx.makeImage())
    }

    private func drawLine(_ text: String, at origin: CGPoint, size: CGFloat, color: CGColor, in ctx: CGContext) {
        let font = CTFontCreateWithName("Helvetica-Bold" as CFString, size, nil)
        let attrs: [NSAttributedString.Key: Any] = [
            NSAttributedString.Key(kCTFontAttributeName as String): font,
            NSAttributedString.Key(kCTForegroundColorAttributeName as String): color
        ]
        let line = CTLineCreateWithAttributedString(NSAttributedString(string: text, attributes: attrs))
        ctx.textMatrix = .identity
        ctx.textPosition = origin
        CTLineDraw(line, ctx)
    }
}
