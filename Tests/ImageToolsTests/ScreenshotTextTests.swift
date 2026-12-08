import AppKit
import ImageIO
import XCTest
@testable import PulseDeck

final class ScreenshotTextTests: XCTestCase {
    @MainActor func testCanvasTakesMultilineTextAndReopensTheSameAnnotation() throws {
        _ = NSApplication.shared
        let frame = CGRect(x: 0, y: 0, width: 640, height: 380)
        let document = ScreenshotMarkup(image: try fixture(width: 640, height: 380))
        let canvas = ScreenshotMarkupView(markup: document, frame: frame)
        let window = NSWindow(contentRect: frame, styleMask: [.borderless], backing: .buffered, defer: true)
        window.contentView = canvas
        let anchor = CGPoint(x: 40, y: 330)

        func mouse(_ point: CGPoint, count: Int = 1) throws -> NSEvent {
            try XCTUnwrap(NSEvent.mouseEvent(with: .leftMouseDown, location: canvas.convert(point, to: nil),
                                            modifierFlags: [], timestamp: 0, windowNumber: window.windowNumber,
                                            context: nil, eventNumber: 0, clickCount: count, pressure: 1))
        }
        func key(_ characters: String, modifiers: NSEvent.ModifierFlags = []) throws -> NSEvent {
            try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: modifiers, timestamp: 0,
                                           windowNumber: window.windowNumber, context: nil, characters: characters,
                                           charactersIgnoringModifiers: characters, isARepeat: false, keyCode: 36))
        }
        func input() throws -> ScreenshotTextInput {
            try XCTUnwrap(canvas.subviews.compactMap { $0 as? ScreenshotTextInput }.first)
        }

        canvas.tool = .text
        canvas.mouseDown(with: try mouse(anchor))
        XCTAssertTrue(canvas.isEditingText)
        let text = try input().textView
        text.insertText("第一行", replacementRange: text.selectedRange())
        XCTAssertFalse(try canvas.handleTextKey(key("\r")))
        text.insertNewline(nil)
        text.insertText("Line 2", replacementRange: text.selectedRange())

        let styleMenu = canvas.textStyleMenu()
        let fonts = try XCTUnwrap(styleMenu.item(withTitle: String(localized: "Annotation Font Size"))?.submenu)
        let size = try XCTUnwrap(fonts.item(withTitle: "32 px"))
        fonts.performActionForItem(at: fonts.index(of: size))
        XCTAssertEqual(try input().annotation.style.size, 32)
        XCTAssertTrue(try canvas.handleTextKey(key("\r", modifiers: .command)))
        XCTAssertFalse(canvas.isEditingText)
        guard case let .text(saved) = try XCTUnwrap(canvas.markup.marks.first) else { return XCTFail("Missing text mark") }
        XCTAssertEqual(saved.text, "第一行\nLine 2")

        canvas.tool = .select
        canvas.mouseDown(with: try mouse(CGPoint(x: 52, y: 316), count: 2))
        let reopened = try input()
        XCTAssertEqual(reopened.textView.string, saved.text)
        XCTAssertEqual(reopened.annotation.style.size, 32)
        reopened.textView.setSelectedRange(NSRange(location: 0, length: (saved.text as NSString).length))
        reopened.textView.insertText("改字\nRevised", replacementRange: reopened.textView.selectedRange())
        canvas.finishTextInput()
        guard case let .text(revised) = try XCTUnwrap(canvas.markup.marks.first) else { return XCTFail("Missing text mark") }
        XCTAssertEqual(revised.text, "改字\nRevised")
        XCTAssertEqual(revised.origin, saved.origin)
        canvas.undo()
        guard case let .text(restored) = try XCTUnwrap(canvas.markup.marks.first) else { return XCTFail("Missing text mark") }
        XCTAssertEqual(restored, saved)
    }

    @MainActor func testExportsBothLinesAndRendersTextBackgroundAndOutline() async throws {
        let image = try fixture(width: 740, height: 360)
        var document = ScreenshotMarkup(image: image)
        var annotation = document.textAnnotation("苹果截图文字\nSecond annotation line", at: CGPoint(x: 40, y: 300))
        annotation.width = 610
        annotation.style = ScreenshotTextStyle(family: "Helvetica", size: 42, foreground: .black,
                                               background: .yellow, outline: .red, outlineWidth: 2)
        XCTAssertGreaterThan(annotation.box.height, 90)
        document.add(.text(annotation))
        let output = try XCTUnwrap(document.committed()?.flattened())
        let png = try ImageTextRecognition.pngData(from: output)
        let source = try XCTUnwrap(CGImageSourceCreateWithData(png as CFData, nil))
        let exported = try XCTUnwrap(CGImageSourceCreateImageAtIndex(source, 0, nil))
        let recognized = try await ImageTextRecognition.recognize(.bitmap(exported))
        XCTAssertTrue(recognized.text.contains("苹果截图文字"), recognized.text)
        XCTAssertTrue(recognized.text.contains("Second annotation line"), recognized.text)

        let rgb = try pixels(in: exported)
        XCTAssertGreaterThan(rgb.filter { $0.0 > 230 && $0.1 > 230 && $0.2 < 40 }.count, 6000)
        XCTAssertGreaterThan(rgb.filter { $0.0 > 190 && $0.1 < 90 && $0.2 < 90 }.count, 60)
    }

    @MainActor func testRotatedAndResizedTextRetainsStyleAndChangesRenderedBounds() throws {
        let image = try fixture(width: 700, height: 480)
        var document = ScreenshotMarkup(image: image)
        var annotation = document.textAnnotation("Rotate this box\nPreserve the style", at: CGPoint(x: 120, y: 380))
        annotation.width = 280
        annotation.style.italic = true
        annotation.style.background = .blue
        let before = annotation.bounds
        let center = CGPoint(x: before.midX, y: before.midY)
        let rotated = annotation.rotated(by: .pi / 2, around: center)
        XCTAssertEqual(rotated.bounds.height, before.width, accuracy: 0.01)
        XCTAssertEqual(rotated.bounds.midX, before.midX, accuracy: 0.01)
        XCTAssertEqual(rotated.bounds.midY, before.midY, accuracy: 0.01)
        let scaled = rotated.transformed(CGAffineTransform(scaleX: 1.25, y: 1.25))
        XCTAssertEqual(scaled.style.size, annotation.style.size * 1.25, accuracy: 0.01)
        XCTAssertEqual(scaled.angle, .pi / 2)
        XCTAssertEqual(scaled.style.background, .blue)
        document.add(.text(rotated))
        let output = try XCTUnwrap(document.flattened())
        let rgb = try pixels(in: output)
        XCTAssertGreaterThan(rgb.filter { $0.2 > 200 && $0.0 < 55 && $0.1 < 55 }.count, 4000)
    }

    private func fixture(width: Int, height: Int) throws -> CGImage {
        let context = try rgba(width: width, height: height)
        context.setFillColor(CGColor(gray: 1, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        return try XCTUnwrap(context.makeImage())
    }

    private func rgba(width: Int, height: Int) throws -> CGContext {
        try XCTUnwrap(CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
                                space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
    }

    private func pixels(in image: CGImage) throws -> [(UInt8, UInt8, UInt8)] {
        let context = try rgba(width: image.width, height: image.height)
        context.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
        let data = try XCTUnwrap(context.data).assumingMemoryBound(to: UInt8.self)
        return (0..<(image.width * image.height)).map { (data[$0 * 4], data[$0 * 4 + 1], data[$0 * 4 + 2]) }
    }
}
