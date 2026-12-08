import Darwin
import Foundation

enum ApplicationInstance {
    static let showOverview = Notification.Name("local.pulsedeck.monitor.show-overview")
    static let user = String(getuid())

    static func acquire() throws -> Bool {
        let key = _CS_DARWIN_USER_DIR
        let size = confstr(key, nil, 0)
        guard size > 0 else { throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno)) }
        var directory = [CChar](repeating: 0, count: size)
        let length = confstr(key, &directory, size)
        guard length > 0, length <= size else { throw CocoaError(.fileReadUnknown) }

        let path = URL(fileURLWithPath: String(cString: directory), isDirectory: true)
            .appendingPathComponent("local.pulsedeck.monitor.lock").path
        let descriptor = open(path, O_CREAT | O_RDWR | O_CLOEXEC | O_NOFOLLOW, S_IRUSR | S_IWUSR)
        guard descriptor >= 0 else { throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno)) }

        while flock(descriptor, LOCK_EX | LOCK_NB) != 0 {
            let failure = errno
            if failure == EINTR { continue }
            close(descriptor)
            if failure == EWOULDBLOCK { return false }
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(failure))
        }

        // Keep the lock file in place and the descriptor open until the process exits.
        return true
    }

    static func reopen() {
        DistributedNotificationCenter.default().postNotificationName(showOverview, object: user,
                                                                     userInfo: nil, deliverImmediately: true)
    }
}
