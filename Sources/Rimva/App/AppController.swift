import AppKit
import Carbon
import Combine
import Darwin
import SwiftUI
import RimvaCore
import UniformTypeIdentifiers

@MainActor
final class AppController: NSObject, NSApplicationDelegate, NSWindowDelegate, NSMenuItemValidation {
    let session = EditorSession()
    let preferences = Preferences.shared
    let updates = AppUpdates()
    let hotKey: HotKey
    let history: CaptureHistory
    private let capture = CaptureCoordinator()
    private var copyMenuItems: [ShortcutAction: NSMenuItem] = [:]
    private let captureLauncher = CaptureLauncher()
    private let captureFeedback = CaptureFeedback()
    private let captureTransition = CaptureTransition()
    private var latestCapture: CaptureHistory.Entry?
    private var historyImageTask: Task<Void, Never>?
    private var imageCopyTask: Task<Void, Never>?
    private var historyLoadTask: Task<Void, Never>?
    private var idleMemoryTask: Task<Void, Never>?
    private var captureOutputTask: Task<Void, Never>?
    private var textCopyTask: Task<Void, Never>?
    private var textCopyRevision: UInt64?
    private var textCopyID: UUID?
    private var saveTask: Task<Bool, Never>?
    private var captureRevision: UInt64?
    private var confirmingClose = false
    private var approvedClose = false
    private var clipboardRevision: UInt64 = 0
    private var historyDirectorySubscription: AnyCancellable?
    private var editorWindow: NSWindow?
    private var settingsWindow: NSWindow?
    private var statusItem: NSStatusItem?
    private var languageSubscription: AnyCancellable?
    private var menuBarSubscription: AnyCancellable?
    private var shortcutSubscription: AnyCancellable?
    private var themeSubscription: AnyCancellable?
    private var documentSubscription: AnyCancellable?
    private weak var captureKeyWindow: NSWindow?
    private var previousApplication: NSRunningApplication?

    init(hotKey: HotKey? = nil, history: CaptureHistory? = nil) {
        self.hotKey = hotKey ?? HotKey()
        self.history = history ?? CaptureHistory()
        super.init()
        self.history.onError = { [weak self] error in
            self?.showError(NSError(domain: "Rimva.CaptureHistory", code: 1,
                                    userInfo: [NSLocalizedDescriptionKey: L("截图记录保存失败：%@", error.localizedDescription)]))
        }
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.accessory)
        NSApp.appearance = preferences.appearance.native
        updates.start { [weak self] in
            guard let self else { return false }
            return self.capture.isCapturing || self.capture.isRecording || self.captureLauncher.isVisible
        }
        // History is refreshed when opened; quiet startup needs no directory scan.
        historyDirectorySubscription = preferences.$saveFolder.removeDuplicates().dropFirst().sink { [weak self] folder in
            guard let self, self.session.historyShown else { return }
            self.loadCaptureHistory(from: folder)
        }
        documentSubscription = session.objectWillChange.sink { [weak self] _ in
            // Published values are delivered before assignment; inspect the completed change.
            DispatchQueue.main.async {
                guard let self else { return }
                self.editorWindow?.isDocumentEdited = self.session.hasUnsavedChanges
                self.session.refreshClipboardStatus()
                if self.textCopyRevision != nil, self.session.revision != self.textCopyRevision { self.cancelTextCopy() }
            }
        }
        buildMenus()
        languageSubscription = NotificationCenter.default.publisher(for: .rimvaLanguageChanged).sink { [weak self] _ in
            self?.buildMenus()
            self?.settingsWindow?.title = L("Rimva 设置")
            // SwiftUI recreates the editor content when its language changes.
            DispatchQueue.main.async { self?.alignEditorWindowControls() }
        }
        themeSubscription = NotificationCenter.default.publisher(for: .rimvaThemeChanged).sink { [weak self] _ in
            guard let self else { return }
            self.session.refreshClipboardStatus()
            self.editorWindow?.isDocumentEdited = self.session.hasUnsavedChanges
            for window in [self.editorWindow, self.settingsWindow].compactMap({ $0 }) {
                window.backgroundColor = self.preferences.palette.background
                window.contentView?.needsDisplay = true
            }
        }
        menuBarSubscription = preferences.$hidesMenuBarIcon.removeDuplicates().sink { [weak self] hidden in
            self?.updateStatusItem(hidden: hidden)
        }
        shortcutSubscription = hotKey.$combinations.dropFirst().sink { [weak self] combinations in
            self?.updateStatusMenuShortcuts(combinations)
            self?.updateCopyMenuShortcuts(combinations)
        }
        capture.onCapture = { [weak self] image, action, bounds, sourceFrame in
            self?.finishCapture(image, action: action, windowBounds: bounds, sourceFrame: sourceFrame)
        }
        capture.onRecordingEnd = { [weak self] result in
            guard let self else { return }
            self.restoreCaptureContext()
            switch result {
            case .success(.some(let url)): self.captureFeedback.show(message: L("已保存"), savedFile: url)
            case .success(.none): break
            case .failure(let error): self.showError(error)
            }
        }
        capture.onCancel = { [weak self] in self?.restoreCaptureContext(restoresFocus: NSApp.isActive) }
        capture.onCopyText = { [weak self] image in
            guard let self else { throw CancellationError() }
            let version = self.beginClipboardWrite()
            let boardVersion = NSPasteboard.general.changeCount
            let text = try await TextRecognition.recognize(image)
            try Task.checkCancellation()
            guard self.clipboardRevision == version, NSPasteboard.general.changeCount == boardVersion else {
                throw CancellationError()
            }
            guard !text.isEmpty else { return false }
            try ImageExporter.copy(text: text)
            return true
        }
        capture.onTextCopied = { [weak self] in
            guard let self else { return }
            self.restoreCaptureContext()
            self.captureFeedback.show(message: L("已复制文字"))
        }
        capture.onError = { [weak self] error in
            guard let self else { return }
            self.restoreCaptureContext(); self.preferences.refreshSystemStatus(); self.showError(error, captureFailure: true)
        }
        hotKey.onTrigger = { [weak self] action in
            guard let self else { return }
            if self.capture.isRecording {
                if action == .recording { self.capture.stopRecording() }
                return
            }
            // The same global key must also release an unfinished or hidden capture.
            if self.capture.isCapturing { self.capture.cancel(); return }
            let mode: CaptureMode
            switch action {
            case .launcher: self.showCaptureLauncher(); return
            case .area: mode = .region
            case .window: mode = .window
            case .fullScreen: mode = .fullScreen
            case .scrolling: mode = .scrolling
            case .recording: mode = .recording
            case .copyImage, .copyCompressed, .copyText: return
            }
            self.startCapture(mode)
        }
        let arguments = ProcessInfo.processInfo.arguments
        if arguments.contains("--demo"), let image = SampleImage.make() { session.load(image) }
        // Login items receive an open-application event with the login launch marker.
        // Manual launches remain a way back into settings when the menu icon is hidden.
        if !Self.isLoginLaunch(NSAppleEventManager.shared().currentAppleEvent) { showEditor() }
        if let index = arguments.firstIndex(of: "--image"), arguments.indices.contains(index + 1) {
            importImage(URL(fileURLWithPath: arguments[index + 1]))
        }
    }

    static func isLoginLaunch(_ event: NSAppleEventDescriptor?) -> Bool {
        event?.eventID == kAEOpenApplication &&
            event?.paramDescriptor(forKeyword: keyAEPropData)?.enumCodeValue == keyAELaunchedAsLogInItem
    }

    func finishCapture(_ image: CGImage, action: CaptureAction = .capture, windowBounds: CGRect? = nil,
                       expectedRevision: UInt64? = nil, sourceFrame: CGRect? = nil) {
        cancelImageLoad()
        let revision = expectedRevision ?? captureRevision ?? session.revision
        let style = preferences.defaultStyle
        let appearance = preferences.renderAppearance
        let copy = action == .original || action == .compressed || preferences.automaticCopy
        let compress = action == .compressed || (copy && action != .original && preferences.compressAutomaticCopy)
        let quality = compress ? preferences.copyQuality : nil
        let boardVersion = NSPasteboard.general.changeCount
        let clipboardVersion = beginClipboardWrite()
        let save = preferences.automaticSave
        let folder = preferences.saveFolder
        let open = action == .edit || preferences.opensEditorAfterCapture
        // Serialize completed captures without dropping a frame or overlapping large exports.
        let previous = captureOutputTask
        captureOutputTask = Task {
            await previous?.value
            await self.processCapture(image, windowBounds: windowBounds, revision: revision,
                                      style: style, appearance: appearance, copy: copy, quality: quality, save: save,
                                      boardVersion: boardVersion, folder: folder, open: open,
                                      clipboardVersion: clipboardVersion, sourceFrame: sourceFrame)
        }
    }

    func waitForPendingWork() async {
        await captureOutputTask?.value
        _ = await saveTask?.value
        await historyImageTask?.value
        await imageCopyTask?.value
        await textCopyTask?.value
    }

    private func processCapture(_ image: CGImage, windowBounds: CGRect?, revision: UInt64,
                                style: RimvaCore.BackgroundStyle, appearance: RenderAppearance,
                                copy: Bool, quality: CopyQuality?, save: Bool, boardVersion: Int,
                                folder: URL, open: Bool, clipboardVersion: UInt64,
                                sourceFrame: CGRect?) async {
        var outputError: Error?
        var copyMessage: String?
        var clipboardImage: ClipboardImage?
        var savedFile: URL?
        var saveData: Data?
        @Sendable func renderCapture() throws -> CGImage {
            try ImageRenderer.render(image: image, state: EditState(windowBounds: windowBounds),
                                     style: style, appearance: appearance)
        }
        if copy {
            do {
                let (png, result) = try await Task.detached(priority: .userInitiated) {
                    try autoreleasepool {
                        let rendered = try renderCapture()
                        let png = try ImageExporter.png(rendered)
                        // Keep the full PNG available for saving even if compression fails.
                        let result = Result { try ClipboardImage.make(rendered, quality: quality, originalPNG: png) }
                        return (png, result)
                    }
                }.value
                if save { saveData = png }
                clipboardImage = try result.get()
            } catch { outputError = error }
        }
        if save, !copy || saveData != nil {
            do {
                let url = try await Task.detached(priority: .userInitiated) { [saveData] in
                    if let saveData { return try ImageExporter.saveAutomatically(png: saveData, in: folder) }
                    return try autoreleasepool { try ImageExporter.saveAutomatically(renderCapture(), in: folder) }
                }.value
                preferences.lastSavedURL = url
                savedFile = url
            } catch { outputError = error }
        }
        let entry = history.record(image, savedFile: savedFile, windowBounds: windowBounds)
        if let output = clipboardImage {
            var source = savedFile
            // The history archive contains the original, without any rendered effects.
            if source == nil, !style.enabled, !style.rounded || style.radius == 0, style.contentOpacity == 1 {
                source = await history.originalFileURL(for: entry)
            }
            do {
                if clipboardRevision == clipboardVersion,
                   try ImageExporter.copy(output, fileURL: source, ifUnchangedSince: boardVersion) {
                    copyMessage = quality == nil ? L("已复制") : output.message(includeDimensions: false)
                }
            } catch { outputError = error }
        }
        // History owns pixels until its write succeeds; an idle app only needs the entry.
        latestCapture = entry
        // Editing or importing during capture/export must never lose the current document.
        let replacesDocument = session.revision == revision && preferences.renderAppearance == appearance
        if !replacesDocument {
            clearCaptureContext()
            if let outputError { showError(outputError) }
        } else if open || outputError != nil || (copyMessage == nil && savedFile == nil) {
            session.load(image, windowBounds: windowBounds)
            session.style = style
            session.captureID = entry.id
            if copyMessage != nil { session.markCopied() }
            if let savedFile { session.markSaved(to: savedFile) }
            clearCaptureContext()
            showEditor()
            if let outputError { showError(outputError) }
            else {
                if copy && copyMessage == nil { session.notify(L("剪贴板已更改，未覆盖新内容。")) }
                if let sourceFrame { animateCapture(image, from: sourceFrame, windowBounds: windowBounds) }
            }
        } else {
            // A completed quick capture must not prompt to save again on the next capture.
            session.releaseImage()
            // A quick capture returns to the original app without leaving the editor in front.
            editorWindow?.orderOut(nil)
            settingsWindow?.orderOut(nil)
            editorWindow?.contentView = nil
            settingsWindow?.contentView = nil
            BackgroundImages.clearDecodedCache()
            scheduleIdleMemoryReclaim()
            if let previousApplication, previousApplication.processIdentifier != ProcessInfo.processInfo.processIdentifier {
                previousApplication.activate(options: [])
            } else {
                NSApp.hide(nil)
            }
            clearCaptureContext()
        }
        if copyMessage != nil || savedFile != nil || !replacesDocument {
            let message = copyMessage ?? (savedFile == nil ? L("已加入截图记录") : L("已保存"))
            captureFeedback.show(message: message, savedFile: savedFile) { [weak self] in
                self?.openCapture(entry, fromHistory: false)
            }
        }
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool { showEditor(); return true }
    func application(_ sender: NSApplication, openFile filename: String) -> Bool { importImage(URL(fileURLWithPath: filename)); return true }

    func applicationDidResignActive(_ notification: Notification) {
        capture.cancelSelection()
    }

    func showEditor() {
        idleMemoryTask?.cancel()
        captureLauncher.close()
        captureFeedback.close()
        if editorWindow == nil {
            let window = makeWindow(size: CGSize(width: 1008, height: 650), title: "Rimva", resizable: true, editorSession: session)
            window.minSize = CGSize(width: 800, height: 520)
            window.delegate = self
            editorWindow = window
        }
        if let window = editorWindow, window.contentView == nil {
            let frame = window.frame
            let hosting = NSHostingView(rootView: EditorView(session: session, controller: self))
            // Localization changes text lengths, never the user's window size.
            hosting.sizingOptions = []
            window.contentView = hosting
            window.setFrame(frame, display: false)
        }
        let frame = editorWindow?.frame
        NSApp.activate(ignoringOtherApps: true)
        editorWindow?.makeKeyAndOrderFront(nil)
        // Ordering a rebuilt host can apply its minimum size during the first layout.
        if let frame { editorWindow?.setFrame(frame, display: true) }
        editorWindow?.makeFirstResponder(nil)
        alignEditorWindowControls()
        DispatchQueue.main.async { [weak self] in self?.alignEditorWindowControls() }
        if session.image == nil, !session.historyShown, historyImageTask == nil, let latestCapture {
            restoreCapture(latestCapture)
        }
    }

    private func animateCapture(_ image: CGImage, from sourceFrame: CGRect, windowBounds: CGRect?) {
        guard !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion else { return }
        let revision = session.revision
        // Wait for SwiftUI to lay out the new image before measuring its AppKit canvas.
        DispatchQueue.main.async { [weak self] in
            guard let self, self.session.revision == revision, !self.capture.isCapturing,
                  let window = self.editorWindow, window.isVisible, let content = window.contentView,
                  let canvas = self.findEditorCanvas(in: content) else { return }
            canvas.needsDisplay = true
            window.displayIfNeeded()
            let style = self.session.effectiveStyle
            let crop = ImageRenderer.sourceRect(image: image, state: self.session.state, style: style)
            let fullImage = CGRect(x: 0, y: 0, width: image.width, height: image.height)
            guard let preview = crop == fullImage ? image : image.cropping(to: crop) else { return }
            var source = sourceFrame
            if let windowBounds, !windowBounds.isEmpty {
                // The selected window frame omits the shadow. Map the visible crop
                // into screen coordinates so transparent margins can travel with it.
                let xScale = sourceFrame.width / windowBounds.width
                let yScale = sourceFrame.height / windowBounds.height
                source = CGRect(x: sourceFrame.minX + (crop.minX - windowBounds.minX) * xScale,
                                y: sourceFrame.minY + (windowBounds.maxY - crop.maxY) * yScale,
                                width: crop.width * xScale, height: crop.height * yScale)
            }
            self.captureTransition.play(image: preview, from: source, to: canvas)
        }
    }

    private func findEditorCanvas(in view: NSView) -> EditorCanvas? {
        if let canvas = view as? EditorCanvas { return canvas }
        return view.subviews.lazy.compactMap { self.findEditorCanvas(in: $0) }.first
    }

    func showSettings() {
        idleMemoryTask?.cancel()
        captureLauncher.close()
        captureFeedback.close()
        preferences.refreshSystemStatus()
        if settingsWindow == nil {
            let available = NSScreen.main?.visibleFrame.size ?? CGSize(width: 1280, height: 800)
            let size = CGSize(width: min(940, available.width), height: min(700, available.height))
            let window = makeWindow(size: size, title: L("Rimva 设置"), resizable: true)
            window.minSize = CGSize(width: min(680, available.width), height: min(420, available.height))
            window.setFrameAutosaveName("RimvaSettings")
            window.delegate = self
            settingsWindow = window
        }
        if let window = settingsWindow, window.contentView == nil {
            let frame = window.frame
            let hosting = NSHostingView(rootView: SettingsView(preferences: preferences, hotKey: hotKey, updates: updates) { [weak self] editing in
                if editing { self?.session.beginInteraction() } else { self?.session.endInteraction() }
            })
            hosting.sizingOptions = []
            window.contentView = hosting
            window.setFrame(frame, display: false)
        }
        let frame = settingsWindow?.frame
        NSApp.activate(ignoringOtherApps: true)
        settingsWindow?.makeKeyAndOrderFront(nil)
        if let frame { settingsWindow?.setFrame(frame, display: true) }
        settingsWindow?.makeFirstResponder(nil)
    }

    private func makeWindow(size: CGSize, title: String, resizable: Bool, editorSession: EditorSession? = nil) -> NSWindow {
        var mask: NSWindow.StyleMask = [.titled, .closable, .miniaturizable, .fullSizeContentView]
        if resizable { mask.insert(.resizable) }
        let frame = CGRect(origin: .zero, size: size)
        let window: NSWindow
        if let editorSession {
            let editor = EditorWindow(contentRect: frame, styleMask: mask, backing: .buffered, defer: false)
            editor.session = editorSession
            editor.closeHistory = { [weak self] in self?.setHistoryShown(false) }
            window = editor
        } else {
            window = NSWindow(contentRect: frame, styleMask: mask, backing: .buffered, defer: false)
        }
        window.title = title
        window.titleVisibility = .hidden
        window.titlebarAppearsTransparent = true
        window.titlebarSeparatorStyle = .none
        window.isReleasedWhenClosed = false
        // Build the SwiftUI tree only while the window is in use.
        window.contentView = nil
        window.backgroundColor = preferences.palette.background
        window.collectionBehavior = [.fullScreenAuxiliary]
        window.center()
        return window
    }

    func windowWillClose(_ notification: Notification) {
        guard let window = notification.object as? NSWindow else { return }
        if window === editorWindow {
            captureTransition.cancel()
            cancelTextCopy()
            cancelImageLoad()
            historyLoadTask?.cancel()
            session.releaseImage()
        } else if window === settingsWindow { session.endInteraction() }
        else { return }
        // Closed windows keep their frame, while previews and their image references go away.
        window.contentView = nil
        if [editorWindow, settingsWindow].allSatisfy({ $0 === window || $0?.isVisible != true }) {
            BackgroundImages.clearDecodedCache()
            scheduleIdleMemoryReclaim()
        }
    }

    private func scheduleIdleMemoryReclaim() {
        idleMemoryTask?.cancel()
        idleMemoryTask = Task { [weak self, history] in
            // Original pixels must remain alive until their asynchronous disk writes finish.
            await history.flush()
            // Allow SwiftUI teardown, autorelease pools and capture feedback to finish first.
            do { try await Task.sleep(for: .seconds(5)) }
            catch { return }
            guard let self, !self.capture.isCapturing,
                  [self.editorWindow, self.settingsWindow].allSatisfy({ $0?.isVisible != true }) else { return }
            // Freed image/SwiftUI allocations otherwise leave empty heap pages resident.
            // This is a one-shot idle cleanup; keep allocator work off the UI thread.
            await Task.detached(priority: .utility) {
                _ = malloc_zone_pressure_relief(nil, 0)
            }.value
        }
    }

    func windowShouldClose(_ sender: NSWindow) -> Bool {
        guard sender === editorWindow, !approvedClose else { return true }
        guard !confirmingClose else { return false }
        // AppKit's delegate is synchronous; complete an asynchronous save before closing.
        confirmingClose = true
        Task {
            defer { confirmingClose = false }
            if await confirmDiscard() {
                approvedClose = true
                sender.performClose(nil)
                approvedClose = false
            }
        }
        return false
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        // Keep the only copy of a recording available until it is saved or explicitly discarded.
        if capture.isRecording {
            if NSApp.modalWindow == nil {
                let alert = NSAlert()
                alert.messageText = L("录屏尚未保存")
                alert.informativeText = L("请先保存或取消录屏，再退出 Rimva。")
                alert.addButton(withTitle: L("关闭"))
                alert.runModal()
            }
            return .terminateCancel
        }
        captureLauncher.close()
        cancelTextCopy()
        capture.cancel()
        cancelImageLoad()
        Task {
            await captureOutputTask?.value
            await imageCopyTask?.value
            _ = await saveTask?.value
            guard await confirmDiscard() else { sender.reply(toApplicationShouldTerminate: false); return }
            let discardsFailedCaptures: Bool
            if history.hasFailedWrites {
                let alert = NSAlert()
                alert.messageText = L("截图记录尚未保存")
                alert.informativeText = L("部分截图未能保存到本机记录。仍然退出会丢失这些截图。")
                alert.addButton(withTitle: L("取消"))
                alert.addButton(withTitle: L("仍然退出"))
                guard alert.runModal() == .alertSecondButtonReturn else { sender.reply(toApplicationShouldTerminate: false); return }
                discardsFailedCaptures = true
            } else { discardsFailedCaptures = false }
            // Finish original-image writes before a normal quit, including quick captures.
            await history.flush()
            // A newly failed write already reports its error; keep the app and original alive.
            sender.reply(toApplicationShouldTerminate: discardsFailedCaptures || !history.hasFailedWrites)
        }
        return .terminateLater
    }

    private func confirmDiscard() async -> Bool {
        _ = await saveTask?.value
        guard !Task.isCancelled else { return false }
        editorWindow?.makeFirstResponder(nil)
        guard session.hasUnsavedChanges else { return true }
        // An unchanged capture already has an original in history; only its edits need saving.
        if !session.hasEdits, let id = session.captureID,
           let entry = history.entries.first(where: { $0.id == id }),
           FileManager.default.fileExists(atPath: entry.fileURL.path) { return true }
        let alert = NSAlert()
        alert.messageText = L("保存当前图片？")
        alert.informativeText = L("当前图片尚未保存。继续会丢弃图片和编辑记录。")
        alert.addButton(withTitle: L("保存"))
        alert.addButton(withTitle: L("丢弃"))
        alert.addButton(withTitle: L("取消"))
        NSApp.activate(ignoringOtherApps: true)
        switch alert.runModal() {
        case .alertFirstButtonReturn: return await enqueueSave(chooseLocation: false).value
        case .alertSecondButtonReturn: return true
        default: return false
        }
    }

    func windowDidResize(_ notification: Notification) {
        if (notification.object as? NSWindow) === editorWindow { alignEditorWindowControls() }
    }

    func windowDidBecomeKey(_ notification: Notification) {
        if (notification.object as? NSWindow) === editorWindow { alignEditorWindowControls() }
    }

    private func alignEditorWindowControls() {
        (editorWindow as? EditorWindow)?.alignWindowControls()
    }

    func startCapture(_ mode: CaptureMode) {
        idleMemoryTask?.cancel()
        guard !capture.isCapturing, NSApp.modalWindow == nil else { return }
        captureTransition.cancel()
        captureLauncher.close()
        captureFeedback.close()
        let previous = NSWorkspace.shared.frontmostApplication
        Task {
            await captureOutputTask?.value
            if mode != .recording, !(await confirmDiscard()) { return }
            guard !capture.isCapturing else { return }
            captureRevision = session.revision
            previousApplication = previous
            captureKeyWindow = NSApp.keyWindow
            // The capture filter excludes our windows. Hiding them here can dismiss a system
            // popover before its pixels are captured, so leave window ordering to the overlay.
            capture.start(mode, includesCursor: preferences.includesCursor, copyKeys: hotKey.copyKeys)
        }
    }

    private func restoreCaptureContext(restoresFocus: Bool = true) {
        if !restoresFocus { clearCaptureContext(); return }
        if let previousApplication, previousApplication.processIdentifier != ProcessInfo.processInfo.processIdentifier {
            previousApplication.activate(options: [])
        } else if let captureKeyWindow {
            NSApp.activate(ignoringOtherApps: true)
            captureKeyWindow.makeKeyAndOrderFront(nil)
        }
        clearCaptureContext()
    }

    private func clearCaptureContext() {
        captureKeyWindow = nil; previousApplication = nil
        captureRevision = nil
    }

    func showCaptureLauncher() {
        idleMemoryTask?.cancel()
        guard !capture.isCapturing, NSApp.modalWindow == nil else { return }
        if captureLauncher.isVisible { captureLauncher.close(); return }
        let screen = NSScreen.screens.first { $0.frame.contains(NSEvent.mouseLocation) } ?? NSScreen.main
        do {
            try captureLauncher.show(on: screen, openSettings: { [weak self] in self?.showSettings() },
                                     openEditor: { [weak self] in self?.showEditor() }) { [weak self] mode in
                self?.startCapture(mode)
            }
        } catch { showError(error) }
    }

    private func cancelImageLoad() {
        historyImageTask?.cancel()
        historyImageTask = nil
    }

    private func beginImageLoad(_ operation: @escaping @MainActor () async -> Void) {
        cancelImageLoad()
        historyImageTask = Task { [weak self] in
            guard !Task.isCancelled else { return }
            await operation()
            if !Task.isCancelled { self?.historyImageTask = nil }
        }
    }

    private func restoreCapture(_ entry: CaptureHistory.Entry) {
        beginImageLoad { [weak self] in
            guard let self else { return }
            do {
                let image = try await self.history.image(for: entry)
                try Task.checkCancellation()
                guard self.session.image == nil, !self.session.historyShown,
                      self.editorWindow?.isVisible == true else { return }
                self.session.load(image, windowBounds: entry.windowBounds)
                self.session.captureID = entry.id
            } catch is CancellationError {
            } catch {
                guard !Task.isCancelled else { return }
                self.showError(error)
            }
        }
    }

    func openCapture(_ entry: CaptureHistory.Entry) {
        openCapture(entry, fromHistory: true)
    }

    private func openCapture(_ entry: CaptureHistory.Entry, fromHistory: Bool) {
        if session.captureID == entry.id, session.image != nil {
            cancelImageLoad()
            session.historyShown = false
            showEditor()
            return
        }
        beginImageLoad { [weak self] in
            guard let self else { return }
            guard await self.confirmDiscard(), !Task.isCancelled else { return }
            let revision = self.session.revision
            do {
                let image = try await self.history.image(for: entry)
                try Task.checkCancellation()
                // Returning to the current document abandons a pending history selection.
                guard !fromHistory || self.session.historyShown, self.session.revision == revision else { return }
                self.session.load(image, windowBounds: entry.windowBounds)
                self.session.captureID = entry.id
                self.showEditor()
            } catch is CancellationError {
            } catch { if !Task.isCancelled { self.showError(error) } }
        }
    }

    func setHistoryShown(_ shown: Bool) {
        cancelImageLoad()
        session.backgroundShown = false
        session.historyShown = shown
        if shown { refreshCaptureHistory() }
        else { historyLoadTask?.cancel() }
    }

    func refreshCaptureHistory() { loadCaptureHistory(from: preferences.saveFolder) }

    private func loadCaptureHistory(from folder: URL) {
        historyLoadTask?.cancel()
        historyLoadTask = Task { [weak self] in
            guard let self else { return }
            do { try await self.history.load(savedDirectory: folder) }
            catch is CancellationError {
            } catch {
                guard !Task.isCancelled else { return }
                self.showError(error)
            }
        }
    }

    private func beginClipboardWrite() -> UInt64 {
        cancelTextCopy()
        imageCopyTask?.cancel()
        session.copyingImage = nil
        clipboardRevision &+= 1
        return clipboardRevision
    }

    func copyCapture(_ entry: CaptureHistory.Entry, compressed: Bool = false) {
        copyImage(to: .history(entry.id), compressed: compressed) { [history] in
            let image = try await history.image(for: entry)
            return (image, await history.originalFileURL(for: entry))
        }
    }

    func chooseImage() {
        let panel = NSOpenPanel()
        panel.title = L("导入图片")
        panel.prompt = L("导入")
        panel.allowedContentTypes = [.png, .jpeg]
        panel.allowsMultipleSelection = false
        if panel.runModal() == .OK, let url = panel.url { importImage(url) }
    }

    func importImage(_ url: URL) {
        loadImportedImage { .file(url) }
    }

    func importDrop(_ providers: [NSItemProvider]) -> Bool {
        guard let provider = providers.first,
              let type = ImageInput.dropTypes.first(where: { provider.hasItemConformingToTypeIdentifier($0.identifier) })
        else { return false }
        loadImportedImage { try await ImageInput.dropped(from: provider, type: type) }
        return true
    }

    private func loadImportedImage(_ source: @escaping @MainActor () async throws -> ImageInput) {
        beginImageLoad {
            guard await self.confirmDiscard(), !Task.isCancelled else { return }
            let revision = self.session.revision
            do {
                let input = try await source()
                try Task.checkCancellation()
                let worker = Task.detached(priority: .userInitiated) {
                    try autoreleasepool { try input.decode() }
                }
                let image = try await withTaskCancellationHandler(operation: { try await worker.value }, onCancel: { worker.cancel() })
                try Task.checkCancellation()
                guard self.session.revision == revision else { return }
                self.session.load(image)
                self.showEditor()
            } catch is CancellationError {
            } catch {
                if !Task.isCancelled { self.showError(error) }
            }
        }
    }

    func pasteImage() {
        let board = NSPasteboard.general
        if let url = (board.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL])?.first { importImage(url); return }
        if let data = board.data(forType: .png) ?? board.data(forType: ClipboardImage.jpeg) ?? board.data(forType: .tiff) {
            loadImportedImage { .data(data) }
            return
        }
        session.notify(L("剪贴板中没有图片。"))
    }

    func copyImage(compressed: Bool = false) {
        editorWindow?.makeFirstResponder(nil)
        guard let image = session.image else { return }
        let savedFile = session.hasUnsavedChanges ? nil : session.savedURL
        copyImage(to: .editor, compressed: compressed, edits: session.output) { (image, savedFile) }
    }

    private func copyImage(to target: EditorSession.CopyTarget, compressed: Bool, edits: EditorSession.Output? = nil,
                           source: @escaping @MainActor () async throws -> (CGImage, URL?)) {
        let version = beginClipboardWrite()
        let boardVersion = NSPasteboard.general.changeCount
        let quality = compressed ? preferences.copyQuality : nil
        session.copyingImage = target
        imageCopyTask = Task {
            defer { if self.clipboardRevision == version { self.session.copyingImage = nil } }
            do {
                let (image, file) = try await source()
                try Task.checkCancellation()
                let worker = Task.detached(priority: .userInitiated) {
                    try autoreleasepool {
                        try Task.checkCancellation()
                        let rendered = try edits?.render(image) ?? image
                        try Task.checkCancellation()
                        let png = try ImageExporter.png(rendered)
                        let output = try ClipboardImage.make(rendered, quality: quality, originalPNG: png)
                        let url = edits == nil ? file : ImageExporter.matchingFile(file, png: png)
                        return (output, url)
                    }
                }
                let (output, url) = try await withTaskCancellationHandler { try await worker.value } onCancel: { worker.cancel() }
                try Task.checkCancellation()
                guard self.clipboardRevision == version else { return }
                guard try ImageExporter.copy(output, fileURL: url, ifUnchangedSince: boardVersion) else {
                    self.session.notify(L("剪贴板已更改，未覆盖新内容。"))
                    return
                }
                if let edits { self.session.markCopied(from: edits) }
                let message = target == .editor ? L("已复制成图，可继续编辑。") : L("已复制")
                self.session.notify(compressed ? output.message() : message)
            } catch is CancellationError {
            } catch { if !Task.isCancelled { self.showError(error) } }
        }
    }

    func copyText() {
        guard session.image != nil, !session.historyShown, !session.isCopyingText else { return }
        session.finishEditing?()
        guard let image = session.image else { return }
        let version = beginClipboardWrite()
        let boardVersion = NSPasteboard.general.changeCount
        let revision = session.revision
        let state = session.state, style = session.effectiveStyle
        let id = UUID()
        textCopyID = id
        textCopyRevision = revision
        session.isCopyingText = true
        textCopyTask = Task { [weak self] in
            guard let self else { return }
            defer {
                if self.textCopyID == id {
                    self.session.isCopyingText = false
                    self.textCopyRevision = nil
                    self.textCopyID = nil
                }
            }
            do {
                let rendered = try await Task.detached(priority: .userInitiated) {
                    try Task.checkCancellation()
                    return try autoreleasepool { try TextRecognition.imageForRecognition(image, state: state, style: style) }
                }.value
                try Task.checkCancellation()
                let text = try await TextRecognition.recognize(rendered)
                try Task.checkCancellation()
                // Preserve a newer document or clipboard action while OCR is running.
                guard self.session.revision == revision, self.clipboardRevision == version,
                      NSPasteboard.general.changeCount == boardVersion else { return }
                guard !text.isEmpty else { self.session.notify(L("未识别到文字")); return }
                try ImageExporter.copy(text: text)
                self.session.notify(L("已复制文字"))
            } catch is CancellationError {
            } catch let error as ExportError {
                if !Task.isCancelled { self.session.notify(error.localizedDescription) }
            } catch {
                guard !Task.isCancelled else { return }
                self.session.notify(L("文字识别失败，请重试。"))
            }
        }
    }

    func copySelectedText() {
        guard session.tool == .selectText, !session.selectedText.isEmpty else { return }
        _ = beginClipboardWrite()
        do {
            try ImageExporter.copy(text: session.selectedText)
            session.notify(L("已复制文字"))
        } catch { session.notify(error.localizedDescription) }
    }

    private func cancelTextCopy() {
        textCopyTask?.cancel()
        textCopyTask = nil
        textCopyID = nil
        textCopyRevision = nil
        session.isCopyingText = false
    }

    func saveImage() { enqueueSave(chooseLocation: false) }
    func saveImageAs() { enqueueSave(chooseLocation: true) }
    func revealSavedImage() {
        guard let url = session.savedURL else { return }
        NSWorkspace.shared.activateFileViewerSelecting([url])
    }

    @discardableResult private func enqueueSave(chooseLocation: Bool) -> Task<Bool, Never> {
        guard session.image != nil else { return Task { false } }
        editorWindow?.makeFirstResponder(nil)
        let url: URL
        if !chooseLocation, let saved = session.savedURL { url = saved }
        else {
            let panel = NSSavePanel()
            panel.allowedContentTypes = [.png]
            panel.canCreateDirectories = true
            panel.directoryURL = session.savedURL?.deletingLastPathComponent() ?? preferences.saveFolder
            panel.nameFieldStringValue = session.savedURL?.lastPathComponent ?? ImageExporter.suggestedName()
            guard panel.runModal() == .OK, let chosen = panel.url else { return Task { false } }
            url = chosen
        }
        guard let image = session.image else { return Task { false } }
        let request = session.output
        // Freeze each request before waiting. Confirmation saves share this same queue.
        let previous = saveTask
        let id = UUID()
        session.saving = id
        let task = Task {
            defer { if session.saving == id { session.saving = nil } }
            _ = await previous?.value
            do {
                try await Task.detached(priority: .userInitiated) {
                    try autoreleasepool {
                        let rendered = try request.render(image)
                        try ImageExporter.save(rendered, to: url)
                    }
                }.value
                let unchanged = session.markSaved(to: url, from: request)
                preferences.lastSavedURL = url
                session.notify(L("已保存 %@", url.lastPathComponent))
                // A save-discard confirmation must not discard edits made while saving.
                return unchanged
            } catch { showError(error); return false }
        }
        saveTask = task
        return task
    }

    private func showError(_ error: Error, captureFailure: Bool = false) {
        let alert = NSAlert()
        alert.messageText = L("操作未完成")
        alert.informativeText = error.localizedDescription
        alert.alertStyle = .warning
        if captureFailure && !CaptureCoordinator.permissionGranted {
            alert.addButton(withTitle: L("打开系统设置"))
            alert.addButton(withTitle: L("稍后"))
            if alert.runModal() == .alertFirstButtonReturn { CaptureCoordinator.openPermissionSettings() }
        } else {
            alert.addButton(withTitle: L("关闭"))
            if let window = editorWindow, window.isVisible { alert.beginSheetModal(for: window) }
            else { alert.runModal() }
        }
    }

    private func buildMenus() {
        let main = NSMenu()
        let app = NSMenu()
        app.addItem(item("设置…", action: #selector(settingsAction), key: ","))
        app.addItem(item("检查更新…", action: #selector(checkForUpdatesAction)))
        app.addItem(.separator())
        app.addItem(item("退出 Rimva", action: #selector(quitAction), key: "q"))
        let appRoot = NSMenuItem(); appRoot.submenu = app; main.addItem(appRoot)
        let file = NSMenu(title: L("文件"))
        addCaptureMenuItems(to: file)
        file.addItem(.separator())
        file.addItem(item("导入图片…", action: #selector(importAction), key: "o"))
        file.addItem(item("保存 PNG", action: #selector(saveAction), key: "s"))
        let saveAs = item("另存为…", action: #selector(saveAsAction), key: "s")
        saveAs.keyEquivalentModifierMask = [.command, .shift]
        file.addItem(saveAs)
        file.addItem(item("在访达中显示", action: #selector(revealAction)))
        copyMenuItems = [
            .copyImage: item("复制成图", action: #selector(copyAction)),
            .copyCompressed: item("压缩复制", action: #selector(compressedCopyAction)),
            .copyText: item("复制文字", action: #selector(copyTextAction))
        ]
        for action in ShortcutAction.copyActions {
            if let menuItem = copyMenuItems[action] { file.addItem(menuItem) }
        }
        updateCopyMenuShortcuts(hotKey.combinations)
        file.addItem(item("关闭窗口", action: #selector(closeAction), key: "w"))
        let fileRoot = NSMenuItem(title: L("文件"), action: nil, keyEquivalent: ""); fileRoot.submenu = file; main.addItem(fileRoot)
        let edit = NSMenu(title: L("编辑"))
        let undo = NSMenuItem(title: L("撤销"), action: #selector(undo(_:)), keyEquivalent: "z"); edit.addItem(undo)
        let redo = NSMenuItem(title: L("重做"), action: #selector(redo(_:)), keyEquivalent: "z"); redo.keyEquivalentModifierMask = [.command, .shift]; edit.addItem(redo)
        edit.addItem(.separator())
        edit.addItem(NSMenuItem(title: L("剪切"), action: #selector(NSText.cut(_:)), keyEquivalent: "x"))
        edit.addItem(NSMenuItem(title: L("复制"), action: #selector(NSText.copy(_:)), keyEquivalent: "c"))
        edit.addItem(NSMenuItem(title: L("粘贴"), action: #selector(paste(_:)), keyEquivalent: "v"))
        edit.addItem(NSMenuItem(title: L("全选"), action: #selector(NSText.selectAll(_:)), keyEquivalent: "a"))
        let editRoot = NSMenuItem(title: L("编辑"), action: nil, keyEquivalent: ""); editRoot.submenu = edit; main.addItem(editRoot)
        NSApp.mainMenu = main

        updateStatusItem(hidden: preferences.hidesMenuBarIcon)
    }

    private func updateStatusItem(hidden: Bool) {
        // A hidden icon needs no native status button, image, or menu hierarchy.
        if hidden {
            if let statusItem { NSStatusBar.system.removeStatusItem(statusItem) }
            statusItem = nil
            return
        }
        let status = statusItem ?? NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        status.button?.image = Self.statusImage
        let menu = NSMenu()
        addCaptureMenuItems(to: menu)
        menu.addItem(.separator())
        menu.addItem(item("导入图片…", action: #selector(importAction)))
        menu.addItem(item("打开编辑器", action: #selector(editorAction)))
        menu.addItem(item("设置…", action: #selector(settingsAction)))
        menu.addItem(item("检查更新…", action: #selector(checkForUpdatesAction)))
        menu.addItem(.separator())
        menu.addItem(item("退出 Rimva", action: #selector(quitAction)))
        status.menu = menu; statusItem = status
        updateStatusMenuShortcuts(hotKey.combinations)
    }

    private func addCaptureMenuItems(to menu: NSMenu) {
        for shortcut in ShortcutAction.globalActions {
            let action: Selector
            switch shortcut {
            case .launcher: action = #selector(captureAction)
            case .area: action = #selector(regionAction)
            case .window: action = #selector(windowAction)
            case .fullScreen: action = #selector(fullScreenAction)
            case .scrolling: action = #selector(scrollingAction)
            case .recording: action = #selector(recordingAction)
            case .copyImage, .copyCompressed, .copyText: continue
            }
            let entry = NSMenuItem(title: shortcut.title, action: action, keyEquivalent: "")
            entry.target = self
            entry.tag = Int(shortcut.id)
            menu.addItem(entry)
        }
    }

    private func updateCopyMenuShortcuts(_ combinations: [ShortcutAction: KeyCombination]) {
        for (action, menuItem) in copyMenuItems {
            let binding = combinations[action]
            menuItem.keyEquivalent = binding?.menuKey ?? ""
            menuItem.keyEquivalentModifierMask = binding?.menuModifiers ?? []
        }
    }

    private func updateStatusMenuShortcuts(_ combinations: [ShortcutAction: KeyCombination]) {
        guard let menu = statusItem?.menu else { return }
        for shortcut in ShortcutAction.globalActions {
            // The badge renders in the native menu without creating a second keyboard action.
            menu.item(withTag: Int(shortcut.id))?.badge = combinations[shortcut].map {
                NSMenuItemBadge(string: $0.label)
            }
        }
    }

    // Menu bar counterpart of AppIcon.icon: overlapping rounded frames with a corner mark.
    private static let statusImage: NSImage = {
        let image = NSImage(size: NSSize(width: 18, height: 18), flipped: false) { bounds in
            NSColor.black.set()
            let backRect = NSRect(x: 2.0, y: 5.75, width: 10.25, height: 10.25)
            let frontRect = NSRect(x: 5.75, y: 2.0, width: 10.25, height: 10.25)

            // Exclude the front card area with an even-odd clip so the rear outline stops cleanly on any backing store.
            NSGraphicsContext.saveGraphicsState()
            let clip = NSBezierPath(rect: bounds)
            clip.append(NSBezierPath(roundedRect: frontRect.insetBy(dx: -0.25, dy: -0.25), xRadius: 2.5, yRadius: 2.5))
            clip.windingRule = .evenOdd
            clip.addClip()
            let back = NSBezierPath(roundedRect: backRect.insetBy(dx: 0.7, dy: 0.7), xRadius: 2.0, yRadius: 2.0)
            back.lineWidth = 1.4
            back.stroke()
            NSGraphicsContext.restoreGraphicsState()

            let front = NSBezierPath(roundedRect: frontRect.insetBy(dx: 0.7, dy: 0.7), xRadius: 2.0, yRadius: 2.0)
            front.lineWidth = 1.45
            front.stroke()

            let mark = NSBezierPath()
            mark.move(to: NSPoint(x: 8.45, y: 7.4))
            mark.appendArc(from: NSPoint(x: 8.45, y: 9.55), to: NSPoint(x: 10.6, y: 9.55), radius: 0.85)
            mark.line(to: NSPoint(x: 10.6, y: 9.55))
            mark.lineWidth = 1.35
            mark.lineCapStyle = .round
            mark.stroke()
            return true
        }
        image.isTemplate = true
        image.accessibilityDescription = "Rimva"
        return image
    }()

    private func item(_ title: String, action: Selector, key: String = "") -> NSMenuItem {
        let result = NSMenuItem(title: L(title), action: action, keyEquivalent: key); result.target = self; return result
    }
    func validateMenuItem(_ menuItem: NSMenuItem) -> Bool {
        let editing = session.image != nil && !session.historyShown && editorWindow?.isKeyWindow == true
        switch menuItem.action {
        case #selector(checkForUpdatesAction):
            menuItem.title = updates.checkTitle
            return updates.canCheck
        case #selector(saveAction), #selector(saveAsAction), #selector(compressedCopyAction), #selector(copyAction):
            return editing && session.renderError == nil
        case #selector(copyTextAction): return editing && session.renderError == nil && !session.isCopyingText
        case #selector(revealAction): return editing && session.savedURL != nil
        case #selector(undo(_:)): return editing && session.canUndo
        case #selector(redo(_:)): return editing && session.canRedo
        case #selector(paste(_:)): return editorWindow?.isKeyWindow == true && !session.historyShown
        default: return true
        }
    }
    @objc private func regionAction() { startCapture(.region) }
    @objc private func captureAction() { showCaptureLauncher() }
    @objc private func scrollingAction() { startCapture(.scrolling) }
    @objc private func windowAction() { startCapture(.window) }
    @objc private func fullScreenAction() { startCapture(.fullScreen) }
    @objc private func recordingAction() { startCapture(.recording) }
    @objc private func editorAction() { showEditor() }
    @objc private func settingsAction() { showSettings() }
    @objc private func checkForUpdatesAction() { updates.checkForUpdates() }
    @objc private func importAction() { chooseImage() }
    @objc private func saveAction() { saveImage() }
    @objc private func saveAsAction() { saveImageAs() }
    @objc private func revealAction() { revealSavedImage() }
    @objc private func copyAction() { copyImage() }
    @objc private func compressedCopyAction() { copyImage(compressed: true) }
    @objc private func copyTextAction() { copyText() }
    @objc private func closeAction() { NSApp.keyWindow?.performClose(nil) }
    @objc private func quitAction() { NSApp.terminate(nil) }
    @objc func paste(_ sender: Any?) { pasteImage() }
    @objc func undo(_ sender: Any?) { session.undo() }
    @objc func redo(_ sender: Any?) { session.redo() }
}
