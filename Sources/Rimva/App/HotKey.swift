import AppKit
import Carbon
import Combine
import RimvaCore
import SwiftUI

private let shortcutSignature: OSType = 0x52494D56

/// Temporary keys are owned by one visible capture surface and released together.
@MainActor
final class CaptureKeySession {
    private let signature: OSType
    private var handler: EventHandlerRef?
    private var references: [EventHotKeyRef] = []
    private var action: ((UInt32) -> Void)?

    init(signature: OSType) { self.signature = signature }

    func start(_ keys: [UInt32], copyKeys: [ShortcutAction: KeyCombination] = [:],
               action: @escaping (UInt32, ShortcutAction?) -> Void) throws {
        stop()
        var bindings = keys.map { (key: $0, modifiers: UInt32(0), command: ShortcutAction?.none) }
        for command in [ShortcutAction.copyImage, .copyCompressed] {
            guard let key = copyKeys[command] else { continue }
            for code in key.keyCodes {
                bindings.append((code, key.modifiers, command))
            }
        }
        // Plain keys retain their Carbon IDs. Modified keys include the modifier bits above the key code.
        self.action = { id in
            guard let binding = bindings.first(where: { ($0.key | $0.modifiers) == id }) else { return }
            action(binding.key, binding.command)
        }
        do {
            var type = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
            let pointer = Unmanaged.passUnretained(self).toOpaque()
            let status = InstallEventHandler(GetEventDispatcherTarget(), { _, event, data in
                guard let event, let data else { return OSStatus(eventNotHandledErr) }
                var id = EventHotKeyID()
                let status = GetEventParameter(event, EventParamName(kEventParamDirectObject), EventParamType(typeEventHotKeyID),
                                               nil, MemoryLayout<EventHotKeyID>.size, nil, &id)
                guard status == noErr else { return OSStatus(eventNotHandledErr) }
                let session = Unmanaged<CaptureKeySession>.fromOpaque(data).takeUnretainedValue()
                return MainActor.assumeIsolated {
                    guard id.signature == session.signature else { return OSStatus(eventNotHandledErr) }
                    session.action?(id.id)
                    return noErr
                }
            }, 1, &type, pointer, &handler)
            guard status == noErr else { throw CaptureKeyFailure(status: status) }
            for (key, modifiers, _) in bindings {
                var reference: EventHotKeyRef?
                let id = EventHotKeyID(signature: signature, id: key | modifiers)
                let status = RegisterEventHotKey(key, modifiers, id, GetEventDispatcherTarget(),
                                                OptionBits(kEventHotKeyExclusive), &reference)
                guard status == noErr, let reference else { throw CaptureKeyFailure(status: status) }
                references.append(reference)
            }
        } catch { stop(); throw error }
    }

    func stop() {
        action = nil
        for reference in references { UnregisterEventHotKey(reference) }
        references.removeAll()
        if let handler { RemoveEventHandler(handler) }
        handler = nil
    }

    deinit {
        for reference in references { UnregisterEventHotKey(reference) }
        if let handler { RemoveEventHandler(handler) }
    }
}

private struct CaptureKeyFailure: LocalizedError {
    var status: OSStatus
    var errorDescription: String? { L("无法启用截图快捷键（错误 %d）。", status) }
}

enum CanvasCommand {
    case zoomIn, zoomOut, fit, actualSize, duplicate

    init?(keyCode: Int, modifiers: NSEvent.ModifierFlags) {
        guard modifiers == .command || modifiers == [.command, .shift] else { return nil }
        switch keyCode {
        case kVK_ANSI_Equal, kVK_ANSI_KeypadPlus: self = .zoomIn
        case kVK_ANSI_Minus, kVK_ANSI_KeypadMinus: self = .zoomOut
        case kVK_ANSI_0 where modifiers == .command: self = .fit
        case kVK_ANSI_1 where modifiers == .command: self = .actualSize
        case kVK_ANSI_D where modifiers == .command: self = .duplicate
        default: return nil
        }
    }
}

struct KeyCombination: Codable, Equatable {
    var keyCode: UInt32
    var modifiers: UInt32
    var label: String

    var keyCodes: [UInt32] { [36, 76].contains(keyCode) ? [36, 76] : [keyCode] }

    private static let flags: [(NSEvent.ModifierFlags, Int, String)] = [
        (.control, controlKey, "⌃"), (.option, optionKey, "⌥"), (.shift, shiftKey, "⇧"), (.command, cmdKey, "⌘")
    ]

    var menuModifiers: NSEvent.ModifierFlags {
        Self.flags.reduce(into: []) { result, flag in
            if modifiers & UInt32(flag.1) != 0 { result.insert(flag.0) }
        }
    }

    var menuKey: String {
        switch keyCode {
        case 36, 76: return "\r"
        case 49: return " "
        case 123: return String(UnicodeScalar(NSLeftArrowFunctionKey)!)
        case 124: return String(UnicodeScalar(NSRightArrowFunctionKey)!)
        case 125: return String(UnicodeScalar(NSDownArrowFunctionKey)!)
        case 126: return String(UnicodeScalar(NSUpArrowFunctionKey)!)
        default:
            let name = label.drop(while: { "⌃⌥⇧⌘".contains($0) })
            if name.first == "F", let number = Int(name.dropFirst()), (1...35).contains(number) {
                return String(UnicodeScalar(NSF1FunctionKey + number - 1)!)
            }
            return name.lowercased()
        }
    }

    func matches(_ event: NSEvent) -> Bool {
        keyCodes.contains(UInt32(event.keyCode)) &&
            event.modifierFlags.intersection([.command, .option, .control, .shift]) == menuModifiers
    }

    static func recorded(_ event: NSEvent, keyLabel: String) -> KeyCombination {
        let used = flags.filter { event.modifierFlags.contains($0.0) }
        return KeyCombination(keyCode: UInt32(event.keyCode), modifiers: used.reduce(0) { $0 | UInt32($1.1) },
                              label: used.map(\.2).joined() + keyLabel)
    }

    func conflictsWithEditor(restoring: Bool) -> Bool {
        // Existing menu bindings take precedence over the new canvas commands.
        // Avoid assigning those combinations when recording a new shortcut.
        if !restoring && CanvasCommand(keyCode: Int(keyCode), modifiers: menuModifiers) != nil { return true }
        switch menuModifiers {
        case .command: return [",", "q", "o", "s", "w", "z", "x", "c", "v", "a"].contains(menuKey)
        case [.command, .shift]: return ["s", "z"].contains(menuKey)
        case .option, [.option, .shift]: return (123...126).contains(keyCode)
        default: return false
        }
    }
}

enum ShortcutAction: UInt32, CaseIterable, Identifiable {
    case area = 1, window = 2, fullScreen = 3
    case launcher = 4, scrolling = 5, recording = 6

    case copyImage, copyCompressed, copyText

    static let globalActions: [ShortcutAction] = [.launcher, .area, .window, .fullScreen, .scrolling, .recording]
    static let copyActions: [ShortcutAction] = [.copyImage, .copyCompressed, .copyText]
    static let launcherKey = KeyCombination(keyCode: UInt32(kVK_ANSI_S), modifiers: UInt32(controlKey | optionKey), label: "⌃⌥S")
    static let allCases = globalActions + copyActions
    static let defaultCopyKeys = copyActions.reduce(into: [ShortcutAction: KeyCombination]()) {
        $0[$1] = $1.defaultKey
    }

    var defaultKey: KeyCombination? {
        switch self {
        case .copyImage: KeyCombination(keyCode: 36, modifiers: UInt32(cmdKey), label: "⌘↵")
        case .copyCompressed: KeyCombination(keyCode: 36, modifiers: UInt32(optionKey | cmdKey), label: "⌥⌘↵")
        case .copyText: KeyCombination(keyCode: UInt32(kVK_ANSI_C), modifiers: UInt32(shiftKey | cmdKey), label: "⇧⌘C")
        default: nil
        }
    }

    var isCopyAction: Bool { Self.copyActions.contains(self) }

    var id: UInt32 { rawValue }
    var title: String {
        switch self {
        case .area: return L("区域截图")
        case .window: return L("窗口截图")
        case .fullScreen: return L("全屏截图")
        case .launcher: return L("截图入口")
        case .scrolling: return L("长截屏")
        case .recording: return L("屏幕录制")
        case .copyImage: return L("复制成图")
        case .copyCompressed: return L("压缩复制")
        case .copyText: return L("复制文字")
        }
    }

    fileprivate var storageKey: String {
        switch self {
        // Preserve the original preference so existing shortcuts migrate in place.
        case .area: return "captureShortcut"
        case .window: return "captureShortcut.window"
        case .fullScreen: return "captureShortcut.fullScreen"
        case .launcher: return "captureShortcut.launcher"
        case .scrolling: return "captureShortcut.scrolling"
        case .recording: return "captureShortcut.recording"
        case .copyImage: return "editorShortcut.copyImage"
        case .copyCompressed: return "editorShortcut.copyCompressed"
        case .copyText: return "editorShortcut.copyText"
        }
    }
}

@MainActor
final class HotKey: ObservableObject {
    @Published private(set) var combinations: [ShortcutAction: KeyCombination] = [:]
    @Published var error: String?
    var onTrigger: ((ShortcutAction) -> Void)?
    fileprivate var recordingAction: ShortcutAction?
    fileprivate var recordingHandler: ((KeyCombination) -> Void)?
    private var references: [ShortcutAction: EventHotKeyRef] = [:]
    private var handler: EventHandlerRef?
    private var languageObserver: AnyCancellable?
    private var errorKey: String?
    private let registersShortcuts: Bool

    private let storage: UserDefaults
    @Published private(set) var errorAction: ShortcutAction?

    init(registersShortcuts: Bool = true, storage: UserDefaults = .standard) {
        self.storage = storage
        self.registersShortcuts = registersShortcuts
        languageObserver = NotificationCenter.default.publisher(for: .rimvaLanguageChanged)
            .sink { [weak self] _ in
                guard let self else { return }
                self.error = self.errorKey.map { L($0) }
            }
        // Preview processes display the same bindings without competing for the live app's keys.
        if registersShortcuts {
            var type = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
            let pointer = Unmanaged.passUnretained(self).toOpaque()
            InstallEventHandler(GetApplicationEventTarget(), { _, event, data in
                guard let event, let data else { return OSStatus(eventNotHandledErr) }
                var id = EventHotKeyID()
                let result = GetEventParameter(event, EventParamName(kEventParamDirectObject), EventParamType(typeEventHotKeyID), nil, MemoryLayout<EventHotKeyID>.size, nil, &id)
                guard result == noErr, id.signature == shortcutSignature,
                      let action = ShortcutAction(rawValue: id.id) else { return OSStatus(eventNotHandledErr) }
                let hotKey = Unmanaged<HotKey>.fromOpaque(data).takeUnretainedValue()
                // Carbon dispatches application events on the main thread.
                MainActor.assumeIsolated {
                    if hotKey.recordingAction != nil {
                        // Our registered combinations arrive as Carbon events while recording.
                        if let combination = hotKey.combinations[action] { hotKey.recordingHandler?(combination) }
                    } else { hotKey.onTrigger?(action) }
                }
                return noErr
            }, 1, &type, pointer, &handler)
        }
        var restoredError: (String, ShortcutAction)?
        for action in ShortcutAction.allCases {
            if let data = storage.data(forKey: action.storageKey) {
                if let key = try? JSONDecoder().decode(KeyCombination?.self, from: data) {
                    set(key, for: action, restoring: true)
                }
            } else if let key = action.defaultKey {
                set(key, for: action)
            }
            if let errorKey, let errorAction { restoredError = (errorKey, errorAction) }
        }
        let initializationKey = "captureShortcut.launcher.initialized"
        if !storage.bool(forKey: initializationKey) {
            // Remember first use even when registration fails or the user later clears it.
            storage.set(true, forKey: initializationKey)
            if storage.data(forKey: ShortcutAction.launcher.storageKey) == nil {
                set(ShortcutAction.launcherKey, for: .launcher)
                if let errorKey { restoredError = (errorKey, .launcher) }
            }
        }
        if let (key, action) = restoredError { reportError(key, for: action) }
    }

    deinit {
        for reference in references.values { UnregisterEventHotKey(reference) }
        if let handler { RemoveEventHandler(handler) }
    }

    var copyKeys: [ShortcutAction: KeyCombination] { combinations.filter { $0.key.isCopyAction } }

    func combination(for action: ShortcutAction) -> KeyCombination? { combinations[action] }

    func set(_ next: KeyCombination?, for action: ShortcutAction, restoring: Bool = false) {
        if next == combinations[action] { reportError(nil); return }
        var newReference: EventHotKeyRef?
        if let next {
            let reserved = next.modifiers == UInt32(cmdKey | shiftKey)
                && [UInt32(kVK_ANSI_3), UInt32(kVK_ANSI_4), UInt32(kVK_ANSI_5)].contains(next.keyCode)
            guard !reserved else { reportError("该组合键用于系统截图，请换一个。", for: action); return }
            if next.menuKey.count != 1 {
                reportError("无法使用此按键，请换一个。", for: action)
                return
            }
            if action.isCopyAction && next.conflictsWithEditor(restoring: restoring) {
                reportError("该快捷键与编辑器操作冲突，请换一个。", for: action)
                return
            }
            let duplicate = combinations.contains { other, combination in
                other != action && combination.keyCodes.contains(next.keyCode) && combination.modifiers == next.modifiers
            }
            guard !duplicate else { reportError("该组合键已用于其他截图操作，请换一个。", for: action); return }
            // Keep the working shortcut registered until its replacement succeeds.
            if registersShortcuts && !action.isCopyAction {
                let id = EventHotKeyID(signature: shortcutSignature, id: action.rawValue)
                // Exclusive registration reports an existing owner instead of sharing its keystrokes.
                let result = RegisterEventHotKey(next.keyCode, next.modifiers, id, GetApplicationEventTarget(), OptionBits(kEventHotKeyExclusive), &newReference)
                guard result == noErr else { reportError("快捷键已被占用，请换一个。", for: action); return }
            }
        }
        if let reference = references[action] { UnregisterEventHotKey(reference) }
        references[action] = newReference
        combinations[action] = next
        if next == action.defaultKey {
            storage.removeObject(forKey: action.storageKey)
        } else {
            // JSON null records an explicitly cleared shortcut across launches.
            storage.set(try? JSONEncoder().encode(next), forKey: action.storageKey)
        }
        reportError(nil)
    }

    fileprivate func reportError(_ key: String?, for action: ShortcutAction? = nil) {
        errorAction = key == nil ? nil : action ?? recordingAction
        errorKey = key
        error = key.map { L($0) }
    }
}

struct ShortcutRecorder: NSViewRepresentable {
    @ObservedObject var hotKey: HotKey
    var action: ShortcutAction
    var tint: NSColor? = nil

    func makeNSView(context: Context) -> RecorderButton {
        let view = RecorderButton()
        view.hotKey = hotKey
        view.shortcutAction = action
        view.contentTintColor = tint
        view.refreshLabels()
        return view
    }

    func updateNSView(_ view: RecorderButton, context: Context) {
        view.hotKey = hotKey
        view.shortcutAction = action
        view.contentTintColor = tint
        view.refreshLabels()
    }
}

final class RecorderButton: NSButton {
    weak var hotKey: HotKey?
    var shortcutAction: ShortcutAction = .area
    private var recording = false
    override var acceptsFirstResponder: Bool { true }

    init() {
        super.init(frame: .zero)
        bezelStyle = .inline
        isBordered = false
        setButtonType(.momentaryPushIn)
        focusRingType = .none
        target = self
        action = #selector(beginRecording)
        NotificationCenter.default.addObserver(self, selector: #selector(refreshLabels), name: .rimvaLanguageChanged, object: nil)
        refreshLabels()
    }

    deinit { NotificationCenter.default.removeObserver(self) }
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    @objc func refreshLabels() {
        let combination = hotKey?.combination(for: shortcutAction)
        title = recording ? "…" : combination?.label ?? L("录入")
        font = combination != nil && !recording
            ? .monospacedSystemFont(ofSize: 12, weight: .regular)
            : .systemFont(ofSize: 12)
        setAccessibilityLabel(shortcutAction.title)
        setAccessibilityValue(recording ? L("按下组合键…") : title)
        toolTip = recording ? L("按下组合键…") : L("点击录入快捷键")
        invalidateIntrinsicContentSize()
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        let palette = Preferences.shared.palette
        let labelFont = font ?? NSFont.systemFont(ofSize: 12)
        let labelSize = (title as NSString).size(withAttributes: [.font: labelFont])
        // The hit area stays generous while the keycap hugs its label.
        let width = min(bounds.width - 1, max(44, ceil(labelSize.width) + 18))
        let rect = NSRect(x: bounds.maxX - width - 0.5, y: bounds.midY - 12, width: width, height: 24)
        let shape = NSBezierPath(roundedRect: rect, xRadius: 4, yRadius: 4)
        (recording || isHighlighted ? palette.selection : palette.elevated).setFill()
        shape.fill()
        let focused = window?.firstResponder === self
        (recording || focused ? palette.accent : palette.separator).setStroke()
        shape.lineWidth = recording || focused ? 1 : 0.5
        shape.stroke()
        let labelRect = NSRect(x: rect.midX - labelSize.width / 2, y: rect.midY - labelSize.height / 2,
                               width: labelSize.width, height: labelSize.height)
        (title as NSString).draw(in: labelRect, withAttributes: [.font: labelFont, .foregroundColor: recording ? palette.accentText : contentTintColor ?? palette.text])
    }

    override func becomeFirstResponder() -> Bool {
        let result = super.becomeFirstResponder()
        needsDisplay = true
        return result
    }

    @objc private func beginRecording() {
        guard window?.makeFirstResponder(self) == true else { return }
        recording = true
        hotKey?.recordingAction = shortcutAction
        hotKey?.recordingHandler = { [weak self] combination in self?.record(combination) }
        hotKey?.reportError(nil)
        refreshLabels()
    }

    override func resignFirstResponder() -> Bool {
        let resigned = super.resignFirstResponder()
        if resigned { stopRecording() }
        return resigned
    }

    override func viewWillMove(toWindow newWindow: NSWindow?) {
        if let window {
            NotificationCenter.default.removeObserver(self, name: NSWindow.didResignKeyNotification, object: window)
            stopRecording()
        }
        if let newWindow {
            NotificationCenter.default.addObserver(self, selector: #selector(stopRecording),
                                                   name: NSWindow.didResignKeyNotification, object: newWindow)
        }
        super.viewWillMove(toWindow: newWindow)
    }

    @objc private func stopRecording() {
        guard recording else { return }
        recording = false
        if hotKey?.recordingAction == shortcutAction {
            hotKey?.recordingAction = nil
            hotKey?.recordingHandler = nil
        }
        refreshLabels()
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        guard recording else { return super.performKeyEquivalent(with: event) }
        keyDown(with: event)
        return true
    }

    override func keyDown(with event: NSEvent) {
        guard recording else {
            if event.keyCode == 49 || event.keyCode == 36 { beginRecording() }
            else { super.keyDown(with: event) }
            return
        }
        if event.keyCode == 53 { window?.makeFirstResponder(nil); return }
        if event.keyCode == 48 {
            if event.modifierFlags.contains(.shift) { window?.selectPreviousKeyView(self) }
            else { window?.selectNextKeyView(self) }
            return
        }
        if event.keyCode == 51 || event.keyCode == 117 {
            hotKey?.set(nil, for: shortcutAction)
            window?.makeFirstResponder(nil)
            return
        }
        let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        guard flags.contains(.command) || flags.contains(.control) || flags.contains(.option) else {
            hotKey?.reportError("请搭配 ⌘、⌃ 或 ⌥ 录入。")
            return
        }
        record(.recorded(event, keyLabel: keyLabel(for: event)))
    }

    private func record(_ combination: KeyCombination) {
        hotKey?.set(combination, for: shortcutAction)
        if hotKey?.error == nil { window?.makeFirstResponder(nil) }
    }

    private func keyLabel(for event: NSEvent) -> String {
        switch event.keyCode {
        case 36, 76: return "↵"
        case 49: return "Space"
        case 123: return "←"
        case 124: return "→"
        case 125: return "↓"
        case 126: return "↑"
        default:
            if let scalar = event.charactersIgnoringModifiers?.unicodeScalars.first,
               scalar.value >= 0xF704 && scalar.value <= 0xF726 {
                return "F\(scalar.value - 0xF704 + 1)"
            }
            return event.characters(byApplyingModifiers: [])?.uppercased() ?? ""
        }
    }
}
