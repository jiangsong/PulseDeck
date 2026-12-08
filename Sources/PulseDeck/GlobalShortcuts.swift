import AppKit
import Carbon
import SwiftUI

enum ShortcutTarget: Hashable {
    case panel(MenuMetric?)
    case fanMode(FanControlMode)
    case captureImageText
    case pasteClipboardPin
    case toggleAllPins
    case captureOCRToClipboard
    case captureFullScreen
    case repeatLastCapture

    var name: String {
        switch self {
        case .panel(let metric): return metric?.rawValue ?? "Overview"
        case .fanMode(let mode): return "Fans: \(mode.title)"
        case .captureImageText: return "Screenshot and recognize text"
        case .pasteClipboardPin: return "Pin clipboard to screen"
        case .toggleAllPins: return "Show or hide all pinned images"
        case .captureOCRToClipboard: return "Capture and copy OCR text"
        case .captureFullScreen: return "Capture active display"
        case .repeatLastCapture: return "Repeat last screenshot region"
        }
    }

    var key: String {
        switch self {
        case .panel: return name
        case .fanMode(let mode): return "fan-mode.\(mode.rawValue)"
        case .captureImageText: return "image-text.capture"
        case .pasteClipboardPin: return "image-text.paste-pin"
        case .toggleAllPins: return "image-text.toggle-pins"
        case .captureOCRToClipboard: return "image-text.capture-ocr"
        case .captureFullScreen: return "image-text.capture-fullscreen"
        case .repeatLastCapture: return "image-text.repeat-capture"
        }
    }

    var allowsFunctionKeysWithoutModifiers: Bool {
        Self.screenshotTargets.contains(self)
    }

    static let screenshotTargets: [ShortcutTarget] = [
        .captureImageText, .pasteClipboardPin, .toggleAllPins,
        .captureOCRToClipboard, .captureFullScreen, .repeatLastCapture
    ]
    static let standard = [Self.panel(nil)] + MenuMetric.allCases.map(Self.panel) + screenshotTargets
    static let all = standard + FanControlMode.allCases.map(Self.fanMode)
}

struct ShortcutKey: Codable, Equatable {
    let code: UInt32
    let modifiers: UInt32
    let label: String

    static let screenshotF1 = ShortcutKey(code: UInt32(kVK_F1), modifiers: 0, label: "F1")
    static let pastePinF3 = ShortcutKey(code: UInt32(kVK_F3), modifiers: 0, label: "F3")
    static let togglePinsShiftF3 = ShortcutKey(code: UInt32(kVK_F3), modifiers: UInt32(shiftKey), label: "⇧F3")

    private static let functionKeyCodes: [Int] = [
        kVK_F1, kVK_F2, kVK_F3, kVK_F4, kVK_F5, kVK_F6, kVK_F7, kVK_F8,
        kVK_F9, kVK_F10, kVK_F11, kVK_F12, kVK_F13, kVK_F14, kVK_F15,
        kVK_F16, kVK_F17, kVK_F18, kVK_F19, kVK_F20
    ]

    private init(code: UInt32, modifiers: UInt32, label: String) {
        self.code = code
        self.modifiers = modifiers
        self.label = label
    }

    func isValid(for target: ShortcutTarget) -> Bool {
        let allowed = UInt32(cmdKey | controlKey | optionKey | shiftKey)
        guard code <= UInt16.max, modifiers & ~allowed == 0, !label.isEmpty else { return false }
        if target.allowsFunctionKeysWithoutModifiers, Self.functionKeyCodes.contains(Int(code)) {
            return true
        }
        let required = UInt32(cmdKey | controlKey)
        return modifiers & required != 0
    }

    init?(event: NSEvent, allowsBareF1: Bool = false) {
        let flags = event.modifierFlags
        let symbols: [(NSEvent.ModifierFlags, Int, String)] = [
            (.control, controlKey, "⌃"), (.option, optionKey, "⌥"),
            (.shift, shiftKey, "⇧"), (.command, cmdKey, "⌘")
        ]
        let selected = symbols.filter { flags.contains($0.0) }
        let modBits = selected.reduce(UInt32(0)) { $0 | UInt32($1.1) }

        if let fnIndex = Self.functionKeyCodes.firstIndex(of: Int(event.keyCode)) {
            let fnLabel = "F\(fnIndex + 1)"
            if allowsBareF1 {
                code = UInt32(event.keyCode)
                modifiers = modBits
                label = selected.map(\.2).joined() + fnLabel
                return
            }
            guard flags.contains(.command) || flags.contains(.control) else { return nil }
            code = UInt32(event.keyCode)
            modifiers = modBits
            label = selected.map(\.2).joined() + fnLabel
            return
        }

        guard flags.contains(.command) || flags.contains(.control),
              let key = event.characters(byApplyingModifiers: []), !key.isEmpty else { return nil }
        code = UInt32(event.keyCode)
        modifiers = modBits
        let display: String
        switch Int(event.keyCode) {
        case kVK_Space: display = "Space"
        case kVK_Return: display = "Return"
        case kVK_Tab: display = "Tab"
        case kVK_Delete: display = "Delete"
        case kVK_ForwardDelete: display = "Forward Delete"
        case kVK_LeftArrow: display = "←"
        case kVK_RightArrow: display = "→"
        case kVK_UpArrow: display = "↑"
        case kVK_DownArrow: display = "↓"
        default:
            guard key.unicodeScalars.allSatisfy({ !$0.properties.isWhitespace &&
                $0.properties.generalCategory != .control && $0.properties.generalCategory != .privateUse }) else {
                return nil
            }
            display = key.uppercased()
        }
        label = selected.map { $0.2 }.joined() + display
    }
}

@MainActor final class GlobalShortcuts: ObservableObject {
    private struct Registration {
        let id: UInt32
        let reference: EventHotKeyRef
    }

    private nonisolated static let signature: OSType = 0x506C7344
    static let defaultsKey = "PulseDeck.GlobalShortcuts"
    static let screenshotShortcutDisabledKey = "PulseDeck.ScreenshotShortcutDisabled"
    static let pastePinShortcutDisabledKey = "PulseDeck.PastePinShortcutDisabled"
    static let togglePinsShortcutDisabledKey = "PulseDeck.TogglePinsShortcutDisabled"

    private let defaults: UserDefaults
    private var handler: EventHandlerRef?
    private var registered: [ShortcutTarget: Registration] = [:]
    private var nextID: UInt32 = 0
    let targets: [ShortcutTarget]
    @Published private(set) var bindings: [String: ShortcutKey]
    @Published private(set) var errors: [ShortcutTarget: String] = [:]
    var onShortcut: ((ShortcutTarget) -> Void)?

    init(defaults: UserDefaults = .standard, showsFanActions: Bool = FanService.supportsFanControl) {
        self.defaults = defaults
        targets = showsFanActions ? ShortcutTarget.all : ShortcutTarget.standard
        bindings = Self.storedBindings(in: defaults)
    }

    private static func disabledKey(for target: ShortcutTarget) -> String? {
        switch target {
        case .captureImageText: return screenshotShortcutDisabledKey
        case .pasteClipboardPin: return pastePinShortcutDisabledKey
        case .toggleAllPins: return togglePinsShortcutDisabledKey
        default: return nil
        }
    }

    private static func defaultBinding(for target: ShortcutTarget) -> ShortcutKey? {
        switch target {
        case .captureImageText: return .screenshotF1
        case .pasteClipboardPin: return .pastePinF3
        case .toggleAllPins: return .togglePinsShiftF3
        default: return nil
        }
    }

    private static func storedBindings(in defaults: UserDefaults) -> [String: ShortcutKey] {
        var bindings = defaults.data(forKey: defaultsKey)
            .flatMap { try? JSONDecoder().decode([String: ShortcutKey].self, from: $0) } ?? [:]
        for target in [ShortcutTarget.captureImageText, .pasteClipboardPin, .toggleAllPins] {
            if bindings[target.key] == nil,
               let disabled = disabledKey(for: target), !defaults.bool(forKey: disabled),
               let fallback = defaultBinding(for: target) {
                bindings[target.key] = fallback
            }
        }
        return bindings
    }

    func reloadSettings() {
        let restored = Self.storedBindings(in: defaults)
        guard bindings != restored else { return }
        for binding in registered.values { UnregisterEventHotKey(binding.reference) }
        registered.removeAll()
        errors.removeAll()
        bindings = restored
        if handler != nil { registerBindings() }
    }

    func start() {
        guard handler == nil else { return }
        var release = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyReleased))
        let status = InstallEventHandler(GetEventDispatcherTarget(), { _, event, context in
            guard let event, let context else { return OSStatus(eventNotHandledErr) }
            var key = EventHotKeyID()
            let result = GetEventParameter(event, EventParamName(kEventParamDirectObject),
                                           EventParamType(typeEventHotKeyID), nil,
                                           MemoryLayout<EventHotKeyID>.size, nil, &key)
            guard result == noErr && key.signature == GlobalShortcuts.signature else {
                return OSStatus(eventNotHandledErr)
            }
            let owner = Unmanaged<GlobalShortcuts>.fromOpaque(context).takeUnretainedValue()
            let id = key.id
            Task { @MainActor in owner.activate(id) }
            return noErr
        }, 1, &release, Unmanaged.passUnretained(self).toOpaque(), &handler)
        guard status == noErr else { return }
        registerBindings()
    }

    private func registerBindings() {
        for target in targets {
            if let shortcut = bindings[target.key] { register(shortcut, for: target) }
        }
    }

    deinit {
        for binding in registered.values { UnregisterEventHotKey(binding.reference) }
        if let handler { RemoveEventHandler(handler) }
    }

    func set(_ key: ShortcutKey, for target: ShortcutTarget) {
        guard targets.contains(target) else { return }
        guard key.isValid(for: target) else {
            errors[target] = "Use Command or Control with another key."
            return
        }
        if handler == nil { start() }
        if let current = bindings[target.key], current.code == key.code, current.modifiers == key.modifiers,
           registered[target] != nil {
            errors[target] = nil
            return
        }
        guard register(key, for: target) else { return }
        bindings[target.key] = key
        if let disabled = Self.disabledKey(for: target) { defaults.removeObject(forKey: disabled) }
        save()
    }

    func remove(_ target: ShortcutTarget) {
        if let old = registered.removeValue(forKey: target) { UnregisterEventHotKey(old.reference) }
        errors[target] = nil
        bindings[target.key] = nil
        if let disabled = Self.disabledKey(for: target) { defaults.set(true, forKey: disabled) }
        save()
    }

    func activeKey(for target: ShortcutTarget) -> ShortcutKey? {
        registered[target] == nil ? nil : bindings[target.key]
    }

    @discardableResult
    private func register(_ key: ShortcutKey, for target: ShortcutTarget) -> Bool {
        guard handler != nil else {
            errors[target] = "macOS could not start global shortcuts."
            return false
        }
        nextID &+= 1
        let id = EventHotKeyID(signature: Self.signature, id: nextID)
        var reference: EventHotKeyRef?
        let status = RegisterEventHotKey(key.code, key.modifiers, id, GetEventDispatcherTarget(),
                                         OptionBits(kEventHotKeyExclusive), &reference)
        guard status == noErr, let reference else {
            errors[target] = "This shortcut is unavailable. Choose another combination."
            return false
        }
        let registration = Registration(id: nextID, reference: reference)
        if let old = registered.updateValue(registration, forKey: target) { UnregisterEventHotKey(old.reference) }
        errors[target] = nil
        return true
    }

    private func activate(_ id: UInt32) {
        guard let target = registered.first(where: { $0.value.id == id })?.key else { return }
        if let key = bindings[target.key], let recorder = NSApp.keyWindow?.firstResponder as? RecordingButton,
           recorder.acceptRegistered(key) { return }
        onShortcut?(target)
    }

    private func save() {
        if let data = try? JSONEncoder().encode(bindings) { defaults.set(data, forKey: Self.defaultsKey) }
    }
}

struct ShortcutRecorder: NSViewRepresentable {
    let label: String?
    var allowsBareF1 = false
    let onRecord: (ShortcutKey) -> Void
    let onInvalid: () -> Void

    func makeNSView(context: Context) -> RecordingButton {
        let button = RecordingButton()
        button.bezelStyle = .rounded
        button.target = button
        button.action = #selector(RecordingButton.beginRecording)
        button.setAccessibilityLabel("Record global shortcut")
        return button
    }

    func updateNSView(_ button: RecordingButton, context: Context) {
        button.savedLabel = label
        button.allowsBareF1 = allowsBareF1
        button.onRecord = onRecord
        button.onInvalid = onInvalid
        button.updateTitle()
    }
}

final class RecordingButton: NSButton {
    var savedLabel: String?
    var allowsBareF1 = false
    var onRecord: ((ShortcutKey) -> Void)?
    var onInvalid: (() -> Void)?
    private var recording = false

    override var acceptsFirstResponder: Bool { true }

    @objc func beginRecording() {
        recording = window?.makeFirstResponder(self) == true
        updateTitle()
    }

    func updateTitle() {
        title = recording ? "Press shortcut…" : (savedLabel ?? "Record shortcut")
        invalidateIntrinsicContentSize()
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        guard recording, window?.firstResponder === self else { return super.performKeyEquivalent(with: event) }
        keyDown(with: event)
        return true
    }

    override func keyDown(with event: NSEvent) {
        guard recording else { super.keyDown(with: event); return }
        if event.keyCode == UInt16(kVK_Escape) {
            endRecording()
        } else if let shortcut = ShortcutKey(event: event, allowsBareF1: allowsBareF1) {
            endRecording()
            onRecord?(shortcut)
        } else {
            onInvalid?()
        }
    }

    override func resignFirstResponder() -> Bool {
        endRecording()
        return super.resignFirstResponder()
    }

    func acceptRegistered(_ shortcut: ShortcutKey) -> Bool {
        guard recording else { return false }
        endRecording()
        onRecord?(shortcut)
        return true
    }

    private func endRecording() {
        recording = false
        updateTitle()
    }
}

enum ShortcutRuleAction: Hashable {
    case openMenu, setFanMode, captureImageText

    var title: LocalizedStringKey {
        switch self {
        case .openMenu: return "Open a menu with a shortcut"
        case .setFanMode: return "Set a fan mode with a shortcut"
        case .captureImageText: return "Screenshot and pinning shortcut"
        }
    }

    func matches(_ target: ShortcutTarget) -> Bool {
        switch (self, target) {
        case (.openMenu, .panel), (.setFanMode, .fanMode): return true
        case (.captureImageText, _): return target.allowsFunctionKeysWithoutModifiers
        default: return false
        }
    }
}

extension GlobalShortcuts {
    var configuredTargets: [ShortcutTarget] {
        targets.filter { bindings[$0.key] != nil }
    }

    func availableTargets(for action: ShortcutRuleAction) -> [ShortcutTarget] {
        targets.filter { action.matches($0) && bindings[$0.key] == nil }
    }
}

struct AddRuleMenu: View {
    @ObservedObject var shortcuts: GlobalShortcuts
    @Binding var newAction: ShortcutRuleAction?
    let addNotification: () -> Void

    var body: some View {
        Menu {
            Button("Show a notification", action: addNotification)
            actionButton(.openMenu)
            actionButton(.captureImageText)
            if shortcuts.targets.contains(where: ShortcutRuleAction.setFanMode.matches) {
                actionButton(.setFanMode)
            }
        } label: {
            Label("Add rule", systemImage: "plus")
        }
    }

    private func actionButton(_ action: ShortcutRuleAction) -> some View {
        Button(action.title) { newAction = action }
            .disabled(newAction != nil || shortcuts.availableTargets(for: action).isEmpty)
    }
}

struct ShortcutRules: View {
    @ObservedObject var shortcuts: GlobalShortcuts
    @Binding var newAction: ShortcutRuleAction?

    var body: some View {
        if let action = newAction {
            let targets = shortcuts.availableTargets(for: action)
            if let first = targets.first {
                NewShortcutRule(shortcuts: shortcuts, action: action, targets: targets, first: first) {
                    newAction = nil
                }
                .id(action)
            } else {
                Button("Cancel") { newAction = nil }
            }
        }
        ForEach(shortcuts.configuredTargets, id: \.self) { target in
            ShortcutRuleKeys(shortcuts: shortcuts, target: target) {
                Text(LocalizedStringKey(target.name))
                Spacer()
                Button("Remove shortcut rule", systemImage: "trash") { shortcuts.remove(target) }
                    .labelStyle(.iconOnly)
                    .help("Remove shortcut rule")
            }
        }
    }
}

private struct NewShortcutRule: View {
    @ObservedObject var shortcuts: GlobalShortcuts
    let action: ShortcutRuleAction
    let targets: [ShortcutTarget]
    let first: ShortcutTarget
    let close: () -> Void
    @State private var selection: ShortcutTarget?

    var body: some View {
        let target = selection.flatMap { targets.contains($0) ? $0 : nil } ?? first
        VStack(alignment: .leading, spacing: 6) {
            Text(action.title).font(.subheadline.weight(.semibold))
            ShortcutRuleKeys(shortcuts: shortcuts, target: target, onSaved: close) {
                Picker("Action", selection: Binding(get: { target }, set: { selection = $0 })) {
                    ForEach(targets, id: \.self) { item in
                        Text(LocalizedStringKey(item.name)).tag(item)
                    }
                }
                Button("Cancel", action: close)
            }
            .id(target)
        }
    }
}

private struct ShortcutRuleKeys<Controls: View>: View {
    @ObservedObject var shortcuts: GlobalShortcuts
    let target: ShortcutTarget
    var onSaved: () -> Void = {}
    @ViewBuilder let controls: () -> Controls
    @State private var invalid = false

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                controls()
                ShortcutRecorder(label: shortcuts.bindings[target.key]?.label,
                                 allowsBareF1: target.allowsFunctionKeysWithoutModifiers) { key in
                    invalid = false
                    shortcuts.set(key, for: target)
                    if shortcuts.errors[target] == nil { onSaved() }
                } onInvalid: {
                    invalid = true
                }
                .fixedSize()
            }
            if invalid {
                Text(target.allowsFunctionKeysWithoutModifiers
                     ? "Use a function key (F1–F20) or combine a key with Command or Control."
                     : "Use Command or Control with another key.")
                    .foregroundStyle(.secondary)
            } else if let error = shortcuts.errors[target] {
                Text(LocalizedStringKey(error)).foregroundStyle(.secondary)
            }
        }
    }
}
