import AppKit
import SwiftUI

struct ProcessRankingName: View {
    let name: String
    let help: String
    let pausedCount: Int
    let memberCount: Int
    var isGrouped = false
    var unresponsiveCount = 0

    var body: some View {
        let showsRedName = unresponsiveCount > 0 || (pausedCount > 0 && pausedCount == memberCount)
        HStack(spacing: 6) {
            Text(name).lineLimit(1)
                .foregroundStyle(showsRedName ? Color.red : Color.primary)
                .help(help)
            if pausedCount > 0 {
                let status: LocalizedStringKey = isGrouped ? "\(pausedCount) paused" : "Paused"
                Text(status).font(.caption).foregroundStyle(.red).fixedSize()
            }
            if unresponsiveCount > 0 {
                let status: LocalizedStringKey = isGrouped ? "\(unresponsiveCount) unresponsive" : "Not responding"
                Text(status).font(.caption).foregroundStyle(.red).fixedSize()
            }
        }
    }
}

struct ProcessRankingIcon: View {
    let application: ProcessApplication?

    private static let cache: NSCache<NSString, NSImage> = {
        let cache = NSCache<NSString, NSImage>()
        cache.countLimit = 128
        return cache
    }()

    var body: some View {
        Group {
            if let application, let icon = Self.applicationIcon(at: application.path) {
                Image(nsImage: icon).resizable().scaledToFit()
            } else {
                Image(systemName: "gearshape").font(.system(size: 12)).foregroundStyle(.secondary)
            }
        }
        .frame(width: 15, height: 15)
        .accessibilityHidden(true)
    }

    @MainActor static func applicationIcon(at path: String) -> NSImage? {
        let key = path as NSString
        if let icon = cache.object(forKey: key) { return icon }
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: path, isDirectory: &isDirectory),
              isDirectory.boolValue else { return nil }
        let icon = wrappedAppIcon(at: URL(fileURLWithPath: path, isDirectory: true))
            ?? NSWorkspace.shared.icon(forFile: path)
        cache.setObject(icon, forKey: key)
        return icon
    }

    private static func wrappedAppIcon(at application: URL) -> NSImage? {
        let wrapper = application.appendingPathComponent("Wrapper", isDirectory: true)
        guard let entries = try? FileManager.default.contentsOfDirectory(at: wrapper,
                  includingPropertiesForKeys: nil, options: .skipsHiddenFiles) else { return nil }
        let bundles = entries.filter { $0.pathExtension.lowercased() == "app" }
        guard bundles.count == 1, let url = bundles.first,
              let info = Bundle(url: url)?.infoDictionary else { return nil }
        for key in ["CFBundleIcons~ipad", "CFBundleIcons"] {
            let icons = info[key] as? [String: Any]
            let primary = icons?["CFBundlePrimaryIcon"] as? [String: Any]
            guard let files = primary?["CFBundleIconFiles"] as? [String] else { continue }
            for name in files.reversed() where !name.isEmpty && name == (name as NSString).lastPathComponent {
                let base = (name as NSString).deletingPathExtension
                for suffix in ["@3x~ipad", "@2x~ipad", "~ipad", "@3x", "@2x", ""] {
                    let file = url.appendingPathComponent(base + suffix + ".png")
                    if let icon = NSImage(contentsOf: file), icon.isValid { return roundedAppIcon(icon) }
                }
            }
        }
        return nil
    }

    private static func roundedAppIcon(_ icon: NSImage) -> NSImage {
        NSImage(size: NSSize(width: 32, height: 32), flipped: false) { bounds in
            NSGraphicsContext.saveGraphicsState()
            defer { NSGraphicsContext.restoreGraphicsState() }
            let radius = min(bounds.width, bounds.height) * 6 / 32
            NSBezierPath(roundedRect: bounds, xRadius: radius, yRadius: radius).addClip()
            icon.draw(in: bounds, from: .zero, operation: .sourceOver, fraction: 1)
            return true
        }
    }
}
