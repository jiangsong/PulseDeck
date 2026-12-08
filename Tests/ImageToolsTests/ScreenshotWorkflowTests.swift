import AppKit
import CoreImage
import ImageIO
import XCTest
@testable import PulseDeck

final class ScreenshotWorkflowTests: XCTestCase {
    func testFixedRatioSelectionClipsReverseDragWithoutChangingRatio() {
        let bounds = CGRect(x: 0, y: 0, width: 100, height: 80)
        XCTAssertEqual(ScreenRegion.rectangle(from: CGPoint(x: 92, y: 72), to: CGPoint(x: -80, y: -20),
                                              in: bounds, aspect: .widescreen),
                       CGRect(x: 12, y: 27, width: 80, height: 45))
        XCTAssertNil(ScreenRegion.rectangle(from: CGPoint(x: 98, y: 79), to: CGPoint(x: 130, y: 104),
                                            in: bounds, aspect: .standard))
    }

    @MainActor func testPinGroupsRememberOrderAndRejectDuplicateNames() throws {
        let suite = "PulseDeck.ImageToolsTests." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let library = ScreenshotWindows(defaults: defaults)
        XCTAssertEqual(library.saveGroup("  Work ", replacing: nil), "Work")
        XCTAssertNil(library.saveGroup("work", replacing: nil))
        XCTAssertEqual(library.saveGroup("Reference", replacing: nil), "Reference")
        library.moveGroup("Reference", by: -1)
        XCTAssertEqual(library.saveGroup("Notes", replacing: "Reference"), "Notes")
        XCTAssertEqual(ScreenshotWindows(defaults: defaults).groups, ["Notes", "Work"])
        library.deleteGroup("Notes")
        XCTAssertEqual(ScreenshotWindows(defaults: defaults).groups, ["Work"])
    }

    func testVisionReadsQRCodesAndBarcodesWithoutOpeningTheirPayload() async throws {
        let qr = try codeImage(filter: "CIQRCodeGenerator", text: "https://example.com/screenshot")
        let barcode = try codeImage(filter: "CICode128BarcodeGenerator", text: "PULSEDECK-211")
        let qrResults = try await ScreenshotCodes.recognize(in: qr)
        let barcodeResults = try await ScreenshotCodes.recognize(in: barcode)
        XCTAssertEqual(qrResults.map(\.contents), ["https://example.com/screenshot"])
        XCTAssertEqual(qrResults.first?.webURL?.host, "example.com")
        XCTAssertEqual(barcodeResults.map(\.contents), ["PULSEDECK-211"])
        XCTAssertNil(barcodeResults.first?.webURL)
        XCTAssertNil(ScreenshotCode(format: "QR", contents: "file:///tmp/Test").webURL)
    }

    @MainActor func testCopyAsFilePublishesAReadablePNGFileURL() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let image = try codeImage(filter: "CIQRCodeGenerator", text: "Synthetic screenshot")
        let url = try ScreenshotClipboard.stageFile(image, filename: "Screenshot.png", at: root, keeping: nil)
        let pasteboard = NSPasteboard.withUniqueName()
        defer { pasteboard.releaseGlobally() }
        XCTAssertTrue(pasteboard.writeObjects([url as NSURL]))
        let files = pasteboard.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL]
        XCTAssertEqual(files, [url])
        let source = try XCTUnwrap(CGImageSourceCreateWithURL(url as CFURL, nil))
        let exported = try XCTUnwrap(CGImageSourceCreateImageAtIndex(source, 0, nil))
        XCTAssertEqual(exported.width, image.width)
        XCTAssertEqual(exported.height, image.height)
    }

    private func codeImage(filter name: String, text: String) throws -> CGImage {
        let filter = try XCTUnwrap(CIFilter(name: name))
        filter.setValue(Data(text.utf8), forKey: "inputMessage")
        let scaled = try XCTUnwrap(filter.outputImage).transformed(by: CGAffineTransform(scaleX: 9, y: 9))
        let frame = scaled.extent.insetBy(dx: -30, dy: -30)
        let background = CIImage(color: .white).cropped(to: frame)
        return try XCTUnwrap(CIContext().createCGImage(scaled.composited(over: background), from: frame))
    }
}
