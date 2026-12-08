import AppKit
import SwiftUI

struct ScreenshotPin: Identifiable {
    let id: UUID
    let image: CGImage
    let group: String?
    let visible: Bool
    let editing: Bool
    var clickThrough: Bool = false
    var isThumbnail: Bool = false
    var opacity: Double = 1.0
}

@MainActor final class ScreenshotPinPanel {
    private let window: NSPanel

    init(library: ScreenshotWindows) {
        window = NSPanel(contentRect: .zero, styleMask: [.titled, .closable, .resizable],
                         backing: .buffered, defer: false)
        window.contentViewController = NSHostingController(rootView: ScreenshotPinView(library: library))
        window.title = String(localized: "Pinned Images")
        window.isReleasedWhenClosed = false
        window.level = .modalPanel
        window.hidesOnDeactivate = true
        window.setContentSize(NSSize(width: 600, height: 490))
        window.minSize = NSSize(width: 540, height: 360)
        window.collectionBehavior = [.moveToActiveSpace, .fullScreenAuxiliary]
        window.setFrameAutosaveName("PulseDeck.ScreenshotPins")
        window.center()
    }

    func show() {
        PanelAppearance.apply(to: window)
        NSApp.activate(ignoringOtherApps: true)
        window.makeKeyAndOrderFront(nil)
    }
}

@MainActor private struct ScreenshotPinView: View {
    @ObservedObject var library: ScreenshotWindows
    @State private var filter: String?
    @State private var selection: Set<UUID> = []
    @State private var thumbnailWidth = 260.0
    @State private var groupPrompt: GroupPrompt?
    @State private var groupName = ""
    @State private var groupError = false

    private enum GroupPrompt: Identifiable {
        case add, rename(String)

        var id: String {
            switch self {
            case .add: return ""
            case let .rename(name): return name
            }
        }

        var oldName: String? {
            if case let .rename(name) = self { return name }
            return nil
        }
    }

    private var filteredPins: [ScreenshotPin] {
        guard let filter else { return library.pins }
        return library.pins.filter { ($0.group ?? "") == filter }
    }
    private var canClose: Bool {
        library.pins.contains { selection.contains($0.id) && !$0.editing }
    }
    private var selectionHasClickThrough: Bool {
        library.pins.contains { selection.contains($0.id) && $0.clickThrough }
    }

    var body: some View {
        VStack(spacing: 12) {
            HStack {
                Picker("Image Group", selection: $filter) {
                    Text("All Images").tag(nil as String?)
                    Text("Ungrouped Images").tag(Optional(""))
                    ForEach(library.groups, id: \.self) { Text($0).tag(Optional($0)) }
                }
                .frame(maxWidth: 260)
                Spacer()
                Button("Paste Clipboard") { _ = library.pasteFromClipboard() }
                Menu("Manage Groups") {
                    Button("New Group…") { prompt(.add) }
                    if let filter, !filter.isEmpty {
                        Button("Rename Group…") { prompt(.rename(filter)) }
                        Button("Move Group Earlier") { library.moveGroup(filter, by: -1) }
                            .disabled(library.groups.first == filter)
                        Button("Move Group Later") { library.moveGroup(filter, by: 1) }
                            .disabled(library.groups.last == filter)
                        Button("Remove Group", role: .destructive) {
                            library.deleteGroup(filter)
                            self.filter = nil
                        }
                    }
                }
                .fixedSize()
            }
            if filteredPins.isEmpty {
                VStack(spacing: 6) {
                    Image(systemName: "pin")
                        .font(.title)
                    Text("No pinned images in this group.")
                }
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                List(filteredPins, selection: $selection) { pin in
                    HStack(spacing: 10) {
                        Image(decorative: pin.image, scale: 1)
                            .resizable()
                            .scaledToFit()
                            .frame(width: 86, height: 56)
                            .background(.quaternary, in: RoundedRectangle(cornerRadius: 5))
                        VStack(alignment: .leading, spacing: 3) {
                            Text("\(pin.image.width) × \(pin.image.height)")
                            HStack(spacing: 6) {
                                Text(pin.group ?? String(localized: "Ungrouped Images"))
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                                if pin.opacity < 0.99 {
                                    Text("\(Int((pin.opacity * 100).rounded()))%")
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                }
                                if pin.isThumbnail {
                                    Text("Thumbnail")
                                        .font(.caption)
                                        .padding(.horizontal, 4)
                                        .background(.quaternary, in: Capsule())
                                }
                                if pin.clickThrough {
                                    Text("Click-Through")
                                        .font(.caption)
                                        .foregroundStyle(.orange)
                                }
                            }
                        }
                        Spacer()
                        Image(systemName: pin.visible ? "eye" : "eye.slash")
                            .accessibilityLabel(pin.visible ? Text("Visible") : Text("Hidden"))
                    }
                    .tag(pin.id)
                }
                .clipShape(RoundedRectangle(cornerRadius: 7))
            }
            HStack {
                Button("Show Selected") { library.setVisible(true, for: selection) }
                    .disabled(selection.isEmpty)
                Button("Hide Selected") { library.setVisible(false, for: selection) }
                    .disabled(selection.isEmpty)
                Button(library.isSolo ? "End Solo" : "Solo Selected") { library.toggleSolo(selection) }
                    .disabled(selection.isEmpty && !library.isSolo)
                Button(selectionHasClickThrough ? "Make Clickable" : "Click-Through") {
                    library.setClickThrough(!selectionHasClickThrough, for: selection)
                }
                .disabled(selection.isEmpty)
                Spacer()
                Menu("Move to Group") {
                    Button("Ungrouped Images") { library.assign(selection, to: nil) }
                    ForEach(library.groups, id: \.self) { group in
                        Button(group) { library.assign(selection, to: group) }
                    }
                }
                .fixedSize()
                .disabled(selection.isEmpty)
            }
            HStack {
                Slider(value: $thumbnailWidth, in: 100...640) { Text("Thumbnail Width") }
                    .onChange(of: thumbnailWidth) { library.resizePins(selection, width: $0) }
                    .disabled(selection.isEmpty)
                Text("\(Int(thumbnailWidth)) pt")
                    .monospacedDigit()
                if library.hasClickThroughPins {
                    Button("Restore All Clickable") { library.disableAllClickThrough() }
                }
                Button("Close Selected", role: .destructive) { library.closePins(selection) }
                    .disabled(!canClose)
            }
        }
        .padding(14)
        .onChange(of: filter) { _ in selection.removeAll() }
        .onChange(of: filteredPins.map(\.id)) { selection.formIntersection($0) }
        .sheet(item: $groupPrompt) { prompt in
            VStack(alignment: .leading, spacing: 10) {
                Text(prompt.oldName == nil ? "New Group" : "Rename Group")
                    .font(.headline)
                TextField("Group Name", text: $groupName)
                    .onSubmit { save(prompt) }
                if groupError {
                    Text("Enter a unique group name.")
                        .foregroundStyle(.red)
                }
                HStack {
                    Spacer()
                    Button("Cancel") { groupPrompt = nil }.keyboardShortcut(.cancelAction)
                    Button("Save") { save(prompt) }.keyboardShortcut(.defaultAction)
                }
            }
            .padding(16)
            .frame(width: 320)
        }
    }

    private func prompt(_ prompt: GroupPrompt) {
        groupName = prompt.oldName ?? ""
        groupError = false
        groupPrompt = prompt
    }

    private func save(_ prompt: GroupPrompt) {
        guard let name = library.saveGroup(groupName, replacing: prompt.oldName) else {
            groupError = true
            return
        }
        filter = name
        groupPrompt = nil
    }
}
