import AppKit
import ImageIO
import UserNotifications

public enum NotificationPermission: Int32, Sendable {
    case ready = 0
    case unavailable = 1
    case denied = 2
    case styleMismatch = 3
    case requestable = 4

    public static func evaluate(authorization: UNAuthorizationStatus, alerts: UNNotificationSetting,
                                style: UNAlertStyle, expectedStyle: UNAlertStyle) -> Self {
        switch authorization {
        case .notDetermined: return .requestable
        case .denied: return .denied
        case .authorized, .provisional:
            return alerts == .enabled && style == expectedStyle ? .ready : .styleMismatch
        default: return .unavailable
        }
    }

    public static func current(expectedStyle: UNAlertStyle) async -> Self {
        let settings = await UNUserNotificationCenter.current().notificationSettings()
        return evaluate(authorization: settings.authorizationStatus, alerts: settings.alertSetting,
                        style: settings.alertStyle, expectedStyle: expectedStyle)
    }

    public static func request(expectedStyle: UNAlertStyle) async -> Self {
        do {
            let granted = try await UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound])
            guard granted else { return .denied }
            return await current(expectedStyle: expectedStyle)
        } catch {
            return .unavailable
        }
    }
}

public struct NotificationMessage: Codable, Sendable {
    public let title: String
    public let body: String
    public let detailsURL: URL?
    public let identifier: String?

    public init(title: String, body: String, detailsURL: URL? = nil, identifier: String? = nil) {
        self.title = title
        self.body = body
        self.detailsURL = detailsURL
        self.identifier = identifier
    }

    public static func decode(_ data: Data) throws -> Self {
        let decoder = JSONDecoder()
        if let legacy = try? decoder.decode([String].self, from: data), legacy.count == 2 {
            return Self(title: legacy[0], body: legacy[1])
        }
        return try decoder.decode(Self.self, from: data)
    }

    public func request(attachment: UNNotificationAttachment? = nil) -> UNNotificationRequest {
        let content = UNMutableNotificationContent()
        content.title = title
        content.body = body
        content.sound = .default
        if let detailsURL, WeatherAlertLink.validated(detailsURL.absoluteString) != nil {
            content.userInfo[WeatherAlertLink.payloadKey] = detailsURL.absoluteString
        }
        if detailsURL == WeatherAlertLink.accuWeather, let attachment {
            content.userInfo[WeatherAlertLink.attributionKey] = true
            content.attachments = [attachment]
        }
        if detailsURL == WeatherAlertLink.willyWeatherBureau, let attachment {
            content.userInfo[WeatherAlertLink.willyWeatherAttributionKey] = true
            content.attachments = [attachment]
        }
        return UNNotificationRequest(identifier: identifier ?? UUID().uuidString, content: content, trigger: nil)
    }

    public func deliver(to center: UNUserNotificationCenter) async throws {
        let attribution: String
        switch detailsURL {
        case WeatherAlertLink.accuWeather: attribution = "AccuWeather"
        case WeatherAlertLink.willyWeatherBureau: attribution = "WillyWeather"
        default:
            try await center.add(request())
            return
        }
        let files = FileManager.default
        let staging = files.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try files.createDirectory(at: staging, withIntermediateDirectories: false,
                                  attributes: [.posixPermissions: 0o700])
        defer { try? files.removeItem(at: staging) }
        let copy = staging.appendingPathComponent("\(attribution).png")
        if detailsURL == WeatherAlertLink.willyWeatherBureau {
            try Self.writeWillyWeatherAttribution(to: copy)
        } else {
            guard let logo = Bundle.main.url(forResource: "Logo", withExtension: "png", subdirectory: "AccuWeather") else {
                throw CocoaError(.fileNoSuchFile)
            }
            try files.copyItem(at: logo, to: copy)
        }
        let attachment = try UNNotificationAttachment(identifier: attribution, url: copy)
        try await center.add(request(attachment: attachment))
    }

    static func writeWillyWeatherAttribution(to file: URL) throws {
        func logo(_ name: String) throws -> CGImage {
            guard let url = Bundle.main.url(forResource: name, withExtension: "png", subdirectory: "WillyWeather"),
                  let source = CGImageSourceCreateWithURL(url as CFURL, nil),
                  let image = CGImageSourceCreateImageAtIndex(source, 0, nil) else {
                throw CocoaError(.fileReadCorruptFile)
            }
            return image
        }

        guard let context = CGContext(data: nil, width: 320, height: 160, bitsPerComponent: 8,
                                      bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                                      bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else {
            throw CocoaError(.fileWriteUnknown)
        }
        func draw(_ image: CGImage, background: CGFloat, y: CGFloat) {
            context.setFillColor(gray: background, alpha: 1)
            context.fill(CGRect(x: 0, y: y, width: 320, height: 80))
            let scale = min(288 / CGFloat(image.width), 56 / CGFloat(image.height))
            let width = CGFloat(image.width) * scale
            let height = CGFloat(image.height) * scale
            context.draw(image, in: CGRect(x: (320 - width) / 2, y: y + (80 - height) / 2,
                                           width: width, height: height))
        }
        draw(try logo("WillyWeather"), background: 0, y: 80)
        draw(try logo("BureauOfMeteorology"), background: 1, y: 0)
        guard let image = context.makeImage(),
              let destination = CGImageDestinationCreateWithURL(file as CFURL, "public.png" as CFString, 1, nil) else {
            throw CocoaError(.fileWriteUnknown)
        }
        CGImageDestinationAddImage(destination, image, nil)
        guard CGImageDestinationFinalize(destination) else { throw CocoaError(.fileWriteUnknown) }
    }

    public static func withdraw(identifier: String, from center: UNUserNotificationCenter) async {
        await withdraw(identifiers: [identifier], from: center)
    }

    public static func withdraw(group prefix: String, from center: UNUserNotificationCenter) async {
        guard !prefix.isEmpty else { return }
        let pending = await center.pendingNotificationRequests()
        let delivered = await center.deliveredNotifications()
        let identifiers = Set(pending.map(\.identifier) + delivered.map(\.request.identifier))
        await withdraw(identifiers: identifiers.filter { $0.hasPrefix(prefix) }.sorted(), from: center)
    }

    private static func withdraw(identifiers: [String], from center: UNUserNotificationCenter) async {
        guard !identifiers.isEmpty else { return }
        center.removePendingNotificationRequests(withIdentifiers: identifiers)
        center.removeDeliveredNotifications(withIdentifiers: identifiers)
        // Keep the sender alive until the notification center has processed the requests.
        _ = await center.pendingNotificationRequests()
        _ = await center.deliveredNotifications()
    }
}

public enum WeatherAlertLink {
    fileprivate static let payloadKey = "weatherAlertDetails"
    fileprivate static let attributionKey = "accuWeatherAttribution"
    fileprivate static let willyWeatherAttributionKey = "willyWeatherAttribution"
    public static let accuWeather = URL(string: "https://www.accuweather.com/")!
    public static let willyWeatherBureau = URL(string: "https://www.bom.gov.au/data-access/3rd-party-attribution.shtml")!

    public static func validated(_ value: String) -> URL? {
        guard let url = URL(string: value), url.scheme == "https",
              url.host == "api.weather.gov", url.port == nil,
              url.user == nil, url.password == nil, url.query == nil, url.fragment == nil,
              url.pathComponents.count == 3, url.path.hasPrefix("/alerts/urn:oid:"),
              url.pathComponents[2].count > "urn:oid:".count else { return nil }
        return url
    }

    public static func destination(action: String, userInfo: [AnyHashable: Any]) -> URL? {
        guard action == UNNotificationDefaultActionIdentifier else { return nil }
        if let value = userInfo[payloadKey] as? String { return validated(value) }
        if userInfo[willyWeatherAttributionKey] as? Bool == true { return willyWeatherBureau }
        return userInfo[attributionKey] as? Bool == true ? accuWeather : nil
    }
}

public final class NotificationResponseHandler: NSObject, UNUserNotificationCenterDelegate {
    private let onResponse: @MainActor () -> Void

    public init(onResponse: @escaping @MainActor () -> Void = {}) {
        self.onResponse = onResponse
        super.init()
    }

    public func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse,
                                       withCompletionHandler completionHandler: @escaping () -> Void) {
        let url = WeatherAlertLink.destination(action: response.actionIdentifier,
                                               userInfo: response.notification.request.content.userInfo)
        Task { @MainActor in
            if let url { NSWorkspace.shared.open(url) }
            completionHandler()
            onResponse()
        }
    }

    public func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification,
                                       withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void) {
        completionHandler([.banner, .list, .sound])
    }
}
