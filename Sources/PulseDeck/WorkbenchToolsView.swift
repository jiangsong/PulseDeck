import AppKit
import SwiftUI

@MainActor struct WorkbenchQuickBar: View {
    @ObservedObject var monitor: Monitor
    @ObservedObject private var pins = ScreenshotWindows.shared
    let openPlaces: () -> Void
    let openTools: () -> Void

    var body: some View {
        HStack(spacing: 6) {
            quickButton(title: String(localized: "Capture"), symbol: "viewfinder", tint: .blue) {
                ImageTextWindow.shared.capture()
            }
            quickButton(
                title: pins.pins.isEmpty
                    ? String(localized: "Pin")
                    : String(format: String(localized: "Pins (%lld)"), pins.pins.count),
                symbol: "pin",
                tint: .teal
            ) {
                if pins.pins.isEmpty {
                    _ = ScreenshotWindows.shared.pasteFromClipboard()
                } else {
                    openTools()
                }
            }
            quickButton(
                title: String(localized: "Space"),
                symbol: "internaldrive",
                tint: monitor.space.warnings.isEmpty ? .orange : .red
            ) {
                SpaceWindow.show(monitor)
            }
            quickButton(title: String(localized: "Places"), symbol: "globe.asia.australia", tint: .purple) {
                openPlaces()
            }
        }
    }

    private func quickButton(title: String, symbol: String, tint: Color, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            VStack(spacing: 4) {
                Image(systemName: symbol)
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(tint)
                Text(title)
                    .font(.system(size: 11, weight: .medium))
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 8)
            .padding(.horizontal, 4)
            .background(.quaternary.opacity(0.75), in: RoundedRectangle(cornerRadius: 8))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}

@MainActor struct WorkbenchToolsView: View {
    @ObservedObject var monitor: Monitor
    @ObservedObject private var pins = ScreenshotWindows.shared
    let openSettings: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            // 1. Capture & OCR
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Label("Screenshot & OCR", systemImage: "viewfinder")
                        .font(.headline)
                    Spacer()
                    Button("Settings") { openSettings() }
                        .buttonStyle(.borderless)
                        .font(.caption)
                }
                LazyVGrid(columns: [GridItem(.flexible()), GridItem(.flexible())], spacing: 8) {
                    toolTile("Capture Region", subtitle: "F1", symbol: "viewfinder", tint: .blue) {
                        ImageTextWindow.shared.capture()
                    }
                    toolTile("Capture Active Display", subtitle: "Full Screen", symbol: "macwindow", tint: .indigo) {
                        ImageTextWindow.shared.captureFullScreen()
                    }
                    toolTile("Capture and Copy OCR Text", subtitle: "Vision OCR", symbol: "text.viewfinder", tint: .cyan) {
                        ImageTextWindow.shared.captureOCRToClipboard()
                    }
                    toolTile("Screenshot and Translation", subtitle: "OCR & Translate", symbol: "character.bubble", tint: .mint) {
                        ImageTextWindow.shared.show()
                    }
                }
                if let lastRegion = pins.lastRegion {
                    HStack {
                        let historyLabel = String(format: String(localized: "%lld history"), ScreenshotHistory.shared.count)
                        Text("\(Int(lastRegion.rect.width)) × \(Int(lastRegion.rect.height)) pt · \(historyLabel)")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        Spacer()
                        Button("Repeat Last Region") {
                            ImageTextWindow.shared.capture(repeating: lastRegion)
                        }
                        .controlSize(.small)
                    }
                }
            }
            .padding(12)
            .background(.quaternary.opacity(0.6), in: RoundedRectangle(cornerRadius: 10))

            // 2. Floating Pins
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Label("Pinned Images", systemImage: "pin")
                        .font(.headline)
                    Spacer()
                    Text("\(pins.pins.count)")
                        .font(.caption.monospacedDigit())
                        .padding(.horizontal, 7)
                        .padding(.vertical, 2)
                        .background(.quaternary, in: Capsule())
                }
                HStack(spacing: 8) {
                    Button {
                        _ = pins.pasteFromClipboard()
                    } label: {
                        Label("Pin Clipboard", systemImage: "doc.on.clipboard")
                    }
                    Button {
                        pins.showPinManager()
                    } label: {
                        Label("Manage Pins", systemImage: "rectangle.stack")
                    }
                    if !pins.pins.isEmpty {
                        Button(pins.allPinsHidden ? "Show All" : "Hide All") {
                            pins.toggleAllPinsVisibility()
                        }
                    }
                }
                .controlSize(.small)
                if pins.hasClickThroughPins {
                    HStack {
                        Label("Click-through pins active", systemImage: "cursorarrow.motionlines")
                            .font(.caption)
                            .foregroundStyle(.orange)
                        Spacer()
                        Button("Restore All Clickable") {
                            pins.disableAllClickThrough()
                        }
                        .controlSize(.small)
                    }
                }
            }
            .padding(12)
            .background(.quaternary.opacity(0.6), in: RoundedRectangle(cornerRadius: 10))

            // 3. Space Governance
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Label("Space Management", systemImage: "internaldrive")
                        .font(.headline)
                    Spacer()
                    if let root = monitor.sample?.volumes.first(where: { $0.id == "/" }) {
                        let formatted = ByteCountFormatter.string(fromByteCount: root.free, countStyle: .file)
                        Text(String(format: String(localized: "%@ free"), formatted))
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(.secondary)
                    }
                }
                if let warning = monitor.space.warnings.first {
                    Label(warning, systemImage: "exclamationmark.triangle")
                        .font(.caption)
                        .foregroundStyle(.orange)
                }
                Button {
                    SpaceWindow.show(monitor)
                } label: {
                    Label("Open Space Management", systemImage: "externaldrive.badge.checkmark")
                }
                .controlSize(.small)
            }
            .padding(12)
            .background(.quaternary.opacity(0.6), in: RoundedRectangle(cornerRadius: 10))

            // 4. URL Scheme Automation
            VStack(alignment: .leading, spacing: 6) {
                Label("Quick Automation", systemImage: "terminal")
                    .font(.subheadline.weight(.semibold))
                HStack(spacing: 6) {
                    copyURLChip("\(AppBrand.primaryURLScheme)://snip")
                    copyURLChip("\(AppBrand.primaryURLScheme)://paste")
                    copyURLChip("\(AppBrand.primaryURLScheme)://ocr")
                }
            }
            .padding(10)
            .background(.quaternary.opacity(0.4), in: RoundedRectangle(cornerRadius: 8))
        }
    }

    private func toolTile(_ title: String, subtitle: String, symbol: String, tint: Color,
                          action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 8) {
                Image(systemName: symbol)
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(tint)
                    .frame(width: 22)
                VStack(alignment: .leading, spacing: 2) {
                    Text(LocalizedStringKey(title))
                        .font(.system(size: 12, weight: .medium))
                        .lineLimit(1)
                    Text(LocalizedStringKey(subtitle))
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 9)
            .padding(.vertical, 8)
            .background(.background.opacity(0.65), in: RoundedRectangle(cornerRadius: 8))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private func copyURLChip(_ url: String) -> some View {
        Button {
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(url, forType: .string)
        } label: {
            Text(url)
                .font(.system(size: 10.5, design: .monospaced))
                .lineLimit(1)
                .padding(.horizontal, 7)
                .padding(.vertical, 4)
                .background(.background.opacity(0.7), in: RoundedRectangle(cornerRadius: 5))
        }
        .buttonStyle(.plain)
        .help("Copy URL")
    }
}
