import AppKit
import CoreGraphics
import Metal

struct DisplayGraphics {
    let displayID: CGDirectDisplayID
    let registryID: UInt64
    let name: String
    var hasUnifiedMemory: Bool? = nil

    var abbreviation: String? {
        let normalized = name.lowercased()
        if normalized.contains("amd") || normalized.contains("radeon") || normalized.contains("ati ") {
            return "A"
        }
        if normalized.contains("nvidia") || normalized.contains("geforce") { return "N" }
        if normalized.hasPrefix("intel ") || normalized.hasPrefix("apple ") { return "I" }
        return hasUnifiedMemory.map { $0 ? "I" : "D" }
    }

    @MainActor
    static func current() -> Self? {
        let mainDisplayID = CGMainDisplayID()
        // Keep watching the built-in screen when another display becomes the main screen.
        let displayID = NSScreen.screens.lazy
            .compactMap { $0.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? CGDirectDisplayID }
            .first { CGDisplayIsBuiltin($0) != 0 } ?? mainDisplayID
        guard let device = CGDirectDisplayCopyCurrentMetalDevice(displayID) else { return nil }
        return Self(displayID: displayID, registryID: device.registryID, name: device.name,
                    hasUnifiedMemory: device.hasUnifiedMemory)
    }

    static func activeRegistryIDs() -> Set<UInt64>? {
        var count: UInt32 = 0
        guard CGGetActiveDisplayList(0, nil, &count) == .success, count > 0 else { return nil }
        var displays = [CGDirectDisplayID](repeating: 0, count: Int(count))
        guard CGGetActiveDisplayList(count, &displays, &count) == .success, count > 0 else { return nil }
        let devices = displays.prefix(Int(count)).compactMap { CGDirectDisplayCopyCurrentMetalDevice($0)?.registryID }
        guard devices.count == Int(count) else { return nil }
        return Set(devices)
    }
}
