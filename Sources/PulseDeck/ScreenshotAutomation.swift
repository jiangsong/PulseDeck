import AppKit
import Foundation

struct SnipCommandOptions: Codable, Equatable {
    var fullscreen: Bool = false
    var repeatLast: Bool = false
    var delaySeconds: Int? = nil
    var aspectRaw: String? = nil
    var hold: Bool = false
    var outputPaths: [String] = []
    var outputClipboard: Bool = false
    var outputOCRClipboard: Bool = false
    var outputPin: Bool = false
    var blockTimeout: Double? = nil

    var aspect: CaptureAspect? {
        aspectRaw.flatMap(CaptureAspect.init(rawValue:))
    }

    var hasExplicitOutput: Bool {
        !outputPaths.isEmpty || outputClipboard || outputOCRClipboard || outputPin
    }
}

enum ScreenshotCommand: Codable, Equatable {
    case snip(SnipCommandOptions)
    case paste
    case togglePins
    case managePins

    static func parse(arguments: [String]) -> ScreenshotCommand? {
        guard let subcommand = arguments.first?.lowercased() else { return nil }
        let rest = Array(arguments.dropFirst())
        switch subcommand {
        case "paste":
            return .paste
        case "toggle-pins", "toggle":
            return .togglePins
        case "pins", "manage-pins":
            return .managePins
        case "snip":
            var options = SnipCommandOptions()
            var index = 0
            while index < rest.count {
                let arg = rest[index]
                switch arg {
                case "--fullscreen", "--active-screen":
                    options.fullscreen = true
                case "--repeat":
                    options.repeatLast = true
                case "--hold":
                    options.hold = true
                case "--ocr":
                    options.outputOCRClipboard = true
                case "--pin":
                    options.outputPin = true
                case "--delay", "-d":
                    if index + 1 < rest.count, let value = Int(rest[index + 1]), value >= 0 {
                        options.delaySeconds = value
                        index += 1
                    }
                case "--ratio":
                    if index + 1 < rest.count {
                        options.aspectRaw = rest[index + 1]
                        index += 1
                    }
                case "-o", "--output":
                    if index + 1 < rest.count {
                        let destinations = rest[index + 1].split(separator: ";").map { String($0).trimmingCharacters(in: .whitespaces) }
                        for dest in destinations where !dest.isEmpty {
                            switch dest.lowercased() {
                            case "clipboard": options.outputClipboard = true
                            case "ocr_clipboard", "ocr": options.outputOCRClipboard = true
                            case "pin": options.outputPin = true
                            case "no-auto-save", "silent": break
                            default: options.outputPaths.append((dest as NSString).expandingTildeInPath)
                            }
                        }
                        index += 1
                    }
                case "--block":
                    if index + 1 < rest.count, let seconds = Double(rest[index + 1]), seconds > 0 {
                        options.blockTimeout = seconds
                        index += 1
                    } else {
                        options.blockTimeout = 120
                    }
                default:
                    break
                }
                index += 1
            }
            return .snip(options)
        default:
            return nil
        }
    }

    static func parse(url: URL) -> ScreenshotCommand? {
        guard AppBrand.supports(urlScheme: url.scheme) else { return nil }
        let host = (url.host ?? "").lowercased()
        let query = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
        let params = Dictionary(query.compactMap { item in item.value.map { (item.name.lowercased(), $0) } },
                                uniquingKeysWith: { _, latest in latest })
        switch host {
        case "paste": return .paste
        case "toggle-pins", "toggle": return .togglePins
        case "pins": return .managePins
        case "ocr":
            var options = SnipCommandOptions()
            options.outputOCRClipboard = true
            return .snip(options)
        case "snip":
            var options = SnipCommandOptions()
            options.fullscreen = params["fullscreen"] == "1" || params["fullscreen"] == "true"
            options.repeatLast = params["repeat"] == "1" || params["repeat"] == "true"
            options.hold = params["hold"] == "1" || params["hold"] == "true"
            options.aspectRaw = params["ratio"]
            if let delay = params["delay"].flatMap(Int.init), delay >= 0 { options.delaySeconds = delay }
            if params["ocr"] == "1" || params["ocr"] == "true" { options.outputOCRClipboard = true }
            if params["clipboard"] == "1" || params["clipboard"] == "true" { options.outputClipboard = true }
            if params["pin"] == "1" || params["pin"] == "true" { options.outputPin = true }
            if let out = params["output"], !out.isEmpty {
                options.outputPaths.append((out as NSString).expandingTildeInPath)
            }
            return .snip(options)
        default:
            return nil
        }
    }
}

struct ScreenshotCommandEnvelope: Codable {
    let requestID: UUID
    let command: ScreenshotCommand
    let replyFilePath: String?
}

struct ScreenshotCommandReply: Codable {
    let ok: Bool
    let message: String?
}

enum ScreenshotAutomation {
    static let commandNotification = Notification.Name("local.pulsedeck.monitor.screenshot-command")

    private static var ipcDirectory: URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("PulseDeck.IPC.\(getuid())", isDirectory: true)
    }

    static func sendFromCLI(_ command: ScreenshotCommand) -> Int32 {
        let requestID = UUID()
        var replyURL: URL?
        let blockTimeout: Double? = {
            if case let .snip(opts) = command { return opts.blockTimeout }
            return nil
        }()

        do {
            try FileManager.default.createDirectory(at: ipcDirectory, withIntermediateDirectories: true,
                                                    attributes: [.posixPermissions: 0o700])
            let reqURL = ipcDirectory.appendingPathComponent("req-\(requestID.uuidString).json")
            if blockTimeout != nil {
                replyURL = ipcDirectory.appendingPathComponent("reply-\(requestID.uuidString).json")
            }
            let envelope = ScreenshotCommandEnvelope(requestID: requestID, command: command,
                                                     replyFilePath: replyURL?.path)
            let data = try JSONEncoder().encode(envelope)
            try data.write(to: reqURL, options: .atomic)

            DistributedNotificationCenter.default().postNotificationName(
                commandNotification,
                object: ApplicationInstance.user,
                userInfo: ["requestPath": reqURL.path],
                deliverImmediately: true
            )

            guard let replyURL, let timeout = blockTimeout else {
                return EXIT_SUCCESS
            }
            let deadline = Date().addingTimeInterval(timeout)
            while Date() < deadline {
                if let replyData = try? Data(contentsOf: replyURL),
                   let reply = try? JSONDecoder().decode(ScreenshotCommandReply.self, from: replyData) {
                    try? FileManager.default.removeItem(at: replyURL)
                    if let message = reply.message, !message.isEmpty {
                        FileHandle.standardError.write(Data("\(message)\n".utf8))
                    }
                    return reply.ok ? EXIT_SUCCESS : EXIT_FAILURE
                }
                Thread.sleep(forTimeInterval: 0.05)
            }
            try? FileManager.default.removeItem(at: replyURL)
            FileHandle.standardError.write(Data("PulseDeck screenshot command timed out.\n".utf8))
            return EXIT_FAILURE
        } catch {
            FileHandle.standardError.write(Data("PulseDeck CLI error: \(error.localizedDescription)\n".utf8))
            return EXIT_FAILURE
        }
    }

    @MainActor static func handleNotification(_ notification: Notification) {
        guard let path = notification.userInfo?["requestPath"] as? String else { return }
        let url = URL(fileURLWithPath: path)
        guard let data = try? Data(contentsOf: url),
              let envelope = try? JSONDecoder().decode(ScreenshotCommandEnvelope.self, from: data) else {
            return
        }
        try? FileManager.default.removeItem(at: url)
        execute(envelope.command, replyPath: envelope.replyFilePath)
    }

    @MainActor static func execute(_ command: ScreenshotCommand, replyPath: String? = nil) {
        func sendReply(ok: Bool, message: String? = nil) {
            guard let replyPath else { return }
            let reply = ScreenshotCommandReply(ok: ok, message: message)
            if let data = try? JSONEncoder().encode(reply) {
                try? data.write(to: URL(fileURLWithPath: replyPath), options: .atomic)
            }
        }

        switch command {
        case .paste:
            let ok = ScreenshotWindows.shared.pasteFromClipboard()
            sendReply(ok: ok, message: ok ? nil : "Clipboard has no pasteable content.")
        case .togglePins:
            ScreenshotWindows.shared.toggleAllPinsVisibility()
            sendReply(ok: true)
        case .managePins:
            ScreenshotWindows.shared.showPinManager()
            sendReply(ok: true)
        case let .snip(options):
            let repeatRegion = options.repeatLast ? ScreenshotWindows.shared.lastRegion : nil
            let defaultAction: CaptureCompletionAction
            if options.hold { defaultAction = .edit }
            else if options.outputOCRClipboard && !options.hasExplicitOutput { defaultAction = .ocrClipboard }
            else if options.outputPin { defaultAction = .pin }
            else { defaultAction = .preview }

            ImageTextWindow.shared.capture(
                aspect: options.aspect,
                repeating: repeatRegion,
                fullscreen: options.fullscreen,
                defaultAction: defaultAction,
                delaySeconds: options.delaySeconds
            ) { result in
                switch result {
                case .failure(let error):
                    sendReply(ok: false, message: error.localizedDescription)
                case .success(nil):
                    sendReply(ok: true)
                case .success(let screenshot?):
                    Task { @MainActor in
                        if options.hold || !options.hasExplicitOutput {
                            ScreenshotWindows.shared.show(screenshot)
                        }
                        var writeError: Error?
                        for path in options.outputPaths {
                            do {
                                let url = URL(fileURLWithPath: path)
                                try FileManager.default.createDirectory(at: url.deletingLastPathComponent(),
                                                                        withIntermediateDirectories: true)
                                let ext = url.pathExtension.lowercased()
                                let format: ScreenshotExportFormat = {
                                    switch ext {
                                    case "jpg", "jpeg": return .jpeg
                                    case "tif", "tiff": return .tiff
                                    case "heic": return .heic
                                    default: return .png
                                    }
                                }()
                                let data = try ScreenshotExporter.encode(screenshot.image, format: format)
                                try data.write(to: url, options: .atomic)
                            } catch {
                                writeError = error
                            }
                        }
                        if options.outputClipboard, let png = try? ImageTextRecognition.pngData(from: screenshot.image) {
                            NSPasteboard.general.clearContents()
                            NSPasteboard.general.setData(png, forType: .png)
                        }
                        if options.outputOCRClipboard {
                            await ImageTextWindow.shared.performDirectOCRToClipboard(image: screenshot.image)
                        }
                        if options.outputPin && !options.hold {
                            ScreenshotWindows.shared.pin(screenshot.image, on: NSScreen.main, frame: screenshot.frame)
                        }
                        sendReply(ok: writeError == nil, message: writeError?.localizedDescription)
                    }
                }
            }
        }
    }
}
