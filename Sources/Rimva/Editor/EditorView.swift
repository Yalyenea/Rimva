import AppKit
import Carbon
import SwiftUI
import RimvaCore
import UniformTypeIdentifiers

enum EditorToolbarMetrics {
    static let height: CGFloat = 34
    static let buttonSide: CGFloat = 26
    static let horizontalInset: CGFloat = 10
    static let itemSpacing: CGFloat = 2
    static let windowControlDiameter: CGFloat = 12
    static let windowControlPitch: CGFloat = 20
    static let windowControlsWidth = windowControlDiameter + 2 * windowControlPitch
    static let windowControlsSpace = windowControlsWidth + 12 - itemSpacing
}

final class EditorWindow: NSWindow {
    weak var session: EditorSession?
    var closeHistory: (() -> Void)?

    override func update() {
        alignWindowControls()
        super.update()
    }

    func alignWindowControls() {
        guard let content = contentView else { return }
        let centerY = content.isFlipped ? EditorToolbarMetrics.height / 2
            : content.bounds.height - EditorToolbarMetrics.height / 2
        let types: [NSWindow.ButtonType] = [.closeButton, .miniaturizeButton, .zoomButton]
        for (index, type) in types.enumerated() {
            guard let button = standardWindowButton(type), let container = button.superview else { continue }
            // Native circles have a transparent rim. Space the visible circles from the
            // same leading inset as the toolbar, keeping a 12 pt visual gap before its tools.
            let centerX = EditorToolbarMetrics.horizontalInset + EditorToolbarMetrics.windowControlDiameter / 2
                + CGFloat(index) * EditorToolbarMetrics.windowControlPitch
            let center = content.convert(NSPoint(x: centerX, y: centerY), to: container)
            let alignment = button.alignmentRect(forFrame: button.frame)
            let origin = NSPoint(x: button.frame.minX + center.x - alignment.midX,
                                 y: button.frame.minY + center.y - alignment.midY)
            // AppKit can relayout the titlebar after activation or resizing. An unchanged
            // frame must not invalidate another window update while the app is idle.
            if button.frame.origin != origin { button.setFrameOrigin(origin) }
        }
    }

    override func becomeKey() {
        super.becomeKey()
        session?.optionHeld = NSEvent.modifierFlags.contains(.option)
    }

    override func resignKey() {
        super.resignKey()
        session?.optionHeld = false
    }

    override func sendEvent(_ event: NSEvent) {
        if event.type == .flagsChanged, let session {
            let option = event.modifierFlags.contains(.option)
            if session.optionHeld != option { session.optionHeld = option }
        }
        // The window receives letters even before a canvas click gives it focus.
        // Text entry and modified menu commands keep their normal event handling.
        guard event.type == .keyDown, let session, attachedSheet == nil, !(firstResponder is NSTextView) else {
            super.sendEvent(event)
            return
        }
        let modifiers = event.modifierFlags.intersection([.command, .control, .option, .shift])
        if session.historyShown && event.keyCode == 53 { closeHistory?(); return }
        guard session.image != nil, !session.historyShown else { super.sendEvent(event); return }
        if session.renderError != nil {
            if modifiers.isEmpty && event.charactersIgnoringModifiers?.lowercased() == "b" {
                session.backgroundShown.toggle()
            } else { super.sendEvent(event) }
            return
        }
        // AppKit already offered key equivalents to the menu (including custom copy shortcuts).
        if let command = CanvasCommand(keyCode: Int(event.keyCode), modifiers: modifiers) {
            switch command {
            case .zoomIn: session.zoomBy(1.25)
            case .zoomOut: session.zoomBy(1 / 1.25)
            case .fit: session.zoom = nil
            case .actualSize: session.zoom = 1
            case .duplicate: session.duplicateSelected()
            }
            return
        }
        if session.tool == .selectText {
            if modifiers.isEmpty && (event.keyCode == 53 || event.charactersIgnoringModifiers?.lowercased() == "o") {
                session.selectTool(.select)
            } else {
                super.sendEvent(event)
            }
            return
        }
        if (modifiers.isEmpty || modifiers == .option), (123...126).contains(event.keyCode),
           session.selectedID != nil || session.tool == .crop {
            let step: CGFloat = modifiers == .option ? 10 : 1
            let x = event.keyCode == 123 ? -step : event.keyCode == 124 ? step : 0
            let y = event.keyCode == 126 ? -step : event.keyCode == 125 ? step : 0
            session.nudge(by: CGSize(width: x, height: y), repeating: event.isARepeat)
            return
        }
        guard modifiers.isEmpty || modifiers == .shift else { super.sendEvent(event); return }
        switch event.keyCode {
        case 51, 117: session.deleteSelected(); return
        case 53:
            if session.backgroundShown { session.backgroundShown = false }
            else { session.selectTool(.select); session.selectedID = nil }
            return
        case 36, 76:
            if session.tool == .crop { session.applyCrop(); return }
        default: break
        }
        if adjustStyle(with: event, session: session) { return }
        guard let key = event.charactersIgnoringModifiers?.lowercased() else {
            super.sendEvent(event)
            return
        }
        if let tool = EditorTool.allCases.first(where: { $0.shortcut == key }) {
            session.selectTool(tool)
        } else if key == "b" {
            session.backgroundShown.toggle()
        } else {
            super.sendEvent(event)
        }
    }

    private func adjustStyle(with event: NSEvent, session: EditorSession) -> Bool {
        guard event.modifierFlags.contains(.shift) else { return false }
        // Physical key codes also recognize Shift-minus, which types an underscore.
        switch Int(event.keyCode) {
        case kVK_UpArrow, kVK_DownArrow:
            guard session.effectiveStyle.enabled else { return true }
            let padding = session.style.padding
            // Move toward the next preset without rounding or changing existing saved values on load.
            let next = Int(event.keyCode) == kVK_UpArrow
                ? RimvaCore.BackgroundStyle.paddingPresets.first { $0 > padding }
                : RimvaCore.BackgroundStyle.paddingPresets.last { $0 < padding }
            if let next { session.changeStyle { $0.padding = next } }
        case kVK_ANSI_Equal, kVK_ANSI_KeypadPlus, kVK_ANSI_Minus, kVK_ANSI_KeypadMinus:
            guard session.style.rounded else { return true }
            let increases = [kVK_ANSI_Equal, kVK_ANSI_KeypadPlus].contains(Int(event.keyCode))
            session.changeStyle { $0.radius = min(40, max(0, $0.radius + (increases ? 1 : -1))) }
        default: return false
        }
        return true
    }
}

extension Color {
    init(rimvaHex hex: String) { self.init(nsColor: ImageRenderer.color(hex: hex) ?? .labelColor) }
    @MainActor static var rimvaCanvas: Color { Color(nsColor: Preferences.shared.palette.canvas) }
    @MainActor static var rimvaSurface: Color { Color(nsColor: Preferences.shared.palette.surface) }
}

struct IconButton: View {
    @ObservedObject private var preferences = Preferences.shared
    @State private var hovered = false
    @Environment(\.isEnabled) private var available
    @FocusState private var focused: Bool
    let title: String
    let symbol: String
    var shortcut: String? = nil
    var active = false
    var primary = false
    var enabled = true
    var busy = false
    var action: () -> Void
    private var help: String { shortcut.map { L("%@（%@）", title, $0) } ?? title }
    var body: some View {
        let highlighted = active || (available && enabled && !busy && hovered)
        ZStack {
            Button {
                hovered = false
                action()
            } label: {
                ZStack {
                    Image(systemName: symbol).font(.system(size: 13, weight: .regular)).opacity(busy ? 0 : 1)
                    if busy { ProgressView().controlSize(.mini).scaleEffect(0.75) }
                }
                    // Keep typographic SF Symbols as the same pictogram in both languages.
                    .environment(\.locale, Locale(identifier: "en"))
                    .frame(width: EditorToolbarMetrics.buttonSide, height: EditorToolbarMetrics.buttonSide)
                    .foregroundStyle(Color(nsColor: primary ? preferences.palette.onAccent : active ? preferences.palette.accentText : preferences.palette.text))
                    .background(primary ? Color(nsColor: preferences.palette.accent) : highlighted ? Color(nsColor: preferences.palette.selection) : .clear, in: RoundedRectangle(cornerRadius: 5))
                    .overlay {
                        if focused {
                            RoundedRectangle(cornerRadius: 5).strokeBorder(Color(nsColor: preferences.palette.accentText), lineWidth: 1.5)
                        }
                    }
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .focused($focused)
            .disabled(!enabled || busy)
            .accessibilityLabel(title)
            .accessibilityHint(shortcut ?? "")
            .accessibilityAddTraits(active ? .isSelected : [])
        }
        // Keep hover tracking enabled around an unavailable action, including the empty editor.
        .contentShape(Rectangle())
        .background(IconHoverArea(identifier: title) { hovered = $0 })
        .anchorPreference(key: IconHelpKey.self, value: .bounds) { anchor in
            hovered ? IconHelp(text: help, anchor: anchor) : nil
        }
    }
}

private struct IconHoverArea: NSViewRepresentable {
    var identifier: String
    var onHover: (Bool) -> Void

    func makeNSView(context: Context) -> IconHoverView { IconHoverView() }
    func updateNSView(_ view: IconHoverView, context: Context) {
        view.setAccessibilityIdentifier(identifier)
        view.onHover = onHover
    }
}

final class IconHoverView: NSView {
    var onHover: ((Bool) -> Void)?
    private var area: NSTrackingArea?

    // Tracking is independent of button enablement and never consumes its clicks.
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let area { removeTrackingArea(area) }
        let next = NSTrackingArea(rect: .zero, options: [.inVisibleRect, .mouseEnteredAndExited, .activeInKeyWindow], owner: self, userInfo: nil)
        addTrackingArea(next)
        area = next
    }
    override func mouseEntered(with event: NSEvent) { onHover?(true) }
    override func mouseExited(with event: NSEvent) { onHover?(false) }
}

struct IconHelp {
    let text: String
    let anchor: Anchor<CGRect>
}

enum IconHelpKey: PreferenceKey {
    static var defaultValue: IconHelp? { nil }
    static func reduce(value: inout IconHelp?, nextValue: () -> IconHelp?) {
        value = nextValue() ?? value
    }
}

private struct IconHelpBubble: View {
    @ObservedObject private var preferences = Preferences.shared
    let text: String
    let target: CGRect
    let containerSize: CGSize
    @State private var visible = false

    var body: some View {
        let textSize = (text as NSString).size(withAttributes: [.font: NSFont.systemFont(ofSize: 11)])
        let width = min(ceil(textSize.width) + 16, max(0, containerSize.width - 16))
        let height = ceil(textSize.height) + 10
        let x = min(max(8, target.midX - width / 2), containerSize.width - width - 8)
        let below = target.maxY + 6
        let y = below + height <= containerSize.height - 8 ? below : target.minY - height - 6

        Text(text)
            .font(.system(size: 11)).lineLimit(1)
            .foregroundStyle(Color(nsColor: preferences.palette.text))
            .frame(width: width, height: height)
            .background(Color(nsColor: preferences.palette.surface), in: RoundedRectangle(cornerRadius: 4))
            .overlay(RoundedRectangle(cornerRadius: 4).stroke(Color(nsColor: preferences.palette.separator), lineWidth: 1))
            .position(x: x + width / 2, y: y + height / 2)
            .opacity(visible ? 1 : 0)
            .task(id: text) {
                visible = false
                do { try await Task.sleep(for: .milliseconds(350)) }
                catch { return }
                visible = true
            }
    }
}

struct CopyImageButton: View {
    let optionHeld: Bool
    var primary = false
    var busy = false
    var shortcut: String?
    var copy: (Bool) -> Void

    var body: some View {
        let title = primary ? L("复制成图") : L("复制原图")
        IconButton(title: optionHeld ? L("压缩复制") : title,
                   symbol: optionHeld ? "arrow.down.right.and.arrow.up.left" : "square.on.square",
                   shortcut: shortcut, primary: primary, busy: busy) {
            copy(NSEvent.modifierFlags.contains(.option))
        }
        .contextMenu {
            Button(title) { copy(false) }
            Button(L("压缩复制")) { copy(true) }
        }
    }
}

struct EditorView: View {
    @ObservedObject var session: EditorSession
    @ObservedObject private var history: CaptureHistory
    @ObservedObject private var preferences = Preferences.shared
    let controller: AppController
    @ObservedObject private var hotKey: HotKey
    @State private var dropTargeted = false
    init(session: EditorSession, controller: AppController) {
        self.session = session
        self.controller = controller
        history = controller.history
        hotKey = controller.hotKey
    }
    var body: some View {
        VStack(spacing: 0) {
            toolbar
            Rectangle().fill(Color(nsColor: preferences.palette.separator)).frame(height: 0.5)
            HStack(spacing: 0) {
                ZStack(alignment: .top) {
                    Color.rimvaCanvas
                    if session.historyShown {
                        CaptureHistoryView(history: history, optionHeld: session.optionHeld, copying: session.copyingImage,
                                           canReturnToEditor: session.image != nil,
                                           back: { controller.setHistoryShown(false) }, capture: controller.showCaptureLauncher,
                                           open: controller.openCapture, copy: controller.copyCapture,
                                           refresh: controller.refreshCaptureHistory)
                    } else if session.image != nil {
                        CanvasView(session: session, onPaste: controller.pasteImage,
                                   onCopySelectedText: controller.copySelectedText)
                        if session.tool != .select || session.selectedID != nil { contextTools.padding(.top, 12) }
                        VStack {
                            Spacer()
                            HStack(spacing: 5) {
                                if session.clipboardIsStale {
                                    Button(L("重新复制")) { controller.copyImage(compressed: NSEvent.modifierFlags.contains(.option)) }
                                        .font(.system(size: 11)).lineLimit(1).fixedSize()
                                        .buttonStyle(.plain).foregroundStyle(Color(nsColor: preferences.palette.accentText))
                                        .padding(.horizontal, 8).frame(height: 26)
                                        .background(Color.rimvaSurface, in: RoundedRectangle(cornerRadius: 6))
                                        .help(L("编辑已更改，重新复制"))
                                }
                                Spacer(minLength: 4)
                                viewportControls.fixedSize(horizontal: true, vertical: true)
                            }.padding(10)
                        }
                        if let error = session.renderError {
                            VStack(spacing: 12) {
                                Image(systemName: "exclamationmark.triangle").font(.system(size: 24, weight: .light))
                                    .foregroundStyle(Color(nsColor: preferences.palette.warning)).accessibilityHidden(true)
                                Text(error).font(.system(size: 13)).multilineTextAlignment(.center).frame(maxWidth: 440)
                                HStack(spacing: 8) {
                                    if session.canUndo { Button(L("撤销"), action: session.undo).buttonStyle(ThemedActionStyle()) }
                                    Button(L("背景外观")) { session.backgroundShown = true }.buttonStyle(ThemedActionStyle())
                                    if session.effectiveStyle.enabled {
                                        Button(L("隐藏当前图片的背景")) { session.setBackgroundHidden(true) }
                                            .buttonStyle(ThemedActionStyle(prominent: true))
                                    }
                                }
                            }
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                            .background(Color.rimvaCanvas)
                        }
                    } else { emptyState }
                    if dropTargeted {
                        RoundedRectangle(cornerRadius: 8)
                            .strokeBorder(Color(nsColor: preferences.palette.accentText), style: StrokeStyle(lineWidth: 2, dash: [6, 4]))
                            .padding(10)
                            .allowsHitTesting(false).accessibilityHidden(true)
                    }
                    if let toast = session.toast {
                        VStack {
                            Spacer()
                            Text(toast).font(.system(size: 12)).lineLimit(2).truncationMode(.middle)
                                .padding(.horizontal, 12).padding(.vertical, 7)
                                .background(Color.rimvaSurface, in: RoundedRectangle(cornerRadius: 6))
                                .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(Color(nsColor: preferences.palette.separator), lineWidth: 0.5))
                                .padding(.horizontal, 24)
                                .padding(.bottom, session.image != nil && !session.historyShown ? 48 : 18)
                        }.allowsHitTesting(false)
                    }
                }
            }
        }
        .background(Color.rimvaSurface)
        .background(InitialFocusReset())
        .focusEffectDisabled()
        .foregroundStyle(Color(nsColor: preferences.palette.text))
        .tint(Color(nsColor: preferences.palette.accentText))
        .ignoresSafeArea()
        .environment(\.locale, L10n.locale)
        .id(preferences.language)
        // Draw above the whole editor so the canvas cannot cover tooltips, and
        // keep their placement within the window for tools near any edge.
        .overlayPreferenceValue(IconHelpKey.self) { help in
            GeometryReader { geometry in
                if let help {
                    IconHelpBubble(text: help.text, target: geometry[help.anchor], containerSize: geometry.size)
                        .id(help.text)
                }
            }
            .allowsHitTesting(false)
            .accessibilityHidden(true)
        }
        .onDrop(of: ImageInput.dropTypes, isTargeted: $dropTargeted, perform: controller.importDrop)
    }
    private var toolbar: some View {
        HStack(spacing: EditorToolbarMetrics.itemSpacing) {
            Color.clear.frame(width: EditorToolbarMetrics.windowControlsSpace, height: EditorToolbarMetrics.height)
            HStack(spacing: 1) {
                ForEach(EditorTool.allCases) { tool in
                    IconButton(title: tool.title, symbol: tool.symbol, shortcut: tool.shortcut.uppercased(), active: session.tool == tool,
                               enabled: tool != .selectText || TextSelectionOverlay.isSupported) { session.selectTool(tool) }
                }
            }.disabled(!session.canEditImage)
            divider
            IconButton(title: L("撤销"), symbol: "arrow.uturn.backward", shortcut: "⌘Z", action: session.undo).disabled(!session.canUndo || session.historyShown)
            IconButton(title: L("重做"), symbol: "arrow.uturn.forward", shortcut: "⇧⌘Z", action: session.redo).disabled(!session.canRedo || session.historyShown)
            divider
            IconButton(title: L("背景外观"), symbol: "rectangle.split.2x2", shortcut: "B", active: session.backgroundShown, enabled: session.image != nil && !session.historyShown) { session.backgroundShown.toggle() }
                .popover(isPresented: Binding(get: { session.backgroundShown }, set: { value in
                    // Dismissal can write the current value during a SwiftUI update.
                    if session.backgroundShown != value { session.backgroundShown = value }
                }), attachmentAnchor: .rect(.bounds), arrowEdge: .bottom) {
                    BackgroundPopover(session: session)
                }
            IconButton(title: session.backgroundHidden ? L("恢复当前图片的背景") : L("隐藏当前图片的背景"),
                       symbol: session.effectiveStyle.enabled ? "eye" : "eye.slash",
                       active: session.backgroundHidden,
                       enabled: session.image != nil && !session.historyShown && (session.style.enabled || session.backgroundHidden)) {
                session.setBackgroundHidden(!session.backgroundHidden)
            }
            WindowDragArea().frame(minWidth: 12, maxWidth: .infinity, maxHeight: .infinity)
            IconButton(title: L("截图记录"), symbol: "photo.stack", active: session.historyShown) {
                controller.setHistoryShown(!session.historyShown)
            }
            IconButton(title: L("截图入口"), symbol: "viewfinder", action: controller.showCaptureLauncher)
            IconButton(title: L("设置"), symbol: "slider.horizontal.3", shortcut: "⌘,", action: controller.showSettings)
            IconButton(title: session.saving == nil ? L("保存") : L("正在保存…"), symbol: "square.and.arrow.down", shortcut: "⌘S",
                       busy: session.saving != nil, action: controller.saveImage).disabled(!session.canEditImage)
                .contextMenu {
                    Button(L("另存为…"), action: controller.saveImageAs).disabled(!session.canEditImage)
                    Button(L("在访达中显示"), action: controller.revealSavedImage).disabled(session.savedURL == nil)
                }
            IconButton(title: L("复制文字"), symbol: "text.viewfinder", shortcut: hotKey.combination(for: .copyText)?.label, busy: session.isCopyingText,
                       action: controller.copyText).disabled(!session.canEditImage)
            CopyImageButton(optionHeld: session.optionHeld, primary: true, busy: session.copyingImage == .editor,
                            shortcut: hotKey.combination(for: session.optionHeld ? .copyCompressed : .copyImage)?.label,
                            copy: controller.copyImage)
                .disabled(!session.canEditImage)
        }.padding(.horizontal, EditorToolbarMetrics.horizontalInset).frame(height: EditorToolbarMetrics.height).background(Color.rimvaSurface)
    }
    private var divider: some View { Rectangle().fill(Color(nsColor: preferences.palette.separator)).frame(width: 1, height: 14).padding(.horizontal, 4) }
    private var viewportControls: some View {
        HStack(spacing: 1) {
            Text(verbatim: "\(Int(session.outputSize.width)) × \(Int(session.outputSize.height)) px")
                .monospacedDigit().lineLimit(1).padding(.horizontal, 7)
                .help(L("输出尺寸；复制和保存使用当前成图"))
            IconButton(title: L("缩小"), symbol: "minus.magnifyingglass", shortcut: "⌘−",
                       enabled: session.displayedZoom > 0.01) { session.zoomBy(1 / 1.25) }
            Text("\(Int((session.displayedZoom * 100).rounded()))%")
                .monospacedDigit().frame(width: 37)
            IconButton(title: L("放大"), symbol: "plus.magnifyingglass", shortcut: "⌘+",
                       enabled: session.displayedZoom < 8) { session.zoomBy(1.25) }
            IconButton(title: L("实际尺寸"), symbol: "1.magnifyingglass", shortcut: "⌘1", active: session.zoom == 1) { session.zoom = 1 }
            IconButton(title: L("适应窗口"), symbol: "arrow.down.right.and.arrow.up.left", shortcut: "⌘0", active: session.zoom == nil) { session.zoom = nil }
        }
        .font(.system(size: 11))
        .padding(.horizontal, 4)
        .background(Color.rimvaSurface, in: RoundedRectangle(cornerRadius: 6))
        .help(L("滚轮平移；⌘ 滚轮或双指捏合缩放；⌥ 拖动平移"))
    }
    private var contextTools: some View {
        Group {
            if session.tool == .crop {
                HStack(spacing: 10) {
                    if let crop = session.pendingCrop {
                        Text(verbatim: "\(Int(crop.width)) × \(Int(crop.height)) px")
                            .monospacedDigit().foregroundStyle(Color(nsColor: preferences.palette.secondary)).frame(width: 120)
                    }
                    Button(L("取消")) { session.selectTool(.select) }.buttonStyle(ThemedActionStyle())
                    Button(L("应用"), action: session.applyCrop).buttonStyle(ThemedActionStyle(prominent: true))
                        .disabled(!session.canApplyCrop).help(L("按回车应用裁剪"))
                }
                .font(.system(size: 12))
                .padding(.horizontal, 8)
                .frame(height: EditorToolbarMetrics.height)
                .background(Color.rimvaSurface, in: RoundedRectangle(cornerRadius: 6))
                .overlay(RoundedRectangle(cornerRadius: 6).stroke(Color(nsColor: preferences.palette.separator), lineWidth: 1))
            } else if session.tool == .selectText {
                let state = session.textSelectionState
                HStack(spacing: 8) {
                    Group {
                        if state == .loading || state == .idle { ProgressView().controlSize(.mini) }
                        else { Image(systemName: state.canRetry ? "exclamationmark.circle" : "text.cursor") }
                    }
                    .frame(width: 14, height: 14).accessibilityHidden(true)
                    Text(state.message)
                        .foregroundStyle(Color(nsColor: preferences.palette.secondary))
                        .lineLimit(1).frame(width: textSelectionHelpWidth, alignment: .leading)
                    Button {
                        if state.canRetry { session.textSelectionState = .idle }
                        else { controller.copySelectedText() }
                    } label: {
                        Text(state.canRetry ? L("重试") : L("复制文字")).frame(minWidth: 60)
                    }
                    .buttonStyle(ThemedActionStyle())
                    .disabled(!state.canRetry && session.selectedText.isEmpty)
                    Button(L("完成")) { session.selectTool(.select) }.buttonStyle(ThemedActionStyle())
                }
                .font(.system(size: 12))
                .padding(.horizontal, 8).frame(height: EditorToolbarMetrics.height)
                .background(Color.rimvaSurface, in: RoundedRectangle(cornerRadius: 6))
                .overlay(RoundedRectangle(cornerRadius: 6).stroke(Color(nsColor: preferences.palette.separator), lineWidth: 1))
            } else {
                AnnotationToolbar(session: session)
            }
        }.padding(.horizontal, 12)
    }
    private var textSelectionHelpWidth: CGFloat {
        // Keep Copy and Done stationary while analysis and selection change.
        EditorSession.TextSelectionState.allCases.map {
            ceil(($0.message as NSString).size(withAttributes: [.font: NSFont.systemFont(ofSize: 12)]).width)
        }.max() ?? 0
    }
    private var emptyState: some View {
        VStack(spacing: 16) {
            Image(systemName: "photo.on.rectangle").font(.system(size: 32, weight: .light))
                .foregroundStyle(Color(nsColor: preferences.palette.accentText)).accessibilityHidden(true)
            Text(dropTargeted ? L("松开以打开图片") : L("拖入图片或按 ⌘V 粘贴"))
                .font(.system(size: 14, weight: .medium))
            HStack(spacing: 8) {
                Button(L("开始截图"), action: controller.showCaptureLauncher).buttonStyle(ThemedActionStyle(prominent: true))
                    .help(hotKey.combination(for: .launcher)?.label ?? L("截图入口"))
                Button(L("导入图片…"), action: controller.chooseImage).buttonStyle(ThemedActionStyle())
                    .help("⌘O")
            }.controlSize(.regular)
        }.frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

struct BackgroundPopover: View {
    @ObservedObject var session: EditorSession
    @ObservedObject private var preferences = Preferences.shared

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text(L("背景外观")).font(.system(size: 12, weight: .medium))
                Spacer()
                Button { session.backgroundShown = false } label: {
                    Image(systemName: "xmark").frame(width: 26, height: 26)
                }
                .buttonStyle(.plain).help(L("关闭")).accessibilityLabel(L("关闭"))
            }.padding(.horizontal, 14).frame(height: 34)
            Rectangle().fill(Color(nsColor: preferences.palette.separator)).frame(height: 0.5)
            BackgroundPanel(session: session)
        }
        .frame(width: 344, height: 560)
        .foregroundStyle(Color(nsColor: preferences.palette.text))
        .background(Color(nsColor: preferences.palette.background))
        .environment(\.locale, L10n.locale)
        .background(InitialFocusReset())
        .focusEffectDisabled()
    }
}

struct BackgroundPanel: View {
    @ObservedObject var session: EditorSession
    @ObservedObject private var preferences = Preferences.shared
    @State private var previewAppearance = RenderAppearance.light

    private var style: Binding<RimvaCore.BackgroundStyle> {
        Binding(get: { session.style }, set: { next in
            guard next != session.style else { return }
            if session.isInteracting { session.style = next }
            else { session.changeStyle { $0 = next } }
        })
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                BackgroundStyleControls(style: style, compact: true) { editing in
                    if editing { session.beginInteraction() } else { session.endInteraction() }
                }
                Rectangle().fill(Color(nsColor: preferences.palette.separator)).frame(height: 0.5)
                BackgroundBrowser(style: style, previewAppearance: $previewAppearance, compact: true)
                    .disabled(!session.style.enabled)
            }.padding(18)
        }
        .font(.system(size: 12))
        .foregroundStyle(Color(nsColor: preferences.palette.text))
        .tint(Color(nsColor: preferences.palette.accentText))
        .background(Color(nsColor: preferences.palette.background))
        .onAppear { previewAppearance = preferences.renderAppearance }
        .onChange(of: previewAppearance) { _, appearance in session.backgroundPreview = appearance }
        .onDisappear { session.backgroundPreview = nil }
    }

}

extension NSColor {
    var rgbHex: String? {
        guard let color = usingColorSpace(.sRGB) else { return nil }
        return String(format: "#%02X%02X%02X", Int((color.redComponent*255).rounded()), Int((color.greenComponent*255).rounded()), Int((color.blueComponent*255).rounded()))
    }
}

struct WindowDragArea: NSViewRepresentable {
    func makeNSView(context: Context) -> DragView { DragView() }
    func updateNSView(_ nsView: DragView, context: Context) {}
    final class DragView: NSView {
        override func mouseDown(with event: NSEvent) { window?.performDrag(with: event) }
    }
}
