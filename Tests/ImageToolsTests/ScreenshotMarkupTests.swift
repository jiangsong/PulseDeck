import CoreGraphics
import ImageIO
import XCTest
@testable import PulseDeck

final class ScreenshotMarkupTests: XCTestCase {
    func testCropKeepsTheDraggedPixelsAndUndoRestoresTheExtent() throws {
        let image = try fixture()
        var edits = ScreenshotMarkup(image: image)
        edits.crop(to: CGRect(x: 4, y: 16, width: 12, height: 11))
        let cropped = try XCTUnwrap(edits.flattened())
        XCTAssertEqual(cropped.width, 12)
        XCTAssertEqual(cropped.height, 11)
        XCTAssertEqual(try pixel(in: cropped, x: 5, y: 3), [255, 255, 255, 255])
        edits.undo()
        XCTAssertTrue(try XCTUnwrap(edits.flattened()) === image)
        edits.redo()
        XCTAssertEqual(edits.crop, CGRect(x: 4, y: 16, width: 12, height: 11))
    }

    func testExportFlattensRedactionAtTheSamePixelsAfterCropAndRedo() throws {
        let image = try fixture()
        var edits = ScreenshotMarkup(image: image)
        edits.add(.redact(CGRect(x: 7.2, y: 18.4, width: 3.6, height: 4.2)))
        edits.crop(to: CGRect(x: 4, y: 16, width: 12, height: 11))
        edits.undo()
        edits.undo()
        edits.redo()
        edits.redo()
        let data = try ImageTextRecognition.pngData(from: XCTUnwrap(edits.flattened()))
        let source = try XCTUnwrap(CGImageSourceCreateWithData(data as CFData, nil))
        let exported = try XCTUnwrap(CGImageSourceCreateImageAtIndex(source, 0, nil))
        XCTAssertEqual(exported.width, 12)
        XCTAssertEqual(exported.height, 11)
        XCTAssertEqual(try pixel(in: exported, x: 3, y: 4), [0, 0, 0, 255])
        XCTAssertEqual(try pixel(in: exported, x: 6, y: 8), [0, 0, 0, 255])
        XCTAssertEqual(try pixel(in: exported, x: 7, y: 8), [255, 255, 255, 255])
    }

    func testNewEditAfterUndoDiscardsRedoAndNeverModifiesTheOriginal() throws {
        let image = try fixture()
        var edits = ScreenshotMarkup(image: image)
        edits.crop(to: CGRect(x: 4, y: 16, width: 12, height: 11))
        edits.undo()
        edits.add(.redact(CGRect(x: 0, y: 16, width: 12, height: 16)))
        XCTAssertFalse(edits.canRedo)
        let rendered = try XCTUnwrap(edits.flattened())
        XCTAssertEqual(rendered.width, 32)
        XCTAssertEqual(try pixel(in: rendered, x: 5, y: 5), [0, 0, 0, 255])
        XCTAssertEqual(try pixel(in: image, x: 5, y: 5), [255, 255, 255, 255])
    }

    func testConfirmedMarksCanBeReopenedMovedAndRefreshedWithSealedRedactions() throws {
        var first = ScreenshotMarkup(image: try fixture())
        first.add(.redact(CGRect(x: 4, y: 20, width: 4, height: 5)))
        first.add(.rectangle(CGRect(x: 13, y: 20, width: 6, height: 6)))
        first.addText("Step", at: CGPoint(x: 12, y: 15))
        first.crop(to: CGRect(x: 2, y: 2, width: 28, height: 26))
        var reopened = try XCTUnwrap(first.committed())
        XCTAssertFalse(reopened.canUndo)
        XCTAssertEqual(reopened.marks.count, 2)
        XCTAssertNil(reopened.marks.first?.redaction)
        let rectangle = try XCTUnwrap(reopened.marks.first)
        reopened.replaceMark(at: 0, with: rectangle.transformed(CGAffineTransform(translationX: 4, y: -3)))
        XCTAssertEqual(reopened.marks[0].bounds, CGRect(x: 17, y: 17, width: 6, height: 6))
        reopened.replaceMark(at: 1, with: nil)
        let committed = try XCTUnwrap(reopened.committed())
        let fresh = try fixture(fill: CGColor(red: 0, green: 1, blue: 0, alpha: 1))
        let refreshed = try XCTUnwrap(committed.replacingBase(with: fresh))
        XCTAssertEqual(refreshed.crop, reopened.crop)
        XCTAssertEqual(refreshed.marks.map(\.bounds), [CGRect(x: 17, y: 17, width: 6, height: 6)])
        let output = try XCTUnwrap(refreshed.flattened())
        XCTAssertEqual(try pixel(in: output, x: 3, y: 5), [0, 0, 0, 255])
        XCTAssertEqual(try pixel(in: output, x: 10, y: 5), try pixel(in: fresh, x: 12, y: 9))
    }

    func testMagnificationUsesTheRedactedPixelsAndNumberedStepsSurviveCommit() throws {
        var document = ScreenshotMarkup(image: try fixture())
        document.add(.redact(CGRect(x: 11, y: 21, width: 3, height: 2)))
        document.add(.magnify(CGRect(x: 6, y: 16, width: 20, height: 12)))
        let output = try XCTUnwrap(document.flattened())
        XCTAssertEqual(try pixel(in: output, x: 9, y: 9), [0, 0, 0, 255])
        document.addStep(at: CGPoint(x: 12, y: 11))
        var committed = try XCTUnwrap(document.committed())
        committed.addStep(at: CGPoint(x: 21, y: 11))
        let numbers = committed.marks.compactMap { mark -> Int? in
            if case let .step(number, _, _) = mark { return number }
            return nil
        }
        XCTAssertEqual(numbers, [1, 2])
    }

    private func fixture(fill: CGColor = CGColor(gray: 1, alpha: 1)) throws -> CGImage {
        let context = try XCTUnwrap(CGContext(data: nil, width: 32, height: 32, bitsPerComponent: 8, bytesPerRow: 0,
                                              space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                              bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        context.setFillColor(fill)
        context.fill(CGRect(x: 0, y: 16, width: 32, height: 16))
        return try XCTUnwrap(context.makeImage())
    }

    private func pixel(in image: CGImage, x: Int, y: Int) throws -> [UInt8] {
        let sample = try XCTUnwrap(image.cropping(to: CGRect(x: x, y: y, width: 1, height: 1)))
        let context = try XCTUnwrap(CGContext(data: nil, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4,
                                              space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                              bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        context.draw(sample, in: CGRect(x: 0, y: 0, width: 1, height: 1))
        let data = try XCTUnwrap(context.data)
        return Array(UnsafeBufferPointer(start: data.assumingMemoryBound(to: UInt8.self), count: 4))
    }
}
