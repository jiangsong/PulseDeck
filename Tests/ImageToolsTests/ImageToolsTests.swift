import AppKit
import Carbon
import CoreText
import ImageIO
import XCTest
@testable import PulseDeck

final class ImageToolsTests: XCTestCase {
    func testRegionSelectionNormalizesReverseDragsAndClipsToDisplay() {
        let bounds = CGRect(x: 0, y: 0, width: 100, height: 80)
        XCTAssertEqual(ScreenRegion.rectangle(from: CGPoint(x: 95.3, y: 72), to: CGPoint(x: 12.5, y: 20), in: bounds),
                       CGRect(x: 12, y: 20, width: 84, height: 52))
        XCTAssertEqual(ScreenRegion.rectangle(from: CGPoint(x: 70, y: 60), to: CGPoint(x: 230, y: 120), in: bounds),
                       CGRect(x: 70, y: 60, width: 30, height: 20))
        XCTAssertNil(ScreenRegion.rectangle(from: CGPoint(x: 40, y: 40), to: CGPoint(x: 40, y: 40), in: bounds))
        XCTAssertNil(ScreenRegion.rectangle(from: CGPoint(x: -20, y: 0), to: CGPoint(x: -4, y: 20), in: bounds))
    }

    func testPreviewUsesTheSelectedRegionAndDisplayOriginInAppKitCoordinates() {
        let region = ScreenRegion(displayID: 1, rect: CGRect(x: 120, y: 140, width: 600, height: 240), scale: 2)
        let secondScreen = CGRect(x: -1440, y: 90, width: 1440, height: 900)
        XCTAssertEqual(region.windowFrame(on: secondScreen), CGRect(x: -1320, y: 610, width: 600, height: 240))
    }

    @MainActor func testScreenshotDefaultsToF1AndSupportsDisablingIt() throws {
        let suite = "PulseDeck.ImageToolsTests." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let target = ShortcutTarget.captureImageText
        let shortcuts = GlobalShortcuts(defaults: defaults, showsFanActions: false)
        XCTAssertEqual(shortcuts.bindings[target.key], .screenshotF1)
        shortcuts.remove(target)
        XCTAssertNil(GlobalShortcuts(defaults: defaults, showsFanActions: false).bindings[target.key])
    }

    func testBareF1IsReservedForTheScreenshotAction() throws {
        let functionKey = String(try XCTUnwrap(UnicodeScalar(NSF1FunctionKey)))
        let event = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: .function,
                                                 timestamp: 0, windowNumber: 0, context: nil,
                                                 characters: functionKey, charactersIgnoringModifiers: functionKey,
                                                 isARepeat: false, keyCode: UInt16(kVK_F1)))
        XCTAssertNil(ShortcutKey(event: event))
        XCTAssertEqual(ShortcutKey(event: event, allowsBareF1: true), .screenshotF1)
        XCTAssertTrue(ShortcutKey.screenshotF1.isValid(for: .captureImageText))
        XCTAssertFalse(ShortcutKey.screenshotF1.isValid(for: .panel(nil)))
        XCTAssertEqual(ShortcutTarget.panel(nil).key, "Overview")
        XCTAssertTrue(ShortcutTarget.standard.contains(.captureImageText))
        XCTAssertFalse(ShortcutRuleAction.openMenu.matches(.captureImageText))
        XCTAssertTrue(ShortcutRuleAction.captureImageText.matches(.captureImageText))
    }

    func testInMemoryBitmapRecognizesAndExportsChineseAndEnglish() async throws {
        let image = try sampleBitmap()
        let result = try await ImageTextRecognition.recognize(.bitmap(image))
        XCTAssertTrue(result.text.contains("苹果截图文字识别"), result.text)
        XCTAssertTrue(result.text.contains("Read the yellow sign"), result.text)
        XCTAssertEqual(ImageTranslationDirection.suggested(for: "这是用来测试文字识别的截图。"), .chineseToEnglish)
        XCTAssertNotEqual(ImageTranslationDirection.suggested(for: "This screenshot contains a sentence in English."), .chineseToEnglish)
        XCTAssertNil(result.recognitionError)
        let saved = try result.pngData()
        let savedSource = try XCTUnwrap(CGImageSourceCreateWithData(saved as CFData, nil))
        let savedImage = try XCTUnwrap(CGImageSourceCreateImageAtIndex(savedSource, 0, nil))
        XCTAssertEqual(savedImage.width, 960)
        XCTAssertEqual(savedImage.height, 235)
    }

    private func sampleBitmap() throws -> CGImage {
        let context = try XCTUnwrap(CGContext(
            data: nil, width: 960, height: 235, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
        ))
        context.setFillColor(CGColor(gray: 1, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: 960, height: 235))
        let font = CTFontCreateWithName("PingFangSC-Regular" as CFString, 48, nil)
        let attributes: [NSAttributedString.Key: Any] = [
            NSAttributedString.Key(kCTFontAttributeName as String): font,
            NSAttributedString.Key(kCTForegroundColorAttributeName as String): CGColor(gray: 0, alpha: 1)
        ]
        for (text, y) in [("苹果截图文字识别", 145.0), ("Read the yellow sign.", 65.0)] {
            let line = CTLineCreateWithAttributedString(NSAttributedString(string: text, attributes: attributes))
            context.textPosition = CGPoint(x: 45, y: y)
            CTLineDraw(line, context)
        }
        return try XCTUnwrap(context.makeImage())
    }
}
