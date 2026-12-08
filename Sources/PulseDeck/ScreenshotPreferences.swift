import AppKit
import CoreGraphics
import ImageIO
import SwiftUI
import UniformTypeIdentifiers

enum ScreenshotExportFormat: String, CaseIterable, Codable, Identifiable {
    case png, jpeg, tiff, heic

    var id: String { rawValue }

    var title: String {
        switch self {
        case .png: return "PNG"
        case .jpeg: return "JPEG"
        case .tiff: return "TIFF"
        case .heic: return "HEIC"
        }
    }

    var fileExtension: String {
        switch self {
        case .png: return "png"
        case .jpeg: return "jpg"
        case .tiff: return "tiff"
        case .heic: return "heic"
        }
    }

    var utType: UTType {
        switch self {
        case .png: return .png
        case .jpeg: return .jpeg
        case .tiff: return .tiff
        case .heic: return .heic
        }
    }

    var supportsQuality: Bool {
        self == .jpeg || self == .heic
    }
}

enum ScreenshotExportScale: String, CaseIterable, Codable, Identifiable {
    case native
    case logical1x

    var id: String { rawValue }

    var title: String.LocalizationValue {
        switch self {
        case .native: return "Original Resolution (Retina)"
        case .logical1x: return "Standard Resolution (1x)"
        }
    }
}

enum PinDoubleClickAction: String, CaseIterable, Codable, Identifiable {
    case resetZoom
    case toggleThumbnail
    case copyAndClose
    case close

    var id: String { rawValue }

    var title: String.LocalizationValue {
        switch self {
        case .resetZoom: return "Reset to Actual Size"
        case .toggleThumbnail: return "Toggle Thumbnail Mode"
        case .copyAndClose: return "Copy Image and Close"
        case .close: return "Close Pinned Image"
        }
    }
}

enum CaptureRightClickAction: String, CaseIterable, Codable, Identifiable {
    case cancelOrReset
    case cancelImmediately

    var id: String { rawValue }

    var title: String.LocalizationValue {
        switch self {
        case .cancelOrReset: return "Clear Selection First, Then Cancel"
        case .cancelImmediately: return "Cancel Immediately"
        }
    }
}

struct ScreenshotPreferences: Codable, Equatable {
    static let defaultsKey = "PulseDeck.ScreenshotPreferences"

    var exportFormat: ScreenshotExportFormat = .png
    var compressionQuality: Double = 0.9
    var exportScale: ScreenshotExportScale = .native
    var quickSaveDirectory: String = ""
    var autoSaveEnabled: Bool = false
    var autoSaveDirectory: String = ""
    var filenameTemplate: String = "PulseDeck_{yyyy}-{MM}-{dd}_{HH}-{mm}-{ss}"
    var showScreenshotMenuBarItem: Bool = true
    var includeCursor: Bool = false
    var freezeScreenOnCapture: Bool = true
    var autoDetectWindows: Bool = true
    var captureDelaySeconds: Int = 0
    var borderColorHex: String = "#0A84FF"
    var defaultPinOpacity: Double = 1.0
    var showPinShadow: Bool = true
    var showPinBorder: Bool = false
    var persistPinnedImages: Bool = true
    var doubleClickPinAction: PinDoubleClickAction = .resetZoom
    var rightClickCaptureAction: CaptureRightClickAction = .cancelOrReset
    var ocrAutoDetectLanguages: Bool = true
    var thumbnailSize: Double = 64

    init() {}

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        exportFormat = try c.decodeIfPresent(ScreenshotExportFormat.self, forKey: .exportFormat) ?? .png
        compressionQuality = try c.decodeIfPresent(Double.self, forKey: .compressionQuality) ?? 0.9
        exportScale = try c.decodeIfPresent(ScreenshotExportScale.self, forKey: .exportScale) ?? .native
        quickSaveDirectory = try c.decodeIfPresent(String.self, forKey: .quickSaveDirectory) ?? ""
        autoSaveEnabled = try c.decodeIfPresent(Bool.self, forKey: .autoSaveEnabled) ?? false
        autoSaveDirectory = try c.decodeIfPresent(String.self, forKey: .autoSaveDirectory) ?? ""
        filenameTemplate = try c.decodeIfPresent(String.self, forKey: .filenameTemplate) ?? "PulseDeck_{yyyy}-{MM}-{dd}_{HH}-{mm}-{ss}"
        showScreenshotMenuBarItem = try c.decodeIfPresent(Bool.self, forKey: .showScreenshotMenuBarItem) ?? true
        includeCursor = try c.decodeIfPresent(Bool.self, forKey: .includeCursor) ?? false
        freezeScreenOnCapture = try c.decodeIfPresent(Bool.self, forKey: .freezeScreenOnCapture) ?? true
        autoDetectWindows = try c.decodeIfPresent(Bool.self, forKey: .autoDetectWindows) ?? true
        captureDelaySeconds = try c.decodeIfPresent(Int.self, forKey: .captureDelaySeconds) ?? 0
        borderColorHex = try c.decodeIfPresent(String.self, forKey: .borderColorHex) ?? "#0A84FF"
        defaultPinOpacity = try c.decodeIfPresent(Double.self, forKey: .defaultPinOpacity) ?? 1.0
        showPinShadow = try c.decodeIfPresent(Bool.self, forKey: .showPinShadow) ?? true
        showPinBorder = try c.decodeIfPresent(Bool.self, forKey: .showPinBorder) ?? false
        persistPinnedImages = try c.decodeIfPresent(Bool.self, forKey: .persistPinnedImages) ?? true
        doubleClickPinAction = try c.decodeIfPresent(PinDoubleClickAction.self, forKey: .doubleClickPinAction) ?? .resetZoom
        rightClickCaptureAction = try c.decodeIfPresent(CaptureRightClickAction.self, forKey: .rightClickCaptureAction) ?? .cancelOrReset
        ocrAutoDetectLanguages = try c.decodeIfPresent(Bool.self, forKey: .ocrAutoDetectLanguages) ?? true
        thumbnailSize = try c.decodeIfPresent(Double.self, forKey: .thumbnailSize) ?? 64
    }

    var isValid: Bool {
        (0.1...1.0).contains(compressionQuality)
            && (0...30).contains(captureDelaySeconds)
            && (0.2...1.0).contains(defaultPinOpacity)
            && (32...256).contains(thumbnailSize)
            && filenameTemplate.count <= 160
            && PixelColor.parse(borderColorHex) != nil
    }

    static func load(from defaults: UserDefaults = .standard) -> ScreenshotPreferences {
        guard let data = defaults.data(forKey: defaultsKey),
              let decoded = try? JSONDecoder().decode(ScreenshotPreferences.self, from: data),
              decoded.isValid else {
            return ScreenshotPreferences()
        }
        return decoded
    }

    func save(to defaults: UserDefaults = .standard) {
        if let data = try? JSONEncoder().encode(self) {
            defaults.set(data, forKey: Self.defaultsKey)
        }
    }

    var resolvedQuickSaveDirectory: URL {
        if !quickSaveDirectory.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return URL(fileURLWithPath: (quickSaveDirectory as NSString).expandingTildeInPath, isDirectory: true)
        }
        return FileManager.default.urls(for: .desktopDirectory, in: .userDomainMask).first
            ?? FileManager.default.homeDirectoryForCurrentUser
    }

    var resolvedAutoSaveDirectory: URL {
        if !autoSaveDirectory.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return URL(fileURLWithPath: (autoSaveDirectory as NSString).expandingTildeInPath, isDirectory: true)
        }
        let pictures = FileManager.default.urls(for: .picturesDirectory, in: .userDomainMask).first
            ?? FileManager.default.homeDirectoryForCurrentUser
        return pictures.appendingPathComponent(AppBrand.displayName, isDirectory: true)
    }

    var borderColor: NSColor {
        PixelColor.parse(borderColorHex)?.nsColor ?? .controlAccentColor
    }
}

enum ScreenshotExporter {
    static func render(_ image: CGImage, scaleFactor: CGFloat, exportScale: ScreenshotExportScale) -> CGImage {
        guard exportScale == .logical1x, scaleFactor > 1.01 else { return image }
        let width = max(1, Int((CGFloat(image.width) / scaleFactor).rounded()))
        let height = max(1, Int((CGFloat(image.height) / scaleFactor).rounded()))
        let space = image.colorSpace.flatMap { $0.model == .rgb ? $0 : nil } ?? CGColorSpace(name: CGColorSpace.sRGB)!
        guard let context = CGContext(
            data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
            space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else { return image }
        context.interpolationQuality = .high
        context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        return context.makeImage() ?? image
    }

    static func encode(_ image: CGImage, format: ScreenshotExportFormat = .png,
                       quality: Double = 0.9, scaleFactor: CGFloat = 1,
                       exportScale: ScreenshotExportScale = .native) throws -> Data {
        let prepared = render(image, scaleFactor: scaleFactor, exportScale: exportScale)
        let data = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(data, format.utType.identifier as CFString, 1, nil) else {
            throw ImageTextRecognition.InvalidImage.encoding
        }
        var properties: [CFString: Any] = [:]
        if format.supportsQuality {
            properties[kCGImageDestinationLossyCompressionQuality] = max(0.1, min(1.0, quality))
        }
        CGImageDestinationAddImage(destination, prepared, properties.isEmpty ? nil : properties as CFDictionary)
        guard CGImageDestinationFinalize(destination) else {
            throw ImageTextRecognition.InvalidImage.encoding
        }
        return data as Data
    }

    static func filename(template: String, format: ScreenshotExportFormat,
                         pixelSize: CGSize, date: Date = Date()) -> String {
        let calendar = Calendar.current
        let components = calendar.dateComponents([.year, .month, .day, .hour, .minute, .second], from: date)
        let replacements: [(String, String)] = [
            ("{yyyy}", String(format: "%04d", components.year ?? 2026)),
            ("{MM}", String(format: "%02d", components.month ?? 1)),
            ("{dd}", String(format: "%02d", components.day ?? 1)),
            ("{HH}", String(format: "%02d", components.hour ?? 0)),
            ("{mm}", String(format: "%02d", components.minute ?? 0)),
            ("{ss}", String(format: "%02d", components.second ?? 0)),
            ("{w}", String(Int(pixelSize.width.rounded()))),
            ("{h}", String(Int(pixelSize.height.rounded())))
        ]
        var stem = template.trimmingCharacters(in: .whitespacesAndNewlines)
        if stem.isEmpty { stem = "PulseDeck_{yyyy}-{MM}-{dd}_{HH}-{mm}-{ss}" }
        for (token, value) in replacements {
            stem = stem.replacingOccurrences(of: token, with: value)
        }
        let invalid = CharacterSet(charactersIn: "/:\\\0")
        stem = stem.components(separatedBy: invalid).joined(separator: "-")
            .trimmingCharacters(in: CharacterSet(charactersIn: ". "))
        if stem.isEmpty { stem = "Screenshot" }
        return "\(stem).\(format.fileExtension)"
    }

    static func uniqueFileURL(in directory: URL, filename: String) -> URL {
        let files = FileManager.default
        let candidate = directory.appendingPathComponent(filename)
        guard files.fileExists(atPath: candidate.path) else { return candidate }
        let stem = candidate.deletingPathExtension().lastPathComponent
        let ext = candidate.pathExtension
        for index in 2...9999 {
            let next = directory.appendingPathComponent(ext.isEmpty ? "\(stem)-\(index)" : "\(stem)-\(index).\(ext)")
            if !files.fileExists(atPath: next.path) { return next }
        }
        return directory.appendingPathComponent("\(stem)-\(UUID().uuidString.prefix(8)).\(ext)")
    }

    @discardableResult
    static func write(_ image: CGImage, toDirectory directory: URL,
                      preferences: ScreenshotPreferences = .load(),
                      scaleFactor: CGFloat = 1, date: Date = Date()) throws -> URL {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let prepared = render(image, scaleFactor: scaleFactor, exportScale: preferences.exportScale)
        let name = filename(template: preferences.filenameTemplate, format: preferences.exportFormat,
                            pixelSize: CGSize(width: prepared.width, height: prepared.height), date: date)
        let url = uniqueFileURL(in: directory, filename: name)
        let data = try encode(prepared, format: preferences.exportFormat, quality: preferences.compressionQuality)
        try data.write(to: url, options: .atomic)
        return url
    }

    @discardableResult
    static func quickSave(_ image: CGImage, preferences: ScreenshotPreferences = .load(),
                          scaleFactor: CGFloat = 1, date: Date = Date()) throws -> URL {
        try write(image, toDirectory: preferences.resolvedQuickSaveDirectory,
                  preferences: preferences, scaleFactor: scaleFactor, date: date)
    }

    @discardableResult
    static func autoSaveIfEnabled(_ image: CGImage, preferences: ScreenshotPreferences = .load(),
                                  scaleFactor: CGFloat = 1, date: Date = Date()) -> URL? {
        guard preferences.autoSaveEnabled else { return nil }
        return try? write(image, toDirectory: preferences.resolvedAutoSaveDirectory,
                          preferences: preferences, scaleFactor: scaleFactor, date: date)
    }
}

@MainActor struct ScreenshotSettingsView: View {
    @ObservedObject var shortcuts: GlobalShortcuts
    @State private var prefs = ScreenshotPreferences.load()

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Group {
                Toggle("Show Screenshot icon in menu bar", isOn: binding(\.showScreenshotMenuBarItem))
                Toggle("Freeze screen while capturing", isOn: binding(\.freezeScreenOnCapture))
                Toggle("Auto-detect windows during capture", isOn: binding(\.autoDetectWindows))
                Toggle("Include mouse cursor in screenshots", isOn: binding(\.includeCursor))
                Picker("Capture delay", selection: binding(\.captureDelaySeconds)) {
                    Text("None").tag(0)
                    Text("3 seconds").tag(3)
                    Text("5 seconds").tag(5)
                    Text("10 seconds").tag(10)
                }
                Picker("Right-click during capture", selection: binding(\.rightClickCaptureAction)) {
                    ForEach(CaptureRightClickAction.allCases) { action in
                        Text(String(localized: action.title)).tag(action)
                    }
                }
            }

            Divider()

            Group {
                Picker("Export format", selection: binding(\.exportFormat)) {
                    ForEach(ScreenshotExportFormat.allCases) { format in
                        Text(format.title).tag(format)
                    }
                }
                if prefs.exportFormat.supportsQuality {
                    HStack {
                        Text("Compression quality")
                        Slider(value: binding(\.compressionQuality), in: 0.2...1.0, step: 0.05)
                        Text("\(Int((prefs.compressionQuality * 100).rounded()))%")
                            .monospacedDigit()
                            .frame(width: 40, alignment: .trailing)
                    }
                }
                Picker("Export resolution", selection: binding(\.exportScale)) {
                    ForEach(ScreenshotExportScale.allCases) { mode in
                        Text(String(localized: mode.title)).tag(mode)
                    }
                }
                HStack {
                    Text("Filename template")
                    TextField("PulseDeck_{yyyy}-{MM}-{dd}_{HH}-{mm}-{ss}", text: binding(\.filenameTemplate))
                        .textFieldStyle(.roundedBorder)
                }
                HStack {
                    Text("Quick Save folder")
                    Text(prefs.resolvedQuickSaveDirectory.path)
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .foregroundStyle(.secondary)
                    Spacer()
                    Button("Choose…") { pickFolder(for: \.quickSaveDirectory) }
                }
                Toggle("Auto-save screenshots on capture and copy", isOn: binding(\.autoSaveEnabled))
                if prefs.autoSaveEnabled {
                    HStack {
                        Text("Auto-save folder")
                        Text(prefs.resolvedAutoSaveDirectory.path)
                            .lineLimit(1)
                            .truncationMode(.middle)
                            .foregroundStyle(.secondary)
                        Spacer()
                        Button("Choose…") { pickFolder(for: \.autoSaveDirectory) }
                    }
                }
            }

            Divider()

            Group {
                Toggle("Keep pinned images across restarts", isOn: binding(\.persistPinnedImages))
                Toggle("Show shadow on pinned images", isOn: binding(\.showPinShadow))
                Toggle("Show border on pinned images", isOn: binding(\.showPinBorder))
                HStack {
                    Text("Default pin opacity")
                    Slider(value: binding(\.defaultPinOpacity), in: 0.2...1.0, step: 0.05)
                    Text("\(Int((prefs.defaultPinOpacity * 100).rounded()))%")
                        .monospacedDigit()
                        .frame(width: 40, alignment: .trailing)
                }
                Picker("Double-click pinned image", selection: binding(\.doubleClickPinAction)) {
                    ForEach(PinDoubleClickAction.allCases) { action in
                        Text(String(localized: action.title)).tag(action)
                    }
                }
                Toggle("Auto-detect OCR languages", isOn: binding(\.ocrAutoDetectLanguages))
            }

            Divider()

            VStack(alignment: .leading, spacing: 6) {
                Text("Screenshot shortcuts").font(.subheadline.weight(.semibold))
                ForEach(ShortcutTarget.screenshotTargets, id: \.self) { target in
                    HStack {
                        Text(LocalizedStringKey(target.name))
                        Spacer()
                        ShortcutRecorder(label: shortcuts.bindings[target.key]?.label,
                                         allowsBareF1: target.allowsFunctionKeysWithoutModifiers) { key in
                            shortcuts.set(key, for: target)
                        } onInvalid: {}
                            .fixedSize()
                        if shortcuts.bindings[target.key] != nil {
                            Button("Remove shortcut rule", systemImage: "trash") {
                                shortcuts.remove(target)
                            }
                            .labelStyle(.iconOnly)
                        }
                    }
                    if let error = shortcuts.errors[target] {
                        Text(LocalizedStringKey(error)).font(.caption).foregroundStyle(.secondary)
                    }
                }
            }
        }
        .onAppear { prefs = ScreenshotPreferences.load() }
    }

    private func binding<T>(_ keyPath: WritableKeyPath<ScreenshotPreferences, T>) -> Binding<T> {
        Binding(
            get: { prefs[keyPath: keyPath] },
            set: { value in
                prefs[keyPath: keyPath] = value
                if prefs.isValid { prefs.save() }
            }
        )
    }

    private func pickFolder(for keyPath: WritableKeyPath<ScreenshotPreferences, String>) {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        panel.canCreateDirectories = true
        if panel.runModal() == .OK, let url = panel.url {
            prefs[keyPath: keyPath] = url.path
            prefs.save()
        }
    }
}
