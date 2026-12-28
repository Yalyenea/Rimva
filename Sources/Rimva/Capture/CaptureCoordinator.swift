import AppKit
import ScreenCaptureKit
import RimvaCore

@MainActor
enum CaptureMode {
    case region, window, fullScreen, scrolling, recording
}

enum CaptureAction {
    case capture, edit, original, compressed

    init(shortcut: ShortcutAction?) {
        switch shortcut {
        case .copyImage: self = .original
        case .copyCompressed: self = .compressed
        default: self = .capture
        }
    }
}

@MainActor
final class CaptureCoordinator {
    var onCapture: ((CGImage, CaptureAction, CGRect?, CGRect?) -> Void)?
    var onRecordingEnd: ((Result<URL?, Error>) -> Void)?
    var onCancel: (() -> Void)?
    var onError: ((Error) -> Void)?
    var onCopyText: ((CGImage) async throws -> Bool)?
    var onTextCopied: (() -> Void)?
    private(set) var isCapturing = false
    var isRecording: Bool { recordingSession != nil }

    private var captureTask: Task<Void, Never>?
    private var sessionID: UUID?
    private var panels: [CapturePanel] = []
    private var views: [CaptureSelectionView] = []
    private var keyMonitor: Any?
    private var screenObserver: NSObjectProtocol?
    private var workspaceObservers: [NSObjectProtocol] = []
    private let windowKeys = CaptureKeySession(signature: 0x52494D57)
    private var mode: CaptureMode = .region
    private weak var activeView: CaptureSelectionView?
    private var scrollingSession: ScrollingCaptureSession?
    private var recordingSession: ScreenRecordingSession?
    private var includesCursor = false
    private var copyKeys: [ShortcutAction: KeyCombination] = [:]

    static var permissionGranted: Bool { CGPreflightScreenCaptureAccess() }
    static func requestPermission() -> Bool { CGRequestScreenCaptureAccess() }
    static func openPermissionSettings() {
        guard let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture") else { return }
        NSWorkspace.shared.open(url)
    }

    func start(_ mode: CaptureMode, includesCursor: Bool, copyKeys: [ShortcutAction: KeyCombination]) {
        guard !isCapturing else { return }
        guard Self.permissionGranted || Self.requestPermission() else {
            onError?(CaptureFailure.permission)
            return
        }
        isCapturing = true
        self.mode = mode
        self.includesCursor = includesCursor
        self.copyKeys = copyKeys
        let id = UUID()
        sessionID = id
        let pointer = NSEvent.mouseLocation
        captureTask = Task { [weak self] in
            guard let self else { return }
            do {
                let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
                try Task.checkCancellation()
                guard self.sessionID == id else { return }
                guard !content.displays.isEmpty else { throw CaptureFailure.noDisplay }
                let screens = NSScreen.screens
                let targetScreens = mode == .fullScreen
                    ? screens.filter { $0.frame.contains(pointer) }
                    : screens
                guard !targetScreens.isEmpty else { throw CaptureFailure.noDisplay }
                let ownWindows = content.windows.filter { $0.owningApplication?.processID == ProcessInfo.processInfo.processIdentifier }
                if mode == .window {
                    // Only enumerate metadata. The window picker observes the live desktop.
                    try self.showSelection(targetScreens.map { ($0, nil) }, windows: content.windows)
                    return
                }
                var snapshots: [(NSScreen, CGImage?)] = []
                // Freeze every display before showing any overlay, so the overlay cannot enter another capture.
                for screen in targetScreens {
                    guard let number = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber,
                          let display = content.displays.first(where: { $0.displayID == number.uint32Value }) else {
                        throw CaptureFailure.noDisplay
                    }
                    let filter = SCContentFilter(display: display, excludingWindows: ownWindows)
                    let configuration = SCStreamConfiguration()
                    configuration.width = max(1, Int((filter.contentRect.width * CGFloat(filter.pointPixelScale)).rounded()))
                    configuration.height = max(1, Int((filter.contentRect.height * CGFloat(filter.pointPixelScale)).rounded()))
                    configuration.showsCursor = includesCursor
                    configuration.captureResolution = .best
                    let image = try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: configuration)
                    try Task.checkCancellation()
                    guard self.sessionID == id else { return }
                    snapshots.append((screen, image))
                }
                try self.showSelection(snapshots, windows: content.windows)
            } catch is CancellationError {
                // cancel() already releases the session and calls its completion.
            } catch {
                guard self.sessionID == id else { return }
                self.cleanUp()
                self.onError?(CaptureFailure.capture(error.localizedDescription))
            }
        }
    }

    func cancel() {
        guard isCapturing else { return }
        if let recordingSession {
            // Keep this capture busy until the stream and temporary output are closed.
            recordingSession.cancel()
            return
        }
        cleanUp()
        onCancel?()
    }

    func cancelSelection() {
        // Context changes dismiss selection; live scrolling owns a separate session.
        guard !panels.isEmpty else { return }
        cancel()
    }

    func stopRecording() { recordingSession?.stop() }

    static func isSelectableWindow(layer: Int, frame: CGRect, ownerPID: pid_t?) -> Bool {
        layer >= 0 && layer < Int(CGWindowLevelForKey(.screenSaverWindow))
            && frame.width.isFinite && frame.height.isFinite && frame.width >= 24 && frame.height >= 24
            && ownerPID != ProcessInfo.processInfo.processIdentifier
    }

    private func showSelection(_ snapshots: [(NSScreen, CGImage?)], windows: [SCWindow]) throws {
        let primaryTop = NSScreen.screens.first?.frame.maxY ?? 0
        let recognizesElements = mode == .region && CaptureElementLookup.permissionGranted
        // The Core Graphics list supplies front-to-back order; ScreenCaptureKit does not promise an order.
        let orderedIDs = (CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] ?? [])
            .compactMap { ($0[kCGWindowNumber as String] as? NSNumber)?.uint32Value }
        let rank = Dictionary(orderedIDs.enumerated().map { ($0.element, $0.offset) }, uniquingKeysWith: min)
        let selectable = windows.filter {
            $0.isOnScreen && Self.isSelectableWindow(layer: $0.windowLayer, frame: $0.frame,
                                                    ownerPID: $0.owningApplication?.processID)
        }.sorted { (rank[$0.windowID] ?? Int.max) < (rank[$1.windowID] ?? Int.max) }
        for (screen, image) in snapshots {
            let screenLeft = screen.frame.minX
            let screenBottomFromTop = primaryTop - screen.frame.minY
            // ScreenCaptureKit and AX count down from the primary display's top;
            // the overlay counts up from its own display's bottom.
            func overlayRect(_ rect: CGRect) -> NSRect {
                NSRect(x: rect.minX - screenLeft, y: screenBottomFromTop - rect.maxY,
                       width: rect.width, height: rect.height)
            }
            let windowRects = selectable.map { overlayRect($0.frame) }
            let view = CaptureSelectionView(image: image, size: screen.frame.size, windowRects: windowRects)
            if recognizesElements {
                view.elementLookup = { index, localPoint, completion in
                    let window = selectable[index]
                    guard let processID = window.owningApplication?.processID else { completion(nil); return }
                    let point = CGPoint(x: screenLeft + localPoint.x, y: screenBottomFromTop - localPoint.y)
                    CaptureElementLookup.shared.find(in: .init(processID: processID, frame: window.frame), at: point) { hit in
                        completion(hit.map { .init(rect: overlayRect($0.rect), isText: $0.isText) })
                    }
                }
            }
            // visibleFrame excludes the menu bar and Dock; safeAreaInsets also covers the notch
            // when the menu bar is hidden. Convert global screen coordinates to this overlay.
            let insets = screen.safeAreaInsets
            let safeFrame = NSRect(x: screen.frame.minX + insets.left, y: screen.frame.minY + insets.bottom,
                                   width: screen.frame.width - insets.left - insets.right,
                                   height: screen.frame.height - insets.top - insets.bottom)
            view.toolbarSafeBounds = screen.visibleFrame.intersection(safeFrame)
                .offsetBy(dx: -screen.frame.minX, dy: -screen.frame.minY)
            view.copyKeys = copyKeys
            view.isWindowMode = mode == .window
            view.isScrollingMode = mode == .scrolling
            view.isRecordingMode = mode == .recording
            view.isFullScreenMode = mode == .fullScreen
            view.onActivate = { [weak self, weak view] in
                guard let self, let view, self.activeView !== view else { return }
                self.activeView = view
                self.views.filter { $0 !== view }.forEach { $0.clearSelection() }
            }
            view.onConfirm = { [weak self, weak view] action in
                guard let self, let view else { return }
                if self.mode == .window {
                    guard let index = view.selectedWindowIndex else { NSSound.beep(); return }
                    self.captureWindow(selectable[index], action: action)
                    return
                }
                if self.mode == .scrolling {
                    guard view.canConfirm, let region = view.selectedRect else { NSSound.beep(); return }
                    self.beginScrolling(screen: screen, region: region)
                    return
                }
                if self.mode == .recording {
                    guard view.canConfirm, let region = view.selectedRect else { NSSound.beep(); return }
                    self.beginRecording(screen: screen, region: region)
                    return
                }
                guard let image = view.selectedImage() else { NSSound.beep(); return }
                let frame = view.selectedRect?.offsetBy(dx: screen.frame.minX, dy: screen.frame.minY)
                self.finish(image, action: action, sourceFrame: frame)
            }
            view.onCancel = { [weak self] in self?.cancel() }
            view.onCopyText = { [weak self, weak view] in
                guard let self, let view, let image = view.selectedImage(), let copyText = self.onCopyText,
                      let id = self.sessionID else { return }
                view.dismissPrecisionControls()
                view.setTextRecognitionState(isRecognizing: true)
                self.captureTask = Task { [weak self, weak view] in
                    guard let self, let view else { return }
                    do {
                        let copied = try await copyText(image)
                        try Task.checkCancellation()
                        guard self.sessionID == id else { return }
                        if copied {
                            self.cleanUp()
                            self.onTextCopied?()
                        } else {
                            view.setTextRecognitionState(isRecognizing: false, message: L("未识别到文字"))
                        }
                    } catch is CancellationError {
                        if self.sessionID == id { view.setTextRecognitionState(isRecognizing: false) }
                    } catch let error as ExportError {
                        guard self.sessionID == id else { return }
                        view.setTextRecognitionState(isRecognizing: false, message: error.localizedDescription)
                    } catch {
                        guard self.sessionID == id else { return }
                        view.setTextRecognitionState(isRecognizing: false, message: L("文字识别失败，请重试。"))
                    }
                }
            }
            let panel = CapturePanel(contentRect: screen.frame, styleMask: [.borderless, .nonactivatingPanel],
                                     backing: .buffered, defer: false)
            panel.acceptsSelectionKeys = mode != .window
            panel.onCancel = { [weak self] in self?.cancel() }
            panel.isReleasedWhenClosed = false
            panel.level = .screenSaver
            panel.collectionBehavior = [.fullScreenAuxiliary, .stationary, .transient, .ignoresCycle]
            panel.isOpaque = mode != .window
            panel.backgroundColor = mode == .window ? .clear : .black
            // Explicitly register transparent pixels for clicks; otherwise the live
            // window-shaped hole can pass the click through to the original app.
            panel.ignoresMouseEvents = false
            panel.hasShadow = false
            panel.acceptsMouseMovedEvents = true
            panel.contentView = view.makeContentView()
            panels.append(panel)
            views.append(view)
            panel.setFrame(screen.frame, display: false)
        }
        if mode == .window || mode == .scrolling {
            // Hover selection accepts Return without making Rimva's windows key.
            let keys: [UInt32] = mode == .window ? [53, 36, 76, 49] : [53, 36, 76]
            try windowKeys.start(keys, copyKeys: mode == .window ? copyKeys : [:]) { [weak self] key, command in
                guard let self else { return }
                switch (key, command) {
                case (53, nil): self.cancel()
                case (49, nil): self.switchMode()
                default:
                    if let view = self.activeView, view.window?.firstResponder is NSTextView {
                        view.window?.makeFirstResponder(view)
                        return
                    }
                    if self.activeView?.canConfirm == true { self.activeView?.onConfirm?(CaptureAction(shortcut: command)) }
                    else { NSSound.beep() }
                }
            }
        } else {
            keyMonitor = NSEvent.addLocalMonitorForEvents(matching: [.keyDown, .flagsChanged]) { [weak self] event in
                guard let self else { return event }
                if event.type == .flagsChanged {
                    for view in self.views { view.optionHeld = event.modifierFlags.contains(.option) }
                    return event
                }
                if self.activeView?.handleCopyShortcut(event) == true { return nil }
                // Text fields keep their editing keys; the capture panel owns Escape.
                if event.window?.firstResponder is NSTextView { return event }
                guard event.modifierFlags.intersection([.command, .option, .control, .shift]).isEmpty else { return event }
                switch event.keyCode {
                case 36, 76:
                    if self.activeView?.canConfirm == true { self.activeView?.onConfirm?(.capture) }
                    else { NSSound.beep() }
                    return nil
                case 49:
                    guard self.mode == .region else { return nil }
                    self.switchMode()
                    return nil
                default: return event
                }
            }
        }
        let selectionID = sessionID
        screenObserver = NotificationCenter.default.addObserver(forName: NSApplication.didChangeScreenParametersNotification, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in
                guard let self, self.sessionID == selectionID, self.recordingSession == nil else { return }
                self.cancel()
            }
        }
        let workspace = NSWorkspace.shared.notificationCenter
        for name in [NSWorkspace.didActivateApplicationNotification, NSWorkspace.activeSpaceDidChangeNotification] {
            workspaceObservers.append(workspace.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                Task { @MainActor in
                    guard let self, self.sessionID == selectionID, self.recordingSession == nil else { return }
                    if name == NSWorkspace.activeSpaceDidChangeNotification { self.cancel() }
                    else { self.cancelSelection() }
                }
            })
        }
        panels.forEach { $0.orderFrontRegardless() }
        if let view = views.first(where: { $0.window?.frame.contains(NSEvent.mouseLocation) == true }), let panel = view.window {
            activeView = view
            if mode != .window && mode != .scrolling {
                panel.makeKey()
                panel.makeFirstResponder(view)
            }
            view.updateHoverSelection(at: view.convert(panel.convertPoint(fromScreen: NSEvent.mouseLocation), from: nil))
        }
    }

    private func switchMode() {
        let next: CaptureMode = mode == .window ? .region : .window
        let cursor = includesCursor
        cleanUp()
        start(next, includesCursor: cursor, copyKeys: copyKeys)
    }

    private func captureWindow(_ window: SCWindow, action: CaptureAction) {
        guard let id = sessionID else { return }
        let sourceFrame = CGRect(x: window.frame.minX, y: (NSScreen.screens.first?.frame.maxY ?? 0) - window.frame.maxY,
                                 width: window.frame.width, height: window.frame.height)
        closeSelection()
        captureTask = Task { [weak self] in
            guard let self else { return }
            do {
                let result = try await NativeWindowCapture.capture(of: window.windowID, includesCursor: self.includesCursor)
                try Task.checkCancellation()
                guard self.sessionID == id else { return }
                self.finish(result.image, action: action, windowBounds: result.windowBounds, sourceFrame: sourceFrame)
            } catch is CancellationError {
                // Cancellation already released the capture session.
            } catch {
                guard self.sessionID == id else { return }
                self.cleanUp()
                self.onError?(CaptureFailure.capture(error.localizedDescription))
            }
        }
    }

    private func finish(_ image: CGImage, action: CaptureAction, windowBounds: CGRect? = nil, sourceFrame: CGRect? = nil) {
        cleanUp()
        onCapture?(image, action, windowBounds, sourceFrame)
    }

    private func beginScrolling(screen: NSScreen, region: NSRect) {
        guard region.width >= 40, region.height >= 80 else {
            NSSound.beep()
            return
        }
        closeSelection()
        // Closing the nonactivating selector restores the content's focus without
        // activating its application (which can switch to another Space).
        let session = ScrollingCaptureSession(screen: screen, region: region, includesCursor: includesCursor, copyKeys: copyKeys)
        let sourceFrame = region.offsetBy(dx: screen.frame.minX, dy: screen.frame.minY)
        session.onComplete = { [weak self] image, action in
            self?.finish(image, action: action, sourceFrame: sourceFrame)
        }
        session.onCancel = { [weak self] in self?.cancel() }
        session.onReselect = { [weak self] in
            guard let self else { return }
            let cursor = self.includesCursor
            self.cleanUp()
            self.start(.scrolling, includesCursor: cursor, copyKeys: self.copyKeys)
        }
        session.onError = { [weak self] error in
            guard let self else { return }
            self.cleanUp()
            self.onError?(error)
        }
        scrollingSession = session
        session.start()
    }

    private func beginRecording(screen: NSScreen, region: NSRect) {
        closeSelection()
        let session = ScreenRecordingSession()
        recordingSession = session
        session.onEnd = { [weak self] result in
            guard let self else { return }
            self.cleanUp()
            self.onRecordingEnd?(result)
        }
        session.start(screen: screen, region: region, includesCursor: includesCursor)
    }

    private func cleanUp() {
        sessionID = nil
        captureTask?.cancel()
        captureTask = nil
        scrollingSession?.stop()
        scrollingSession = nil
        recordingSession = nil
        closeSelection()
        if let screenObserver { NotificationCenter.default.removeObserver(screenObserver) }
        screenObserver = nil
        let workspace = NSWorkspace.shared.notificationCenter
        workspaceObservers.forEach { workspace.removeObserver($0) }
        workspaceObservers.removeAll()
        isCapturing = false
    }

    private func closeSelection() {
        windowKeys.stop()
        if let keyMonitor { NSEvent.removeMonitor(keyMonitor) }
        keyMonitor = nil
        panels.forEach { $0.orderOut(nil); $0.contentView = nil; $0.close() }
        panels.removeAll()
        views.removeAll()
        activeView = nil
        NSCursor.arrow.set()
    }
}

private enum CaptureFailure: LocalizedError {
    case permission, noDisplay, capture(String)
    var errorDescription: String? {
        switch self {
        case .permission: return L("需要屏幕录制权限。请在系统设置中允许 Rimva 录制屏幕，再重新截图。")
        case .noDisplay: return L("无法找到可截图的显示器。请检查显示器连接后重试。")
        case .capture(let reason): return L("截图失败：%@", reason)
        }
    }
}

@MainActor
final class CapturePanel: NSPanel {
    var onCancel: (() -> Void)?
    var acceptsSelectionKeys = true
    override var canBecomeKey: Bool { acceptsSelectionKeys }
    override var canBecomeMain: Bool { false }

    override func sendEvent(_ event: NSEvent) {
        // Handle Escape before the focused control, including the dimensions field editor.
        if event.type == .keyDown, event.keyCode == 53 {
            cancelOperation(nil)
            return
        }
        super.sendEvent(event)
    }

    override func cancelOperation(_ sender: Any?) { onCancel?() }
}
