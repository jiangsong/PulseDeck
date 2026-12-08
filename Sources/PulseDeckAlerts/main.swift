import AppKit
import Darwin
import Foundation
import NotificationDelivery
import UserNotifications

let command = CommandLine.arguments.dropFirst().first
switch command {
case "authorize":
    exit(await NotificationPermission.request(expectedStyle: .alert).rawValue)
case "status":
    exit(await NotificationPermission.current(expectedStyle: .alert).rawValue)
case "deliver":
    // Read the message from stdin so its contents stay out of the command line.
    guard let data = try? FileHandle.standardInput.readToEnd(),
          let message = try? NotificationMessage.decode(data) else { exit(1) }
    let center = UNUserNotificationCenter.current()
    let settings = await center.notificationSettings()
    guard settings.authorizationStatus == .authorized || settings.authorizationStatus == .provisional else { exit(2) }
    do {
        try await message.deliver(to: center)
        exit(0)
    } catch {
        exit(1)
    }
case "withdraw", "withdraw-group":
    guard let data = try? FileHandle.standardInput.readToEnd(),
          let identifier = try? JSONDecoder().decode(String.self, from: data),
          !identifier.isEmpty else { exit(1) }
    if command == "withdraw-group" {
        await NotificationMessage.withdraw(group: identifier, from: .current())
    } else {
        await NotificationMessage.withdraw(identifier: identifier, from: .current())
    }
    exit(0)
case nil:
    let app = NSApplication.shared
    app.setActivationPolicy(.accessory)
    let handler = NotificationResponseHandler {
        DispatchQueue.main.async { app.terminate(nil) }
    }
    UNUserNotificationCenter.current().delegate = handler
    // A direct launch may carry no notification response.
    DispatchQueue.main.asyncAfter(deadline: .now() + 10) { app.terminate(nil) }
    withExtendedLifetime(handler) { app.run() }
default:
    exit(0)
}
