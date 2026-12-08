import AppKit
import SwiftUI
import UniformTypeIdentifiers

@MainActor final class ImageTextWindow: NSObject, ObservableObject, NSWindowDelegate {
    static let shared = ImageTextWindow()

    enum Work: Equatable {
        case capture, recognition
    }

    private var window: NSWindow?
    private var task: Task<Void, Never>?
    private var assistantRequest = UUID()
    @Published private(set) var work: Work?
    @Published private(set) var result: ImageTextResult?
    @Published private(set) var resultID = UUID()
    @Published var text = ""
    @Published private(set) var message: String?
    var onBeginCapture: (() -> Void)?

    func show() {
        if window == nil {
            let panel = NSWindow(contentViewController: NSHostingController(rootView: ImageTextView(tool: self)))
            panel.title = String(localized: "Screenshot and Translation")
            panel.styleMask = [.titled, .closable, .miniaturizable, .resizable]
            panel.setContentSize(NSSize(width: 790, height: 510))
            panel.minSize = NSSize(width: 670, height: 430)
            panel.isReleasedWhenClosed = false
            panel.collectionBehavior = [.moveToActiveSpace, .fullScreenAuxiliary]
            panel.delegate = self
            panel.setFrameAutosaveName("PulseDeck.ImageText")
            panel.center()
            window = panel
        }
        if let window { PanelAppearance.apply(to: window) }
        NSApp.activate(ignoringOtherApps: true)
        window?.makeKeyAndOrderFront(nil)
    }

    func capture(aspect: CaptureAspect? = nil,
                 repeating previousRegion: ScreenRegion? = nil,
                 fullscreen: Bool = false,
                 defaultAction: CaptureCompletionAction = .preview,
                 delaySeconds: Int? = nil,
                 onFinish: ((Result<CapturedScreenshot?, Error>) -> Void)? = nil) {
        guard task == nil else {
            if work == .capture { cancelWork() }
            else { show() }
            return
        }
        let restoreOnCancel = window?.isVisible == true
        onBeginCapture?()
        window?.orderOut(nil)
        message = nil
        work = .capture
        task = Task {
            defer {
                work = nil
                task = nil
            }
            do {
                let screenshot: CapturedScreenshot?
                if fullscreen {
                    screenshot = try await ScreenRegionCapture.captureFullScreen(action: defaultAction)
                } else if let previousRegion {
                    screenshot = try await ScreenRegionCapture.repeatCapture(previousRegion, action: defaultAction)
                } else {
                    screenshot = try await ScreenRegionCapture.capture(
                        aspect: aspect,
                        defaultAction: defaultAction,
                        delaySeconds: delaySeconds
                    )
                }
                try Task.checkCancellation()
                if let screenshot {
                    if let onFinish {
                        onFinish(.success(screenshot))
                    } else {
                        ScreenshotWindows.shared.show(screenshot)
                    }
                } else {
                    onFinish?(.success(nil))
                }
            } catch is CancellationError {
                onFinish?(.failure(CancellationError()))
                if restoreOnCancel { show() }
            } catch {
                guard !Task.isCancelled else { return }
                onFinish?(.failure(error))
                message = error.localizedDescription
                show()
            }
        }
    }

    func captureOCRToClipboard() {
        capture(defaultAction: .ocrClipboard)
    }

    func captureFullScreen() {
        capture(fullscreen: true)
    }

    func performDirectOCRToClipboard(image: CGImage) async {
        do {
            let recognized = try await ImageTextRecognition.recognize(.bitmap(image))
            let trimmed = recognized.text.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(trimmed, forType: .string)
            } else {
                showAssistant(for: image, text: nil)
            }
        } catch {
            message = error.localizedDescription
            show()
        }
    }

    func showAssistant(for image: CGImage, text: String?) {
        cancelWork()
        let request = assistantRequest
        show()
        guard let text, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            if let previousTask = task {
                Task { [weak self] in
                    await previousTask.value
                    guard let self, assistantRequest == request else { return }
                    recognize(.bitmap(image))
                }
            } else {
                recognize(.bitmap(image))
            }
            return
        }
        apply(ImageTextResult(image: image, preview: image, text: text, recognitionError: nil))
    }

    func openImage() {
        guard task == nil, let window else { return }
        let picker = NSOpenPanel()
        picker.allowedContentTypes = [.image]
        picker.allowsMultipleSelection = false
        picker.beginSheetModal(for: window) { [weak self] response in
            guard response == .OK, let url = picker.url else { return }
            self?.recognize(.file(url))
        }
    }

    func pasteImage() {
        guard task == nil else { return }
        let pasteboard = NSPasteboard.general
        let types = [NSPasteboard.PasteboardType.png, .tiff, .init(UTType.jpeg.identifier), .init(UTType.heic.identifier)]
        if let data = types.lazy.compactMap({ pasteboard.data(forType: $0) }).first {
            recognize(.data(data))
            return
        }
        if let files = pasteboard.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL],
           let image = files.first(where: { UTType(filenameExtension: $0.pathExtension)?.conforms(to: .image) == true }) {
            recognize(.file(image))
            return
        }
        message = String(localized: "The clipboard does not contain an image.")
    }

    func cancelWork() {
        assistantRequest = UUID()
        task?.cancel()
    }

    func windowWillClose(_ notification: Notification) {
        cancelWork()
    }

    func copyImage() {
        guard let result else { return }
        Task {
            do {
                let data = try await Task.detached { try result.pngData() }.value
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setData(data, forType: .png)
            } catch {
                message = error.localizedDescription
            }
        }
    }

    func saveImage() {
        guard let result, let window else { return }
        let prefs = ScreenshotPreferences.load()
        let picker = NSSavePanel()
        picker.allowedContentTypes = ScreenshotExportFormat.allCases.map(\.utType)
        picker.nameFieldStringValue = ScreenshotExporter.filename(
            template: prefs.filenameTemplate, format: prefs.exportFormat,
            pixelSize: CGSize(width: result.image.width, height: result.image.height)
        )
        picker.beginSheetModal(for: window) { [weak self] response in
            guard response == .OK, let url = picker.url else { return }
            let ext = url.pathExtension.lowercased()
            let format: ScreenshotExportFormat = {
                switch ext {
                case "jpg", "jpeg": return .jpeg
                case "tif", "tiff": return .tiff
                case "heic": return .heic
                default: return .png
                }
            }()
            Task {
                do {
                    let data = try await Task.detached {
                        try ScreenshotExporter.encode(result.image, format: format, quality: prefs.compressionQuality)
                    }.value
                    try data.write(to: url, options: .atomic)
                } catch {
                    self?.message = error.localizedDescription
                }
            }
        }
    }

    func pinImage() {
        guard let result else { return }
        ScreenshotWindows.shared.pin(result.image, on: window?.screen)
    }

    private func recognize(_ input: ImageTextInput) {
        guard task == nil else { return }
        message = nil
        work = .recognition
        task = Task {
            defer {
                work = nil
                task = nil
            }
            do {
                let recognized = try await ImageTextRecognition.recognize(input)
                try Task.checkCancellation()
                apply(recognized)
            } catch {
                guard !Task.isCancelled else { return }
                message = error.localizedDescription
            }
        }
    }

    private func apply(_ recognized: ImageTextResult) {
        result = recognized
        text = recognized.text
        resultID = UUID()
        message = recognized.recognitionError
    }
}

private struct ImageTextView: View {
    @ObservedObject var tool: ImageTextWindow

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            controls
            if let work = tool.work {
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text(work == .capture ? "Waiting for screenshot…" : "Recognizing text…")
                        .foregroundStyle(.secondary)
                    Button("Cancel", action: tool.cancelWork)
                }
            }
            if let message = tool.message {
                Label(message, systemImage: "exclamationmark.circle")
                    .foregroundStyle(.orange)
                    .textSelection(.enabled)
            }
            if let result = tool.result {
                HStack(alignment: .top, spacing: 14) {
                    preview(result)
                    resultEditor
                        .frame(minWidth: 320, maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
                }
            } else if tool.work == nil {
                Text("No image selected")
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                Spacer()
            }
        }
        .padding(16)
        .frame(minWidth: 630, minHeight: tool.result == nil ? 145 : 390, alignment: .topLeading)
    }

    private var controls: some View {
        HStack(spacing: 10) {
            Button(action: { tool.capture() }) { Label("Capture", systemImage: "viewfinder") }
                .buttonStyle(.borderedProminent)
            Button("Open Image…", action: tool.openImage)
            Button("Paste Image", action: tool.pasteImage)
            Spacer()
        }
        .disabled(tool.work != nil)
    }

    private func preview(_ result: ImageTextResult) -> some View {
        VStack(alignment: .trailing, spacing: 8) {
            Menu("Image Actions") {
                Button("Copy Image", action: tool.copyImage)
                Button("Save As…", action: tool.saveImage)
                Button("Pin Image", action: tool.pinImage)
            }
            .fixedSize()
            Image(decorative: result.preview, scale: 1)
                .resizable()
                .scaledToFit()
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(.quaternary, in: RoundedRectangle(cornerRadius: 8))
                .accessibilityLabel("Source image")
        }
    }

    private var resultEditor: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("Recognized Text").font(.headline)
                Spacer()
                CopyImageTextButton(title: "Copy Text", text: tool.text)
            }
            if tool.result?.text.isEmpty == true, tool.text.isEmpty {
                Text("No text was recognized.").foregroundStyle(.secondary)
            }
            TextEditor(text: $tool.text)
                .accessibilityLabel("Recognized Text")
                .font(.body)
                .frame(minHeight: 75)
                .border(.quaternary)
            Divider()
            translation
                .id(tool.resultID)
        }
    }

    @ViewBuilder private var translation: some View {
        if #available(macOS 15.0, *) {
            ImageTranslationView(source: tool.text)
        } else if #available(macOS 14.4, *) {
            ImageTranslationPopover(source: tool.text)
        } else {
            Text("Translation requires macOS 14.4 or later.")
                .foregroundStyle(.secondary)
        }
    }
}

struct CopyImageTextButton: View {
    let title: LocalizedStringKey
    let text: String

    var body: some View {
        Button(title) {
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(text, forType: .string)
        }
        .disabled(text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
    }
}
