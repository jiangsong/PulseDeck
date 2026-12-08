import Foundation
import ServiceManagement

extension SMAppService.Status {
    func registrationStatus(bundledDaemon name: String, in bundleURL: URL = Bundle.main.bundleURL) -> Self {
        guard self == .notFound else { return self }
        // Background Task Management can find the declaration before it has a registration record.
        let plist = bundleURL.appendingPathComponent("Contents/Library/LaunchDaemons")
            .appendingPathComponent(name + ".plist")
        let file = try? plist.resourceValues(forKeys: [.isRegularFileKey])
        return file?.isRegularFile == true ? .notRegistered : self
    }
}
