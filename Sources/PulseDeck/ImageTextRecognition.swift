import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers
import Vision

enum ImageTextInput: Sendable {
    case bitmap(CGImage)
    case data(Data)
    case file(URL)
}

struct ImageTextResult: Sendable {
    let image: CGImage
    let preview: CGImage
    let text: String
    let recognitionError: String?

    func pngData() throws -> Data {
        try ImageTextRecognition.pngData(from: image)
    }
}

enum ImageTextRecognition {
    static func pngData(from image: CGImage) throws -> Data {
        let data = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(data, UTType.png.identifier as CFString, 1, nil) else {
            throw ImageTextRecognition.InvalidImage.encoding
        }
        CGImageDestinationAddImage(destination, image, nil)
        guard CGImageDestinationFinalize(destination) else { throw ImageTextRecognition.InvalidImage.encoding }
        return data as Data
    }

    enum InvalidImage: LocalizedError {
        case unreadable, encoding

        var errorDescription: String? {
            switch self {
            case .unreadable: return String(localized: "This image could not be opened.")
            case .encoding: return String(localized: "This image could not be encoded as PNG.")
            }
        }
    }

    static func recognize(_ input: ImageTextInput, autoDetectLanguages: Bool? = nil) async throws -> ImageTextResult {
        let autoDetect = autoDetectLanguages ?? ScreenshotPreferences.load().ocrAutoDetectLanguages
        let worker = Task.detached(priority: .userInitiated) {
            try recognizeImage(input, autoDetectLanguages: autoDetect)
        }
        return try await withTaskCancellationHandler {
            try await worker.value
        } onCancel: {
            worker.cancel()
        }
    }

    private static func recognizeImage(_ input: ImageTextInput, autoDetectLanguages: Bool) throws -> ImageTextResult {
        try Task.checkCancellation()
        let source: CGImageSource?
        let options = [kCGImageSourceShouldCache: false] as CFDictionary
        switch input {
        case .bitmap(let bitmap):
            return try recognizeBitmap(bitmap, preview: bitmap, autoDetectLanguages: autoDetectLanguages)
        case .data(let data):
            source = CGImageSourceCreateWithData(data as CFData, options)
        case .file(let url):
            source = CGImageSourceCreateWithURL(url as CFURL, options)
        }
        guard let source, let bitmap = CGImageSourceCreateImageAtIndex(source, 0, options) else {
            throw InvalidImage.unreadable
        }
        let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any]
        let orientation = (properties?[kCGImagePropertyOrientation] as? UInt32)
            .flatMap(CGImagePropertyOrientation.init(rawValue:)) ?? .up
        let largestDimension = max(bitmap.width, bitmap.height)
        let image: CGImage
        if orientation == .up {
            image = bitmap
        } else {
            guard let upright = thumbnail(source, maxSize: largestDimension) else { throw InvalidImage.unreadable }
            image = upright
        }
        let preview = largestDimension > 1200 ? thumbnail(source, maxSize: 1200) ?? image : image
        return try recognizeBitmap(image, preview: preview, autoDetectLanguages: autoDetectLanguages)
    }

    private static func recognizeBitmap(_ image: CGImage, preview: CGImage, autoDetectLanguages: Bool) throws -> ImageTextResult {
        do {
            let text = try extractText(from: image, autoDetectLanguages: autoDetectLanguages)
            try Task.checkCancellation()
            return ImageTextResult(image: image, preview: preview, text: text, recognitionError: nil)
        } catch {
            try Task.checkCancellation()
            return ImageTextResult(image: image, preview: preview, text: "", recognitionError: error.localizedDescription)
        }
    }

    private static func extractText(from image: CGImage, autoDetectLanguages: Bool) throws -> String {
        let request = VNRecognizeTextRequest()
        request.recognitionLevel = .accurate
        request.usesLanguageCorrection = true
        let supported = Set(try request.supportedRecognitionLanguages())
        if autoDetectLanguages {
            request.automaticallyDetectsLanguage = true
            let preferred = ["zh-Hans", "zh-Hant", "en-US", "ja-JP", "ko-KR", "fr-FR", "de-DE", "es-ES"]
                .filter(supported.contains)
            if !preferred.isEmpty { request.recognitionLanguages = preferred }
        } else {
            let languages = ["zh-Hans", "zh-Hant", "en-US"].filter(supported.contains)
            if !languages.isEmpty { request.recognitionLanguages = languages }
        }
        try VNImageRequestHandler(cgImage: image, orientation: .up).perform([request])
        return (request.results ?? []).compactMap { $0.topCandidates(1).first?.string }.joined(separator: "\n")
    }

    private static func thumbnail(_ source: CGImageSource, maxSize: Int) -> CGImage? {
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: maxSize
        ]
        return CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary)
    }
}
