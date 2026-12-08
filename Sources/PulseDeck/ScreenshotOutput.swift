import AppKit
import SwiftUI
import Vision

enum ScreenshotClipboard {
    @MainActor static func copyFile(_ image: CGImage) async throws {
        let pasteboard = NSPasteboard.general
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("PulseDeck.ClipboardFiles", isDirectory: true)
        let activeURL = pasteboard.string(forType: .fileURL).flatMap(URL.init(string:))
        let filename = String(localized: "Screenshot.png")
        let url = try await Task.detached {
            try stageFile(image, filename: filename, at: root, keeping: activeURL)
        }.value
        do {
            try Task.checkCancellation()
        } catch {
            try? FileManager.default.removeItem(at: url.deletingLastPathComponent())
            throw error
        }
        pasteboard.clearContents()
        guard pasteboard.writeObjects([url as NSURL]) else {
            try? FileManager.default.removeItem(at: url.deletingLastPathComponent())
            throw CocoaError(.fileWriteUnknown)
        }
    }

    static func stageFile(_ image: CGImage, filename: String, at root: URL, keeping activeURL: URL?) throws -> URL {
        let files = FileManager.default
        let privateDirectory: [FileAttributeKey: Any] = [.posixPermissions: 0o700]
        try files.createDirectory(at: root, withIntermediateDirectories: true, attributes: privateDirectory)
        let activeDirectory = activeURL?.deletingLastPathComponent().standardizedFileURL
        if let existing = try? files.contentsOfDirectory(at: root, includingPropertiesForKeys: [.creationDateKey]) {
            let cutoff = Date().addingTimeInterval(-86_400)
            for entry in existing where UUID(uuidString: entry.lastPathComponent) != nil && entry.standardizedFileURL != activeDirectory {
                if let created = try? entry.resourceValues(forKeys: [.creationDateKey]).creationDate, created < cutoff {
                    try? files.removeItem(at: entry)
                }
            }
        }
        let directory = root.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try files.createDirectory(at: directory, withIntermediateDirectories: false, attributes: privateDirectory)
        let file = directory.appendingPathComponent(filename)
        do {
            try ImageTextRecognition.pngData(from: image).write(to: file, options: .atomic)
            return file
        } catch {
            try? files.removeItem(at: directory)
            throw error
        }
    }
}

struct ScreenshotCode: Hashable, Sendable {
    let format: String
    let contents: String

    var webURL: URL? {
        let value = contents.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let parts = URLComponents(string: value), let scheme = parts.scheme?.lowercased(),
              ["http", "https"].contains(scheme), let host = parts.host, !host.isEmpty,
              parts.user == nil, parts.password == nil else { return nil }
        return parts.url
    }
}

enum ScreenshotCodes {
    static func recognize(in image: CGImage) async throws -> [ScreenshotCode] {
        try await Task.detached(priority: .userInitiated) {
            let request = VNDetectBarcodesRequest()
            try VNImageRequestHandler(cgImage: image, orientation: .up).perform([request])
            var seen: Set<ScreenshotCode> = []
            return (request.results ?? [])
                .sorted {
                    let firstRow = Int($0.boundingBox.midY * 25), secondRow = Int($1.boundingBox.midY * 25)
                    return firstRow == secondRow ? $0.boundingBox.midX < $1.boundingBox.midX : firstRow > secondRow
                }
                .compactMap { observation -> ScreenshotCode? in
                    guard let text = observation.payloadStringValue, !text.isEmpty else { return nil }
                    let format = observation.symbology.rawValue.replacingOccurrences(of: "VNBarcodeSymbology", with: "")
                    let code = ScreenshotCode(format: format, contents: text)
                    return seen.insert(code).inserted ? code : nil
                }
        }.value
    }
}

@MainActor enum ScreenshotCodePanel {
    static func present(_ codes: [ScreenshotCode], on parent: NSWindow) {
        guard parent.attachedSheet == nil else { return }
        let sheet = NSPanel(contentRect: .zero, styleMask: [.titled], backing: .buffered, defer: false)
        sheet.title = String(localized: "QR Codes and Barcodes")
        sheet.contentViewController = NSHostingController(rootView: ScreenshotCodeView(codes: codes) { [weak parent, weak sheet] in
            if let sheet { parent?.endSheet(sheet) }
        })
        sheet.setContentSize(NSSize(width: 520, height: 300))
        parent.beginSheet(sheet)
    }
}

@MainActor private struct ScreenshotCodeView: View {
    let codes: [ScreenshotCode]
    let close: () -> Void
    @State private var selection = 0

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            if codes.isEmpty {
                Text("No QR codes or barcodes found.")
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                let code = codes[selection]
                if codes.count > 1 {
                    Picker("Detected Code", selection: $selection) {
                        ForEach(codes.indices, id: \.self) { index in
                            Text("\(index + 1) · \(codes[index].format)").tag(index)
                        }
                    }
                } else {
                    Text(code.format).font(.headline)
                }
                ScrollView {
                    Text(code.contents)
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(10)
                }
                .background(.quaternary, in: RoundedRectangle(cornerRadius: 6))
                HStack {
                    Button("Copy Code Contents") {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(code.contents, forType: .string)
                    }
                    if let url = code.webURL {
                        Button("Open Code Link") { NSWorkspace.shared.open(url) }
                    }
                }
            }
            HStack {
                Spacer()
                Button("Close", action: close).keyboardShortcut(.cancelAction)
            }
        }
        .padding(16)
    }
}
