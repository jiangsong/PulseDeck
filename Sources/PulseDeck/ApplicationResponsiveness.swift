import AppKit
import Darwin
import Telemetry

enum ApplicationResponsiveness {
    private typealias Connection = @convention(c) () -> UInt32
    private typealias ProcessLookup = @convention(c) (pid_t, UnsafeMutableRawPointer) -> Int32
    private typealias Unresponsive = @convention(c) (UInt32, UnsafeRawPointer) -> Bool

    private static let api: (connection: Connection, process: ProcessLookup, unresponsive: Unresponsive)? = {
        guard let graphics = dlopen("/System/Library/Frameworks/CoreGraphics.framework/CoreGraphics", RTLD_LAZY | RTLD_LOCAL) else {
            return nil
        }
        guard let services = dlopen("/System/Library/Frameworks/ApplicationServices.framework/ApplicationServices", RTLD_LAZY | RTLD_LOCAL) else {
            dlclose(graphics)
            return nil
        }
        guard let connection = dlsym(graphics, "_CGSDefaultConnection"),
              let status = dlsym(graphics, "CGSEventIsAppUnresponsive"),
              let lookup = dlsym(services, "GetProcessForPID") else {
            dlclose(services)
            dlclose(graphics)
            return nil
        }
        // Keep the libraries loaded while their function pointers are in use.
        return (unsafeBitCast(connection, to: Connection.self),
                unsafeBitCast(lookup, to: ProcessLookup.self),
                unsafeBitCast(status, to: Unresponsive.self))
    }()

    @MainActor static func update(_ rows: inout [ProcessRow]) {
        guard let api else { return }
        let connection = api.connection()
        guard connection != 0 else { return }
        let applications = Set(NSWorkspace.shared.runningApplications.lazy.filter {
            $0.activationPolicy != .prohibited && !$0.isTerminated
        }.map(\.processIdentifier))

        for index in rows.indices {
            let row = rows[index]
            guard applications.contains(row.id), let started = row.started, started != 0 else { continue }
            // ProcessSerialNumber consists of two 32-bit words.
            var serialNumber: UInt64 = 0
            guard api.process(row.id, &serialNumber) == 0 else { continue }
            let unresponsive = api.unresponsive(connection, &serialNumber)
            guard pd_process_start(row.id) == started else { continue }
            rows[index].isUnresponsive = unresponsive
        }
    }
}
