import AppKit
import Carbon
import CoreGraphics
import ImageIO
import XCTest
@testable import PulseDeck

final class SnipasteParityTests: XCTestCase {
    // MARK: - P0: Window Detection, Frozen Snapshot Crop, Precision Nudging

    func testWindowHitTestRespectsZOrderAndBounds() {
        let front = DetectedWindow(windowID: 1, frame: CGRect(x: 100, y: 100, width: 300, height: 200),
                                   ownerName: "FrontApp", title: "Front")
        let back = DetectedWindow(windowID: 2, frame: CGRect(x: 50, y: 50, width: 500, height: 400),
                                  ownerName: "BackApp", title: "Back")
        let windows = [front, back]
        XCTAssertEqual(ScreenWindowDetector.hitTest(at: CGPoint(x: 150, y: 150), in: windows)?.windowID, 1)
        XCTAssertEqual(ScreenWindowDetector.hitTest(at: CGPoint(x: 60, y: 60), in: windows)?.windowID, 2)
        XCTAssertNil(ScreenWindowDetector.hitTest(at: CGPoint(x: 10, y: 10), in: windows))
    }

    func testFrozenSnapshotCropAndPixelNudging() throws {
        let snapshot = try quadrantFixture(width: 200, height: 100)
        // Top-right quadrant in top-left logical coordinates at scale 2 (logical display 100x50)
        let region = ScreenRegion(displayID: 1, rect: CGRect(x: 50, y: 0, width: 50, height: 25), scale: 2)
        let cropped = try XCTUnwrap(ScreenRegionCapture.crop(snapshot, to: region))
        XCTAssertEqual(cropped.width, 100)
        XCTAssertEqual(cropped.height, 50)
        let sample = try XCTUnwrap(PixelColor.sample(from: cropped, x: 50, y: 25))
        XCTAssertGreaterThan(sample.green, 200)
        XCTAssertLessThan(sample.red, 40)

        let bounds = CGRect(x: 0, y: 0, width: 100, height: 80)
        let moved = ScreenRegion.nudged(CGRect(x: 90, y: 10, width: 20, height: 20), dx: 15, dy: -20, in: bounds)
        XCTAssertEqual(moved, CGRect(x: 80, y: 0, width: 20, height: 20))
        let resized = ScreenRegion.nudged(CGRect(x: 10, y: 10, width: 20, height: 20), dw: -5, dh: 10, in: bounds)
        XCTAssertEqual(resized, CGRect(x: 10, y: 10, width: 15, height: 30))
    }

    // MARK: - P0: PixelColor & Universal Clipboard Paste

    func testPixelColorParsingFormattingAndSampling() throws {
        let orange = try XCTUnwrap(PixelColor.parse("#FF8000"))
        XCTAssertEqual(orange.hexString, "#FF8000")
        XCTAssertEqual(orange.rgbString, "rgb(255, 128, 0)")
        XCTAssertTrue(orange.hsvString.hasPrefix("hsv(30°"))
        XCTAssertTrue(orange.hslString.hasPrefix("hsl(30°"))

        XCTAssertEqual(PixelColor.parse("#F80"), PixelColor(red: 255, green: 136, blue: 0))
        XCTAssertEqual(PixelColor.parse("rgb(10, 20, 30)"), PixelColor(red: 10, green: 20, blue: 30))
        XCTAssertEqual(PixelColor.parse("12, 34, 56"), PixelColor(red: 12, green: 34, blue: 56))
        XCTAssertNil(PixelColor.parse("not-a-color"))

        let snapshot = try quadrantFixture(width: 40, height: 40)
        let topLeft = try XCTUnwrap(PixelColor.sample(from: snapshot, x: 5, y: 5))
        XCTAssertGreaterThan(topLeft.red, 200)
        XCTAssertLessThan(topLeft.blue, 40)
    }

    @MainActor func testUniversalPasteboardConvertsColorHTMLAndPlainTextToPinBitmaps() throws {
        let pasteboard = NSPasteboard.withUniqueName()
        defer { pasteboard.releaseGlobally() }

        // Color string -> color swatch card
        pasteboard.clearContents()
        pasteboard.setString("#3366FF", forType: .string)
        guard case let .colorCard(color, cardImage)? = ScreenshotPasteboard.readPinContent(from: pasteboard) else {
            return XCTFail("Expected colorCard from hex string")
        }
        XCTAssertEqual(color, PixelColor(red: 0x33, green: 0x66, blue: 0xFF))
        XCTAssertGreaterThan(cardImage.width, 200)

        // Plain text -> text card
        pasteboard.clearContents()
        pasteboard.setString("Hello Snipaste Pin\nSecond line", forType: .string)
        guard case let .plainTextCard(text, textImage)? = ScreenshotPasteboard.readPinContent(from: pasteboard) else {
            return XCTFail("Expected plainTextCard from plain text")
        }
        XCTAssertTrue(text.contains("Hello Snipaste Pin"))
        XCTAssertGreaterThan(textImage.width, 100)

        // HTML -> rich text card
        pasteboard.clearContents()
        let html = "<html><body><b>Bold Pin</b> <i>Italic</i></body></html>"
        pasteboard.setData(Data(html.utf8), forType: .html)
        guard case let .richTextCard(richImage)? = ScreenshotPasteboard.readPinContent(from: pasteboard) else {
            return XCTFail("Expected richTextCard from HTML")
        }
        XCTAssertGreaterThan(richImage.width, 100)
    }

    // MARK: - P0: Markup Styles, Mosaic/Blur Privacy Sealing, Shapes, Free Endpoint Editing

    func testMosaicAndBlurSealIntoBaseAndReapplyOnRefresh() throws {
        let image = try checkerboardFixture(width: 64, height: 64)
        var doc = ScreenshotMarkup(image: image)
        var style = ScreenshotMarkStyle.default
        style.mosaicScale = 16
        doc.add(.mosaic(CGRect(x: 0, y: 0, width: 32, height: 32)), style: style)
        doc.add(.blur(CGRect(x: 32, y: 32, width: 32, height: 32)), style: style)
        let committed = try XCTUnwrap(doc.committed())
        // Both mosaic and blur are privacy masks and must be sealed into base, leaving 0 editable marks
        XCTAssertTrue(committed.marks.isEmpty)
        let sealed = try XCTUnwrap(committed.flattened())
        // In the original checkerboard, adjacent 2px tiles alternate black/white; after mosaic/blur the region is smoothed
        let p1 = try XCTUnwrap(PixelColor.sample(from: sealed, x: 48, y: 16))
        XCTAssertGreaterThan(p1.red, 30)
        XCTAssertLessThan(p1.red, 230)

        // Refreshing base re-applies sealed privacy masks
        let refreshed = try XCTUnwrap(committed.replacingBase(with: try checkerboardFixture(width: 64, height: 64)))
        let refreshedOut = try XCTUnwrap(refreshed.flattened())
        let p2 = try XCTUnwrap(PixelColor.sample(from: refreshedOut, x: 48, y: 16))
        XCTAssertGreaterThan(p2.red, 30)
        XCTAssertLessThan(p2.red, 230)
    }

    func testCustomStrokeStylesShapesAndCanvasFrame() throws {
        let image = try solidFixture(width: 120, height: 120, color: .white)
        var doc = ScreenshotMarkup(image: image)

        var blueFilled = ScreenshotMarkStyle.default
        blueFilled.color = NSColor(srgbRed: 0, green: 0, blue: 1, alpha: 1)
        blueFilled.filled = true
        doc.add(.ellipse(CGRect(x: 20, y: 20, width: 40, height: 40)), style: blueFilled)

        var greenLine = ScreenshotMarkStyle.default
        greenLine.color = NSColor(srgbRed: 0, green: 1, blue: 0, alpha: 1)
        greenLine.lineWidth = 6
        doc.add(.line(CGPoint(x: 10, y: 90), CGPoint(x: 110, y: 90)), style: greenLine)

        doc.add(.freehand([CGPoint(x: 70, y: 20), CGPoint(x: 90, y: 40), CGPoint(x: 100, y: 20)]), style: greenLine)

        doc.setCanvasFrame(ScreenshotCanvasFrame(padding: 20, cornerRadius: 10, shadow: true, watermark: "PulseDeck"))
        let output = try XCTUnwrap(doc.flattened())
        XCTAssertEqual(output.width, 160) // 120 + 20 * 2
        XCTAssertEqual(output.height, 160)

        // Center of the blue ellipse in CoreGraphics (y=40 from bottom -> y=160-60=100 from top after 20px pad)
        let centerBlue = try XCTUnwrap(PixelColor.sample(from: output, x: 60, y: 100))
        XCTAssertGreaterThan(centerBlue.blue, 200)
        XCTAssertLessThan(centerBlue.red, 40)
    }

    func testFreeEndpointZOrderDuplicateAndStepStart() throws {
        let image = try solidFixture(width: 200, height: 200, color: .white)
        var doc = ScreenshotMarkup(image: image)
        doc.stepCounterStart = 5
        doc.add(.arrow(CGPoint(x: 10, y: 10), CGPoint(x: 50, y: 50)))
        doc.add(.rectangle(CGRect(x: 80, y: 80, width: 40, height: 30)))
        doc.addStep(at: CGPoint(x: 150, y: 150))

        // Step starts at 5
        if case let .step(n, _, _) = doc.marks[2] {
            XCTAssertEqual(n, 5)
        } else {
            XCTFail("Expected step mark")
        }

        // Duplicate rectangle
        let dupIndex = try XCTUnwrap(doc.duplicateMark(at: 1, offset: CGPoint(x: 10, y: -10)))
        XCTAssertEqual(doc.marks[dupIndex].bounds, CGRect(x: 90, y: 70, width: 40, height: 30))

        // Bring arrow (index 0) to front
        let newFront = try XCTUnwrap(doc.bringToFront(at: 0))
        XCTAssertEqual(newFront, doc.marks.count - 1)
        XCTAssertNotNil(doc.marks.last?.endpoints)

        // Send it back to index 0
        let back = try XCTUnwrap(doc.sendToBack(at: newFront))
        XCTAssertEqual(back, 0)
        XCTAssertNotNil(doc.marks.first?.endpoints)

        // Free endpoint replacement
        let updatedArrow = doc.marks[0].replacingEndpoints(CGPoint(x: 10, y: 10), CGPoint(x: 120, y: 15))
        doc.replaceMark(at: 0, with: updatedArrow)
        XCTAssertEqual(doc.marks[0].endpoints?.1, CGPoint(x: 120, y: 15))
    }

    // MARK: - P0/P1: Expanded Global Hotkeys

    @MainActor func testExpandedScreenshotShortcutsDefaultsAndDisabling() throws {
        let suite = "PulseDeck.SnipasteParityTests." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        let shortcuts = GlobalShortcuts(defaults: defaults, showsFanActions: false)
        XCTAssertEqual(shortcuts.bindings[ShortcutTarget.captureImageText.key], .screenshotF1)
        XCTAssertEqual(shortcuts.bindings[ShortcutTarget.pasteClipboardPin.key], .pastePinF3)
        XCTAssertEqual(shortcuts.bindings[ShortcutTarget.toggleAllPins.key], .togglePinsShiftF3)

        XCTAssertTrue(ShortcutKey.pastePinF3.isValid(for: .pasteClipboardPin))
        XCTAssertTrue(ShortcutKey.togglePinsShiftF3.isValid(for: .toggleAllPins))
        XCTAssertFalse(ShortcutKey.pastePinF3.isValid(for: .panel(nil)))

        shortcuts.remove(.pasteClipboardPin)
        shortcuts.remove(.toggleAllPins)
        let reloaded = GlobalShortcuts(defaults: defaults, showsFanActions: false)
        XCTAssertNil(reloaded.bindings[ShortcutTarget.pasteClipboardPin.key])
        XCTAssertNil(reloaded.bindings[ShortcutTarget.toggleAllPins.key])
    }

    // MARK: - P1: Pin Transforms, Filters, Persistence & History

    func testPinImageRotationFlipAndFilters() throws {
        let rect = try quadrantFixture(width: 40, height: 20)
        let rotatedCW = try XCTUnwrap(PinImageTransform.rotated(rect, clockwise: true))
        XCTAssertEqual(rotatedCW.width, 20)
        XCTAssertEqual(rotatedCW.height, 40)

        let flippedH = try XCTUnwrap(PinImageTransform.flipped(rect, horizontal: true))
        // Top-left was red, top-right was green; after horizontal flip, top-left is green!
        let flippedTopLeft = try XCTUnwrap(PixelColor.sample(from: flippedH, x: 5, y: 5))
        XCTAssertGreaterThan(flippedTopLeft.green, 200)
        XCTAssertLessThan(flippedTopLeft.red, 40)

        let gray = PinImageTransform.applyFilters(rect, grayscale: true, inverted: false)
        let grayPixel = try XCTUnwrap(PixelColor.sample(from: gray, x: 5, y: 5))
        XCTAssertEqual(Int(grayPixel.red), Int(grayPixel.green), accuracy: 3)
        XCTAssertEqual(Int(grayPixel.green), Int(grayPixel.blue), accuracy: 3)

        let inverted = PinImageTransform.applyFilters(try solidFixture(width: 10, height: 10, color: .black),
                                                      grayscale: false, inverted: true)
        let invPixel = try XCTUnwrap(PixelColor.sample(from: inverted, x: 5, y: 5))
        XCTAssertGreaterThan(invPixel.red, 240)
    }

    func testPinStorePersistsRestoresAndCleansStaleFiles() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("PinStoreTest-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = ScreenshotPinStore(directory: dir)

        let id1 = UUID()
        let id2 = UUID()
        let record1 = PersistedPinRecord(
            id: id1, group: "Design", frameX: 10, frameY: 20, frameWidth: 200, frameHeight: 100,
            actualWidth: 200, actualHeight: 100, opacity: 0.75, visible: true, isThumbnail: false,
            preThumbnailX: nil, preThumbnailY: nil, preThumbnailWidth: nil, preThumbnailHeight: nil,
            grayscale: true, inverted: false, showShadow: true, showBorder: true
        )
        let record2 = PersistedPinRecord(
            id: id2, group: nil, frameX: 50, frameY: 60, frameWidth: 64, frameHeight: 64,
            actualWidth: 300, actualHeight: 200, opacity: 1.0, visible: false, isThumbnail: true,
            preThumbnailX: 50, preThumbnailY: 60, preThumbnailWidth: 300, preThumbnailHeight: 200,
            grayscale: false, inverted: true, showShadow: false, showBorder: false
        )
        let img = try solidFixture(width: 24, height: 24, color: .blue)
        try store.save([PersistedPinSnapshot(record: record1, image: img),
                        PersistedPinSnapshot(record: record2, image: img)])

        let loaded = store.load()
        XCTAssertEqual(loaded.count, 2)
        XCTAssertEqual(loaded[0].record, record1)
        XCTAssertEqual(loaded[1].record, record2)
        XCTAssertEqual(loaded[0].image.width, 24)

        // Saving only record1 must remove id2's stale PNG file
        try store.save([PersistedPinSnapshot(record: record1, image: img)])
        XCTAssertFalse(FileManager.default.fileExists(atPath: dir.appendingPathComponent("\(id2.uuidString).png").path))
        XCTAssertEqual(store.load().count, 1)
    }

    @MainActor func testScreenshotHistoryRingBufferAndCapacity() throws {
        let history = ScreenshotHistory(capacity: 3)
        let img = try solidFixture(width: 10, height: 10, color: .red)
        for i in 0..<5 {
            let region = ScreenRegion(displayID: 1, rect: CGRect(x: i * 10, y: 0, width: 20, height: 20), scale: 2)
            history.record(region: region, image: img)
        }
        XCTAssertEqual(history.count, 3)
        XCTAssertEqual(history.entry(at: 0)?.region.rect.minX, 20)
        XCTAssertEqual(history.latest?.region.rect.minX, 40)
    }

    // MARK: - P1/P2: Multi-Format Exporter, Naming Templates, Quick/Auto Save & Settings Backup

    func testExporterFormats1xDownsamplingAndTemplates() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("ExportTest-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let image = try solidFixture(width: 200, height: 100, color: .red)

        for format in ScreenshotExportFormat.allCases {
            let data = try ScreenshotExporter.encode(image, format: format, quality: 0.85,
                                                     scaleFactor: 2, exportScale: .logical1x)
            let source = try XCTUnwrap(CGImageSourceCreateWithData(data as CFData, nil))
            let decoded = try XCTUnwrap(CGImageSourceCreateImageAtIndex(source, 0, nil))
            XCTAssertEqual(decoded.width, 100, "Format \(format.title) should downsample 2x -> 1x")
            XCTAssertEqual(decoded.height, 50)
        }

        var prefs = ScreenshotPreferences()
        prefs.exportFormat = .jpeg
        prefs.filenameTemplate = "Shot_{w}x{h}"
        prefs.quickSaveDirectory = dir.path
        prefs.autoSaveEnabled = true
        prefs.autoSaveDirectory = dir.path

        let first = try ScreenshotExporter.quickSave(image, preferences: prefs)
        let second = try XCTUnwrap(ScreenshotExporter.autoSaveIfEnabled(image, preferences: prefs))
        XCTAssertEqual(first.lastPathComponent, "Shot_200x100.jpg")
        XCTAssertEqual(second.lastPathComponent, "Shot_200x100-2.jpg")
    }

    @MainActor func testSettingsBackupPreservesScreenshotPreferencesAndPinGroups() throws {
        let suite = "PulseDeck.BackupTest." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        var prefs = ScreenshotPreferences()
        prefs.exportFormat = .heic
        prefs.autoSaveEnabled = true
        prefs.defaultPinOpacity = 0.8
        prefs.save(to: defaults)
        defaults.set(["Work", "UI Specs"], forKey: ScreenshotWindows.groupsKey)

        let backup = SettingsBackup(defaults: defaults)
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString).plist")
        defer { try? FileManager.default.removeItem(at: file) }
        try backup.write(to: file)

        SettingsBackup.reset(in: defaults)
        XCTAssertNil(defaults.object(forKey: ScreenshotPreferences.defaultsKey))
        XCTAssertNil(defaults.object(forKey: ScreenshotWindows.groupsKey))

        let restored = try SettingsBackup(contentsOf: file)
        restored.restore(in: defaults)
        XCTAssertEqual(ScreenshotPreferences.load(from: defaults), prefs)
        XCTAssertEqual(defaults.stringArray(forKey: ScreenshotWindows.groupsKey), ["Work", "UI Specs"])
    }

    // MARK: - P2: CLI / URL Scheme Automation & Multi-Language Translation

    func testCLIAndURLSchemeParsing() throws {
        let cliSnip = ScreenshotCommand.parse(arguments: [
            "snip", "--fullscreen", "--hold", "--delay", "3", "--ratio", "16:9",
            "-o", "/tmp/shot.png;clipboard;ocr_clipboard", "--block", "45"
        ])
        guard case let .snip(opts)? = cliSnip else { return XCTFail("Expected snip command") }
        XCTAssertTrue(opts.fullscreen)
        XCTAssertTrue(opts.hold)
        XCTAssertEqual(opts.delaySeconds, 3)
        XCTAssertEqual(opts.aspect, .widescreen)
        XCTAssertEqual(opts.outputPaths, ["/tmp/shot.png"])
        XCTAssertTrue(opts.outputClipboard)
        XCTAssertTrue(opts.outputOCRClipboard)
        XCTAssertEqual(opts.blockTimeout, 45)

        XCTAssertEqual(ScreenshotCommand.parse(arguments: ["paste"]), .paste)
        XCTAssertEqual(ScreenshotCommand.parse(arguments: ["toggle-pins"]), .togglePins)

        let urlSnip = ScreenshotCommand.parse(url: try XCTUnwrap(URL(string: "pulsedeck://snip?ratio=4:3&delay=5&ocr=1&output=/tmp/u.jpg")))
        guard case let .snip(uOpts)? = urlSnip else { return XCTFail("Expected URL snip") }
        XCTAssertEqual(uOpts.aspect, .standard)
        XCTAssertEqual(uOpts.delaySeconds, 5)
        XCTAssertTrue(uOpts.outputOCRClipboard)
        XCTAssertEqual(uOpts.outputPaths, ["/tmp/u.jpg"])

        XCTAssertEqual(ScreenshotCommand.parse(url: try XCTUnwrap(URL(string: "pulsedeck://paste"))), .paste)
        XCTAssertEqual(ScreenshotCommand.parse(url: try XCTUnwrap(URL(string: "pulsedeck://toggle-pins"))), .togglePins)
        guard case let .snip(ocrOpts)? = ScreenshotCommand.parse(url: try XCTUnwrap(URL(string: "pulsedeck://ocr"))) else {
            return XCTFail("Expected OCR snip")
        }
        XCTAssertTrue(ocrOpts.outputOCRClipboard)

        // PulseDeck brand & URL scheme
        XCTAssertEqual(AppBrand.displayName, "PulseDeck")
        XCTAssertTrue(AppBrand.supports(urlScheme: "pulsedeck"))
        XCTAssertFalse(AppBrand.supports(urlScheme: "https"))
    }

    func testScreenshotPreferencesBackwardsCompatibleDecodingAndMenuBarToggle() throws {
        // Simulate legacy JSON lacking showScreenshotMenuBarItem
        let legacyJSON = Data(#"{"exportFormat":"jpeg","compressionQuality":0.8,"autoSaveEnabled":true}"#.utf8)
        let decoded = try JSONDecoder().decode(ScreenshotPreferences.self, from: legacyJSON)
        XCTAssertEqual(decoded.exportFormat, .jpeg)
        XCTAssertTrue(decoded.showScreenshotMenuBarItem)
        XCTAssertTrue(decoded.autoSaveEnabled)
        XCTAssertTrue(decoded.isValid)
    }

    func testAppLanguagePreferencePersistenceAndReset() throws {
        let suite = "PulseDeck.LangTest." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        XCTAssertEqual(AppLanguage.current(in: defaults), .system)
        AppLanguage.japanese.apply(to: defaults)
        XCTAssertEqual(AppLanguage.current(in: defaults), .japanese)
        XCTAssertEqual(defaults.stringArray(forKey: AppLanguage.defaultsKey), ["ja"])
        AppLanguage.traditionalChinese.apply(to: defaults)
        XCTAssertEqual(AppLanguage.current(in: defaults), .traditionalChinese)
        XCTAssertEqual(defaults.stringArray(forKey: AppLanguage.defaultsKey), ["zh-Hant"])
        AppLanguage.system.apply(to: defaults)
        XCTAssertEqual(AppLanguage.current(in: defaults), .system)
        XCTAssertNil(defaults.string(forKey: AppLanguage.selectionKey))
    }

    func testMultiLanguageTranslationResolution() {
        XCTAssertEqual(TranslationLanguage.auto.resolvedSource(for: "これは日本語のテスト文章です。").languageCode?.identifier, "ja")
        XCTAssertEqual(TranslationLanguage.auto.resolvedSource(for: "안녕하세요 반갑습니다").languageCode?.identifier, "ko")
        XCTAssertEqual(TranslationLanguage.auto.resolvedSource(for: "这是中文句子测试").languageCode?.identifier, "zh")
        XCTAssertEqual(TranslationLanguage.auto.resolvedSource(for: "This is an English test sentence.").languageCode?.identifier, "en")
    }

    // MARK: - Fixtures

    private func solidFixture(width: Int, height: Int, color: NSColor) throws -> CGImage {
        let context = try XCTUnwrap(CGContext(
            data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpace(name: CGColorSpace.sRGB)!,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        context.setFillColor(color.cgColor)
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        return try XCTUnwrap(context.makeImage())
    }

    private func quadrantFixture(width: Int, height: Int) throws -> CGImage {
        let context = try XCTUnwrap(CGContext(
            data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpace(name: CGColorSpace.sRGB)!,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        let hw = CGFloat(width) / 2, hh = CGFloat(height) / 2
        // Top-left (CG y=hh..height): Red
        context.setFillColor(CGColor(srgbRed: 1, green: 0, blue: 0, alpha: 1))
        context.fill(CGRect(x: 0, y: hh, width: hw, height: hh))
        // Top-right (CG y=hh..height): Green
        context.setFillColor(CGColor(srgbRed: 0, green: 1, blue: 0, alpha: 1))
        context.fill(CGRect(x: hw, y: hh, width: hw, height: hh))
        // Bottom-left: Blue
        context.setFillColor(CGColor(srgbRed: 0, green: 0, blue: 1, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: hw, height: hh))
        // Bottom-right: Yellow
        context.setFillColor(CGColor(srgbRed: 1, green: 1, blue: 0, alpha: 1))
        context.fill(CGRect(x: hw, y: 0, width: hw, height: hh))
        return try XCTUnwrap(context.makeImage())
    }

    private func checkerboardFixture(width: Int, height: Int) throws -> CGImage {
        let context = try XCTUnwrap(CGContext(
            data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpace(name: CGColorSpace.sRGB)!,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        let tile = 2
        for y in stride(from: 0, to: height, by: tile) {
            for x in stride(from: 0, to: width, by: tile) {
                let dark = ((x / tile) + (y / tile)).isMultiple(of: 2)
                context.setFillColor(CGColor(gray: dark ? 0 : 1, alpha: 1))
                context.fill(CGRect(x: x, y: y, width: tile, height: tile))
            }
        }
        return try XCTUnwrap(context.makeImage())
    }
}
