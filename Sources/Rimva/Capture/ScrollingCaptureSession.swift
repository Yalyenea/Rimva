import AppKit
import Combine
import CoreMedia
import CoreVideo
import RimvaCore
import ScreenCaptureKit
import SwiftUI

/// Capture intermediate frames too: waiting for a pause loses overlap during a fast scroll.
@MainActor
final class ScrollingCaptureSession {
    var onComplete: ((CGImage, CaptureAction) -> Void)?
    var onCancel: (() -> Void)?
    var onError: ((Error) -> Void)?
    var onReselect: (() -> Void)?

    private let screen: NSScreen
    private let region: NSRect
    private let includesCursor: Bool
    private let copyKeys: [ShortcutAction: KeyCombination]
    private let progress = ScrollCaptureProgress()
    private let keys = CaptureKeySession(signature: 0x52534345)
    private var buffer: ScrollCaptureBuffer?
    private var stream: SCStream?
    private var streamStarting = false
    private var streamStopTask: Task<Void, Error>?
    private var captureTask: Task<Void, Never>?
    private var finishTask: Task<Void, Never>?
    private var recoveryTask: Task<Void, Never>?
    private var motionTask: Task<Void, Never>?
    private var automaticTask: Task<Void, Never>?
    private var mouseMonitors: [Any] = []
    private var border: NSPanel?
    private var toolbar: NSPanel?
    private var running = false

    init(screen: NSScreen, region: NSRect, includesCursor: Bool, copyKeys: [ShortcutAction: KeyCombination]) {
        self.screen = screen
        self.region = region
        self.includesCursor = includesCursor
        self.copyKeys = copyKeys
    }

    func start() {
        guard !running else { return }
        running = true
        captureTask = Task { [weak self] in
            guard let self else { return }
            do {
                try self.keys.start([53], copyKeys: self.copyKeys) { [weak self] _, command in
                    if let command { self?.finish(CaptureAction(shortcut: command)) }
                    else { self?.onCancel?() }
                }
                // Allow AppKit to remove the frozen selection before the first live frame.
                try await Task.sleep(for: .milliseconds(120))
                // Our panels must exist during enumeration even when the editor is closed,
                // so the application exclusion always includes the complete preview.
                self.showControls()
                let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: false)
                try Task.checkCancellation()
                guard self.running,
                      let number = self.screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber,
                      let display = content.displays.first(where: { $0.displayID == number.uint32Value }) else {
                    throw ScrollCaptureFailure.displayUnavailable
                }
                let ownApps = content.applications.filter { $0.processID == ProcessInfo.processInfo.processIdentifier }
                let filter = SCContentFilter(display: display, excludingApplications: ownApps, exceptingWindows: [])
                let config = SCStreamConfiguration()
                config.sourceRect = CGRect(x: self.region.minX, y: self.screen.frame.height - self.region.maxY,
                                           width: self.region.width, height: self.region.height)
                config.width = max(1, Int((self.region.width * CGFloat(filter.pointPixelScale)).rounded()))
                config.height = max(1, Int((self.region.height * CGFloat(filter.pointPixelScale)).rounded()))
                config.showsCursor = self.includesCursor
                config.captureResolution = .best
                config.minimumFrameInterval = CMTime(value: 1, timescale: 30)
                config.queueDepth = 5
                config.pixelFormat = kCVPixelFormatType_32BGRA
                // The direct pixel-buffer path must use the same color space as the stitched image.
                config.colorSpaceName = CGColorSpace.sRGB
                let buffer = ScrollCaptureBuffer(onUpdate: { [weak self] update in
                    Task { @MainActor [weak self] in self?.apply(update) }
                }, onError: { [weak self] error in
                    Task { @MainActor [weak self] in
                        guard let self, self.running, !self.progress.busy else { return }
                        self.stop()
                        self.onError?(error)
                    }
                })
                let stream = SCStream(filter: filter, configuration: config, delegate: buffer)
                try stream.addStreamOutput(buffer, type: .screen, sampleHandlerQueue: buffer.queue)
                self.buffer = buffer
                self.stream = stream
                self.observeScrolling()
                self.streamStarting = true
                do { try await stream.startCapture() }
                catch { self.streamStarting = false; throw error }
                self.streamStarting = false
                // Cancellation can arrive while ScreenCaptureKit is starting up.
                guard self.running else {
                    try await self.stopStream()?.value
                    return
                }
                if self.progress.frames == 0 {
                    DispatchQueue.main.asyncAfter(deadline: .now() + 5) { [weak self] in
                        guard let self, self.running, self.progress.frames == 0 else { return }
                        self.stop()
                        self.onError?(ScrollCaptureFailure.noFrames)
                    }
                }
            } catch is CancellationError {
                // A start completion can observe cancellation after stop() deferred its cleanup.
                _ = self.stopStream()
            } catch {
                guard self.running else { _ = self.stopStream(); return }
                self.stop()
                self.onError?(error)
            }
        }
    }

    func stop() {
        running = false
        keys.stop()
        captureTask?.cancel()
        finishTask?.cancel()
        recoveryTask?.cancel()
        motionTask?.cancel()
        stopAutomatic()
        captureTask = nil
        finishTask = nil
        recoveryTask = nil
        motionTask = nil
        mouseMonitors.forEach { NSEvent.removeMonitor($0) }
        mouseMonitors.removeAll()
        buffer?.cancel()
        buffer = nil
        // A pending start owns its stop until it returns. All other paths share one stop task.
        if !streamStarting { _ = stopStream() }
        for panel in [border, toolbar].compactMap({ $0 }) {
            panel.orderOut(nil)
            panel.contentView = nil
            panel.close()
        }
        border = nil
        toolbar = nil
    }

    private func stopStream() -> Task<Void, Error>? {
        if let streamStopTask { return streamStopTask }
        guard let stream else { return nil }
        self.stream = nil
        let task = Task { try await stream.stopCapture() }
        streamStopTask = task
        return task
    }

    private func apply(_ update: ScrollCaptureUpdate) {
        guard running, !progress.busy else { return }
        progress.width = update.width
        progress.height = update.height
        progress.frames = update.frames
        if let preview = update.preview { progress.preview = preview }
        switch update.result {
        case .appended(let pixels):
            recoveryTask?.cancel()
            recoveryTask = nil
            progress.phase = .appended
            progress.lastAdded = pixels
        case .unchanged:
            // A rollback to the accepted frame reconnects capture without adding duplicate rows.
            recoveryTask?.cancel()
            recoveryTask = nil
            progress.phase = progress.frames > 1 ? .appended : .ready
        case nil:
            // Keep success visible while the user reads or pauses.
            break
        case .noOverlap:
            if progress.phase == .overlap { return }
            progress.phase = .matching
            guard recoveryTask == nil else { return }
            recoveryTask = Task { [weak self] in
                do { try await Task.sleep(for: .milliseconds(350)) } catch { return }
                guard let self, self.running, self.progress.phase == .matching else { return }
                self.progress.phase = .overlap
                self.stopAutomatic()
                self.recoveryTask = nil
            }
        case .limitReached:
            recoveryTask?.cancel()
            recoveryTask = nil
            progress.phase = .limit
            progress.atLimit = true
            stopAutomatic()
        }
    }

    private func observeScrolling() {
        let events: NSEvent.EventTypeMask = [.scrollWheel, .leftMouseDown, .rightMouseDown, .leftMouseDragged, .keyDown]
        if let monitor = NSEvent.addLocalMonitorForEvents(matching: events, handler: { [weak self] event in
            self?.markScrolling(event)
            return event
        }) { mouseMonitors.append(monitor) }
        if let monitor = NSEvent.addGlobalMonitorForEvents(matching: events, handler: { [weak self] event in
            self?.markScrolling(event)
        }) { mouseMonitors.append(monitor) }
    }

    private func markScrolling(_ event: NSEvent) {
        if event.cgEvent?.getIntegerValueField(.eventSourceUserData) == AutomaticScroll.eventTag { return }
        if automaticTask != nil, toolbar?.frame.contains(NSEvent.mouseLocation) != true { stopAutomatic() }
        if event.type == .leftMouseDown || event.type == .rightMouseDown { return }
        let navigationKey = event.type == .keyDown && [49, 116, 121, 123, 124, 125, 126].contains(event.keyCode)
        guard event.type != .keyDown || navigationKey else { return }
        let global = region.offsetBy(dx: screen.frame.minX, dy: screen.frame.minY)
        // The scrollbar normally sits outside the selected document region.
        let draggingOnScreen = event.type == .leftMouseDragged && screen.frame.contains(NSEvent.mouseLocation)
        guard running, !progress.busy,
              navigationKey || draggingOnScreen || global.contains(NSEvent.mouseLocation) else { return }
        if progress.automatic != .off { stopAutomatic() }
        buffer?.beginScrolling()
        progress.isScrolling = true
        motionTask?.cancel()
        motionTask = Task { [weak self] in
            do { try await Task.sleep(for: .milliseconds(220)) } catch { return }
            self?.progress.isScrolling = false
        }
    }

    private func stopAutomatic(_ state: ScrollCaptureProgress.Automatic = .off) {
        automaticTask?.cancel()
        automaticTask = nil
        progress.automatic = state
    }

    private func toggleAutomatic() {
        if automaticTask != nil { stopAutomatic(); return }
        guard let app = NSWorkspace.shared.frontmostApplication, app.processIdentifier != getpid(),
              let border, let primaryTop = NSScreen.screens.first?.frame.maxY else {
            stopAutomatic(.unavailable)
            return
        }
        let outline = CGWindowID(border.windowNumber)
        let area = region.offsetBy(dx: screen.frame.minX, dy: screen.frame.minY)
        progress.automatic = .waiting
        automaticTask = Task { [weak self] in
            var target: AutomaticScroll.Target?
            var pace = AutomaticScroll()
            while !Task.isCancelled {
                do { try await Task.sleep(for: .milliseconds(60)) } catch { return }
                guard let self, self.running, !self.progress.busy else { return }
                guard app.isActive, !app.isTerminated else { self.stopAutomatic(.unavailable); return }
                let mouse = NSEvent.mouseLocation
                guard area.contains(mouse), self.toolbar?.frame.contains(mouse) != true else {
                    if self.progress.automatic != .waiting { self.progress.automatic = .waiting }
                    continue
                }
                if self.progress.automatic == .waiting { self.progress.automatic = .running }
                switch pace.next(height: self.progress.height, matching: self.progress.phase == .matching,
                                 now: ProcessInfo.processInfo.systemUptime) {
                case .wait: continue
                case .stop: self.stopAutomatic(.stationary); return
                case .advance: break
                }
                let point = CGPoint(x: mouse.x, y: primaryTop - mouse.y)
                guard CGPreflightPostEventAccess(), NSEvent.pressedMouseButtons == 0,
                      NSEvent.modifierFlags.intersection([.command, .shift, .option, .control]).isEmpty,
                      let current = AutomaticScroll.Target.at(point, excluding: outline),
                      current.process == app.processIdentifier, target == nil || current == target,
                      let wheel = AutomaticScroll.wheelEvent(at: point, regionHeight: area.height, process: current.process),
                      NSWorkspace.shared.frontmostApplication?.processIdentifier == current.process,
                      NSEvent.mouseLocation == mouse else {
                    self.stopAutomatic(.unavailable)
                    return
                }
                target = current
                self.buffer?.beginScrolling()
                // Session routing resolves the NSScrollView under the cursor. A
                // process-only event can arrive without a destination window.
                wheel.post(tap: .cgSessionEventTap)
            }
        }
    }

    private func finish(_ action: CaptureAction) {
        guard running, !progress.busy, progress.frames > 0, let buffer else { return }
        progress.busy = true
        stopAutomatic()
        finishTask = Task { [weak self] in
            guard let self else { return }
            do {
                await self.captureTask?.value
                try Task.checkCancellation()
                guard self.running else { return }
                try await self.stopStream()?.value
                // Drain pending frames before reading the final image; never require a second click.
                let image = try await buffer.finish()
                try Task.checkCancellation()
                guard self.running else { return }
                self.stop()
                self.onComplete?(image, action)
            } catch is CancellationError {
            } catch {
                guard self.running else { return }
                self.stop()
                self.onError?(error)
            }
        }
    }

    private func showControls() {
        let global = region.offsetBy(dx: screen.frame.minX, dy: screen.frame.minY)
        let border = NSPanel(contentRect: global.insetBy(dx: -2, dy: -2), styleMask: .borderless,
                             backing: .buffered, defer: false)
        border.isReleasedWhenClosed = false
        border.isOpaque = false
        border.backgroundColor = .clear
        border.hasShadow = false
        border.ignoresMouseEvents = true
        border.hidesOnDeactivate = false
        border.level = .floating
        // Controls belong to the current Space instead of following the user between desktops.
        border.collectionBehavior = [.fullScreenAuxiliary, .transient, .ignoresCycle]
        border.contentView = ScrollCaptureBorder()
        self.border = border
        border.orderFrontRegardless()

        let visible = screen.visibleFrame.insetBy(dx: 8, dy: 8)
        let size = NSSize(width: min(244, visible.width), height: min(568, visible.height))
        let right = global.maxX + 10
        let left = global.minX - size.width - 10
        let x = right + size.width <= visible.maxX ? right
            : left >= visible.minX ? left : visible.maxX - size.width
        let origin = NSPoint(x: max(visible.minX, x),
                             y: max(visible.minY, min(global.maxY - size.height, visible.maxY - size.height)))
        let panel = ScrollCapturePanel(contentRect: NSRect(origin: origin, size: size),
                                       styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.isReleasedWhenClosed = false
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.hidesOnDeactivate = false
        panel.level = .floating
        panel.collectionBehavior = [.fullScreenAuxiliary, .transient, .ignoresCycle]
        panel.appearance = Preferences.shared.appearance.native
        panel.title = L("长截屏")
        panel.contentView = NSHostingView(rootView: ScrollCaptureToolbar(progress: progress, compressedShortcut: copyKeys[.copyCompressed]?.label,
            automaticScroll: CGPreflightPostEventAccess() ? { [weak self] in self?.toggleAutomatic() } : nil,
            finish: { [weak self] in self?.finish(NSEvent.modifierFlags.contains(.option) ? .compressed : .capture) },
            edit: { [weak self] in self?.finish(.edit) },
            cancel: { [weak self] in self?.onCancel?() }, reselect: { [weak self] in self?.onReselect?() })
            .ignoresSafeArea())
        toolbar = panel
        // Leave the foreground app and its keyboard focus alone while showing progress.
        panel.orderFrontRegardless()
    }
}

struct ScrollCaptureUpdate: @unchecked Sendable {
    var result: ScrollingAppendResult?
    var width: Int
    var height: Int
    var frames: Int
    var preview: CGImage?
}

/// The bounded system queue owns all stitching. Never enqueue a full image and Task per frame.
final class ScrollCaptureBuffer: NSObject, SCStreamOutput, SCStreamDelegate, @unchecked Sendable {
    let queue = DispatchQueue(label: "Rimva.ScrollCapture", qos: .userInitiated)
    private let onUpdate: @Sendable (ScrollCaptureUpdate) -> Void
    private let onError: @Sendable (Error) -> Void
    private var stitcher: ScrollingStitcher?
    private var accepting = true
    private var latestResult: ScrollingAppendResult?
    private let publishInterval = 1.0 / 15.0
    private var lastPublish = -Double.infinity
    private var publishScheduled = false
    private var previewDirty = false
    private var terminalError: Error?
    private var hasScrollInput = false

    init(onUpdate: @escaping @Sendable (ScrollCaptureUpdate) -> Void, onError: @escaping @Sendable (Error) -> Void) {
        self.onUpdate = onUpdate
        self.onError = onError
    }

    func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer, of type: SCStreamOutputType) {
        guard accepting, type == .screen, sampleBuffer.isValid,
              let attachments = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: false) as? [[SCStreamFrameInfo: Any]],
              let status = attachments.first?[.status] as? Int,
              status == SCFrameStatus.complete.rawValue,
              let pixels = sampleBuffer.imageBuffer else { return }
        consume(pixels)
    }

    func beginScrolling() {
        queue.async { [self] in hasScrollInput = true }
    }

    /// Called on the capture queue, including by tests with synthetic stream frames.
    func consume(_ pixels: CVPixelBuffer) {
        guard accepting else { return }
        autoreleasepool {
            do {
                // Mutate the stored value directly. A temporary stitcher keeps its strips
                // shared and forces Swift to copy their growing list on every append.
                if let result = try stitcher?.append(pixelBuffer: pixels) {
                    // A valid visual seam wins even if the input monitor runs late,
                    // or scrolling came from a keyboard or an application command.
                    if case .appended = result { hasScrollInput = true }
                    if result == .noOverlap, !hasScrollInput {
                        // Before scrolling, caret/hover/selection transitions update
                        // the first screen; they are not a failed scrolling seam.
                        stitcher = try ScrollingStitcher(firstPixelBuffer: pixels)
                        latestResult = nil
                        previewDirty = true
                        schedulePublish()
                        return
                    }
                    // Static frames neither redraw the preview nor erase a missed-overlap warning.
                    if result == .unchanged {
                        guard latestResult == .noOverlap else { return }
                        latestResult = .unchanged
                        schedulePublish()
                        return
                    }
                    latestResult = result
                    if case .appended = result { previewDirty = true }
                    if result == .limitReached { accepting = false }
                } else {
                    stitcher = try ScrollingStitcher(firstPixelBuffer: pixels)
                    previewDirty = true
                }
                schedulePublish()
            } catch {
                accepting = false
                terminalError = error
                onError(error)
            }
        }
    }

    func stream(_ stream: SCStream, didStopWithError error: Error) {
        queue.async { [self] in
            guard accepting else { return }
            accepting = false
            terminalError = error
            onError(error)
        }
    }

    private func schedulePublish() {
        guard !publishScheduled else { return }
        let now = ProcessInfo.processInfo.systemUptime
        let delay = publishInterval - (now - lastPublish)
        if delay <= 0 {
            publish()
        } else {
            publishScheduled = true
            // Coalesce preview work, including a final scroll with no following frame.
            queue.asyncAfter(deadline: .now() + delay) { [self] in
                publishScheduled = false
                publish()
            }
        }
    }

    private func publish() {
        guard let stitcher else { return }
        do {
            let preview = previewDirty ? try stitcher.preview(maximumWidth: 440, maximumHeight: 760) : nil
            previewDirty = false
            lastPublish = ProcessInfo.processInfo.systemUptime
            onUpdate(ScrollCaptureUpdate(result: latestResult, width: stitcher.width, height: stitcher.height,
                                         frames: stitcher.frameCount, preview: preview))
        } catch { accepting = false; terminalError = error; onError(error) }
    }

    func cancel() { queue.async { [self] in accepting = false; stitcher = nil } }

    func finish() async throws -> CGImage {
        try await withCheckedThrowingContinuation { continuation in
            queue.async { [self] in
                accepting = false
                do {
                    if let terminalError { throw terminalError }
                    guard let stitcher else { throw ScrollingStitchingError.invalidDimensions }
                    continuation.resume(returning: try stitcher.image())
                } catch { continuation.resume(throwing: error) }
            }
        }
    }
}

@MainActor
final class ScrollCaptureProgress: ObservableObject {
    enum Phase { case ready, appended, matching, overlap, limit }
    enum Automatic { case off, waiting, running, stationary, unavailable }
    @Published var automatic = Automatic.off
    var isAutomatic: Bool { automatic == .waiting || automatic == .running }
    @Published var phase = Phase.ready
    @Published var width = 0
    @Published var height = 0
    @Published var frames = 0
    @Published var lastAdded = 0
    @Published var busy = false
    @Published var atLimit = false
    @Published var isScrolling = false
    @Published var preview: CGImage?
}

struct ScrollCaptureToolbar: View {
    @ObservedObject var progress: ScrollCaptureProgress
    let compressedShortcut: String?
    var automaticScroll: (() -> Void)?
    var finish: () -> Void
    var edit: () -> Void
    var cancel: () -> Void
    var reselect: () -> Void
    @ObservedObject private var preferences = Preferences.shared

    var body: some View {
        VStack(spacing: 10) {
            HStack {
                Text(L("完整预览")).font(.system(size: 12, weight: .medium))
                Spacer()
                Button { automaticScroll?() } label: {
                    HStack(spacing: 5) {
                        Image(systemName: progress.isAutomatic ? "pause.fill" : "arrow.down")
                        Text(progress.isAutomatic ? L("暂停") : L("自动滚动")).lineLimit(1)
                    }.frame(width: 88)
                }
                .buttonStyle(ThemedActionStyle())
                .disabled(automaticScroll == nil || progress.busy || progress.frames == 0 || progress.atLimit ||
                          (!progress.isAutomatic && [.overlap, .matching].contains(progress.phase)))
                .help(automaticScroll == nil ? L("自动滚动需要辅助功能权限。") : L("将指针移到选区内开始，移出即暂停。"))
            }
            GeometryReader { geometry in
                ZStack {
                    Color(nsColor: preferences.palette.canvas)
                    if let preview = progress.preview {
                        Image(decorative: preview, scale: 1).resizable().interpolation(.high).aspectRatio(contentMode: .fit)
                            .frame(width: geometry.size.width, height: geometry.size.height, alignment: .top)
                    } else {
                        ProgressView().controlSize(.small)
                    }
                }
                .clipShape(RoundedRectangle(cornerRadius: 4))
            }
            .accessibilityLabel(L("完整拼接图，%d × %d 像素", progress.width, progress.height))
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 6) {
                    Image(systemName: statusIcon).frame(width: 12)
                    Text(status).font(.system(size: 12, weight: .medium))
                }
                .foregroundStyle(Color(nsColor: progress.phase == .overlap ? preferences.palette.warning : preferences.palette.text))
                Text(detail).font(.system(size: 11)).lineLimit(3)
                    .foregroundStyle(Color(nsColor: preferences.palette.secondary))
                HStack {
                    Text(verbatim: "\(progress.width) × \(progress.height) px")
                    Spacer(minLength: 4)
                    Text(L("已拼接 %d 段", progress.frames))
                }
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundStyle(Color(nsColor: preferences.palette.secondary))
            }
            .frame(maxWidth: .infinity, minHeight: 68, alignment: .topLeading)
            HStack(spacing: 8) {
                action(L("重新框选"), action: reselect).disabled(progress.busy)
                action(L("取消"), action: cancel).help("Esc")
            }
            HStack(spacing: 8) {
                action(L("编辑"), action: edit).disabled(progress.busy || progress.frames == 0)
                Button(action: finish) {
                    Text(progress.phase == .overlap ? L("保留已拼部分") : L("完成"))
                        .frame(maxWidth: .infinity)
                }
                    .buttonStyle(ThemedActionStyle(prominent: true)).disabled(progress.busy || progress.frames == 0)
                    .help(L("按住 ⌥ 压缩复制") + (compressedShortcut.map { " (\($0))" } ?? ""))
            }
        }
        .padding(12)
        .foregroundStyle(Color(nsColor: preferences.palette.text))
        .background(Color(nsColor: preferences.palette.background), in: RoundedRectangle(cornerRadius: 8))
        .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(Color(nsColor: preferences.palette.separator), lineWidth: 0.5))
        .environment(\.locale, L10n.locale)
        .focusEffectDisabled()
    }

    private func action(_ title: String, action: @escaping () -> Void) -> some View {
        Button(action: action) { Text(title).frame(maxWidth: .infinity) }
            .buttonStyle(ThemedActionStyle())
    }

    private var statusIcon: String {
        if progress.busy { return "hourglass" }
        if progress.phase == .overlap { return "exclamationmark.triangle" }
        if progress.automatic == .waiting { return "cursorarrow" }
        if progress.automatic == .unavailable { return "pause.circle" }
        if progress.automatic == .running { return "arrow.down" }
        if progress.isScrolling || progress.phase == .matching { return "arrow.down" }
        return progress.frames > 1 ? "checkmark.circle" : "arrow.down"
    }

    private var status: String {
        if progress.busy { return L("正在生成…") }
        if progress.frames == 0 { return L("正在开始长截屏…") }
        switch progress.phase {
        case .overlap: return L("未接上新内容")
        case .limit: return L("已达到长度上限")
        case .matching where !progress.isAutomatic: return L("正在定位拼接位置…")
        default:
            switch progress.automatic {
            case .waiting: return L("等待指针移入选区")
            case .running: return L("正在自动滚动…")
            case .stationary: return L("没有新内容，已停止")
            case .unavailable: return L("自动滚动已暂停")
            case .off: break
            }
            if progress.isScrolling { return L("正在滚动并拼接…") }
            return progress.frames > 1 ? L("已拼接，可继续滚动") : L("向下滚动开始拼接")
        }
    }

    private var detail: String {
        if progress.frames == 0 { return "" }
        switch progress.phase {
        case .overlap: return L("向上回滚少许以接回内容，或重新框选正文。")
        case .limit: return L("完成后可继续截取下一段。")
        default:
            if progress.automatic == .waiting || progress.automatic == .running {
                return L("将指针移到选区内开始，移出即暂停。")
            }
            if progress.automatic == .unavailable { return L("请确认选区位于前台窗口，或手动滚动。") }
            if progress.frames < 2 { return L("已截取首屏，滚动后将在这里显示完整长图。") }
            return L("最近新增 %d px", progress.lastAdded)
        }
    }
}

@MainActor
private final class ScrollCapturePanel: NSPanel {
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
}

@MainActor
private final class ScrollCaptureBorder: NSView {
    override func draw(_ dirtyRect: NSRect) {
        Preferences.shared.palette.accent.withAlphaComponent(0.75).setStroke()
        let outline = NSBezierPath(rect: bounds.insetBy(dx: 1, dy: 1))
        outline.lineWidth = 1
        outline.stroke()
    }
}

private enum ScrollCaptureFailure: LocalizedError {
    case displayUnavailable, noFrames
    var errorDescription: String? {
        switch self {
        case .displayUnavailable: L("显示器已断开，请重新开始长截屏。")
        case .noFrames: L("未收到长截屏画面，请重试。")
        }
    }
}
