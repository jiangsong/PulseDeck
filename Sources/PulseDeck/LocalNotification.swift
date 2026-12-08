import Darwin
import Foundation
import NotificationDelivery
import UserNotifications

enum NotificationStyle: String, CaseIterable, Codable, Identifiable {
    case temporary = "Temporary", persistent = "Persistent"

    var id: Self { self }
    var sender: String { self == .persistent ? AppBrand.alertsDisplayName : AppBrand.displayName }
}

enum LocalNotification {
    enum TrackedAction {
        case deliver(title: String, body: String)
        case withdraw
    }

    @MainActor private static var trackedWork: [String: (generation: UUID, task: Task<Bool, Never>)] = [:]

    @MainActor static func updateTracked(_ identifier: String, style: NotificationStyle, action: TrackedAction,
                                        grouped: Bool = false) {
        switch action {
        case .deliver(let title, let body):
            _ = enqueueDelivery(identifier, title: title, body: body, style: style, grouped: grouped)
        case .withdraw:
            _ = enqueueTracked(identifier) {
                if style == .persistent {
                    guard let payload = try? JSONEncoder().encode(identifier) else { return false }
                    return await runHelper(grouped ? "withdraw-group" : "withdraw", payload: payload) == 0
                } else if grouped {
                    await NotificationMessage.withdraw(group: identifier, from: .current())
                } else {
                    await NotificationMessage.withdraw(identifier: identifier, from: .current())
                }
                return true
            }
        }
    }

    @MainActor static func enqueueDelivery(_ identifier: String, title: String, body: String,
                                           style: NotificationStyle, grouped: Bool,
                                           detailsURL: URL? = nil) -> Task<Bool, Never> {
        let requestID = grouped ? identifier + UUID().uuidString : identifier
        let message = NotificationMessage(title: title, body: body, detailsURL: detailsURL, identifier: requestID)
        return enqueueTracked(identifier) { await send(message, style: style) }
    }

    @MainActor private static func enqueueTracked(_ identifier: String, work: @escaping @MainActor () async -> Bool)
        -> Task<Bool, Never> {
        // A withdrawal can arrive before the sender has finished adding the request.
        let previous = trackedWork[identifier]?.task
        let generation = UUID()
        let task = Task {
            _ = await previous?.value
            let completed = await work()
            if trackedWork[identifier]?.generation == generation {
                trackedWork.removeValue(forKey: identifier)
            }
            return completed
        }
        trackedWork[identifier] = (generation, task)
        return task
    }

    private static func send(_ message: NotificationMessage, style: NotificationStyle) async -> Bool {
        if style == .persistent {
            guard let payload = try? JSONEncoder().encode(message) else { return false }
            return await runHelper("deliver", payload: payload) == 0
        }
        do {
            try await message.deliver(to: .current())
            return true
        } catch {
            return false
        }
    }

    static func permission(_ style: NotificationStyle, requesting: Bool = false) async -> NotificationPermission {
        if style == .persistent {
            let status = await runHelper(requesting ? "authorize" : "status")
            return NotificationPermission(rawValue: status) ?? .unavailable
        }
        if requesting { return await NotificationPermission.request(expectedStyle: .banner) }
        return await NotificationPermission.current(expectedStyle: .banner)
    }

    private static func runHelper(_ command: String, payload: Data? = nil) async -> Int32 {
        let executable = Bundle.main.bundleURL
            .appendingPathComponent("Contents/Helpers/PulseDeck Alerts.app/Contents/MacOS/PulseDeckAlerts")
        return await withCheckedContinuation { continuation in
            let process = Process()
            process.executableURL = executable
            process.arguments = [command]
            let input = Pipe()
            process.standardInput = input
            process.standardOutput = FileHandle.nullDevice
            process.standardError = FileHandle.nullDevice
            let writer = input.fileHandleForWriting
            _ = fcntl(writer.fileDescriptor, F_SETNOSIGPIPE, 1)
            process.terminationHandler = { completed in
                continuation.resume(returning: completed.terminationReason == .exit ? completed.terminationStatus : 1)
            }
            do {
                try process.run()
                if let payload { try? writer.write(contentsOf: payload) }
                try? writer.close()
            } catch {
                try? writer.close()
                continuation.resume(returning: 1)
            }
        }
    }
}
