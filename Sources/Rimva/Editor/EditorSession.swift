import AppKit
import Combine
import RimvaCore

enum EditorTool: String, CaseIterable, Identifiable {
    case select, arrow, line, rectangle, ellipse, triangle, text, number, redact, crop, selectText
    var id: String { rawValue }
    var title: String {
        switch self {
        case .select: L("选择")
        case .arrow: L("箭头")
        case .line: L("线段")
        case .rectangle: L("矩形")
        case .ellipse: L("椭圆")
        case .triangle: L("三角形")
        case .text: L("文字")
        case .number: L("序号")
        case .redact: L("遮挡")
        case .crop: L("裁剪")
        case .selectText: L("选取文字")
        }
    }
    var symbol: String {
        switch self {
        case .select: "cursorarrow"
        case .arrow: "arrow.up.right"
        case .line: "line.diagonal"
        case .rectangle: "rectangle"
        case .ellipse: "oval"
        case .triangle: "triangle"
        case .text: "textformat"
        case .number: "1.circle"
        case .redact: "eye.slash.fill"
        case .crop: "crop"
        case .selectText: "character.cursor.ibeam"
        }
    }
    var annotation: AnnotationKind? { AnnotationKind(rawValue: rawValue) }
    var shortcut: String {
        switch self {
        case .select: "v"
        case .arrow: "a"
        case .line: "l"
        case .rectangle: "r"
        case .ellipse: "e"
        case .triangle: "g"
        case .text: "t"
        case .number: "n"
        case .redact: "m"
        case .crop: "c"
        case .selectText: "o"
        }
    }
}

@MainActor
final class EditorSession: ObservableObject {
    enum CopyTarget: Equatable { case editor, history(UUID) }
    enum TextSelectionState: CaseIterable {
        case idle, loading, ready, empty, failed

        var message: String {
            switch self {
            case .idle, .loading: L("正在识别文字…")
            case .ready: L("拖选文字，按 ⌘C 复制")
            case .empty: L("未识别到文字")
            case .failed: L("文字识别失败，请重试。")
            }
        }
        var canRetry: Bool { self == .empty || self == .failed }
    }
    fileprivate struct Snapshot: Equatable {
        var state: EditState
        var style: BackgroundStyle
        var backgroundHidden: Bool

        var effectiveStyle: BackgroundStyle {
            var result = style
            if backgroundHidden { result.enabled = false }
            return result
        }
    }
    // Keep the exact submitted edits, even if the user undoes them while a write is in flight.
    // The completion record must never retain the source image.
    struct Output {
        fileprivate let documentID: UUID
        fileprivate let snapshot: Snapshot
        fileprivate let appearance: RenderAppearance

        fileprivate var background: BackgroundFill? {
            let style = snapshot.effectiveStyle
            return style.enabled ? style.fill(for: appearance) : nil
        }
        func render(_ image: CGImage) throws -> CGImage {
            try ImageRenderer.render(image: image, state: snapshot.state, style: snapshot.effectiveStyle, appearance: appearance)
        }
    }
    private var documentID = UUID()
    private(set) var revision: UInt64 = 0
    @Published private(set) var image: CGImage? { didSet { revision &+= 1 } }
    @Published var historyShown = false
    @Published var optionHeld = false
    var captureID: UUID?
    @Published var state = EditState() { didSet { if state != oldValue { revision &+= 1 }; updateHistory() } }
    @Published var style = BackgroundStyle() {
        didSet {
            if style != oldValue { revision &+= 1 }
            updateHistory()
            if style != Preferences.shared.defaultStyle { Preferences.shared.defaultStyle = style }
        }
    }
    @Published private(set) var backgroundHidden = false {
        didSet {
            if backgroundHidden != oldValue { revision &+= 1; updateHistory() }
        }
    }
    @Published var tool: EditorTool = .select
    @Published var backgroundShown = false
    @Published var backgroundPreview: RenderAppearance?
    @Published var selectedID: UUID?
    @Published var pendingCrop: CGRect?
    @Published var colorHex = "#EB6F92"
    @Published var lineWidth: Double = 6
    @Published var fontSize: Double = 32
    @Published var toast: String?
    @Published var renderError: String?
    @Published var saving: UUID?
    @Published var copyingImage: CopyTarget?
    @Published var isCopyingText = false
    @Published var textSelectionState = TextSelectionState.idle
    @Published var selectedText = ""
    // nil fits the window; a value is displayed pixels divided by source pixels.
    @Published var zoom: CGFloat? { didSet { if zoom == nil { pan = .zero } } }
    @Published var displayedZoom: CGFloat = 1
    // Store the offset in image pixels to preserve the viewport while the
    // canvas is recreated for history or a language change.
    var pan = CGPoint.zero
    @Published private(set) var savedURL: URL?
    @Published private(set) var clipboardIsStale = false
    @Published private(set) var canUndo = false
    @Published private(set) var canRedo = false
    private var past: [Snapshot] = []
    private var future: [Snapshot] = []
    private var toastTask: Task<Void, Never>?
    private var savedOutput: Output?
    private var copiedOutput: Output?
    private var loadedSnapshot: Snapshot?
    private var interaction: Snapshot?
    private var styleSubscription: AnyCancellable?
    var finishEditing: (() -> Void)?

    init() {
        style = Preferences.shared.defaultStyle
        // Listen after assignment so both directions see the completed value.
        // External changes remain a single undoable step in an open document.
        styleSubscription = NotificationCenter.default.publisher(for: .rimvaBackgroundStyleChanged)
            .sink { [weak self] _ in
                guard let self, self.style != Preferences.shared.defaultStyle else { return }
                if self.image != nil, !self.isInteracting { self.checkpoint() }
                self.style = Preferences.shared.defaultStyle
            }
    }

    private var snapshot: Snapshot { Snapshot(state: state, style: style, backgroundHidden: backgroundHidden) }
    var effectiveStyle: BackgroundStyle { snapshot.effectiveStyle }
    var output: Output {
        Output(documentID: documentID, snapshot: snapshot, appearance: Preferences.shared.renderAppearance)
    }
    private func matches(_ previous: Output) -> Bool {
        snapshot == previous.snapshot && previous.background == output.background
    }
    var hasUnsavedChanges: Bool { image != nil && savedOutput.map(matches) != true }
    var hasEdits: Bool { image != nil && snapshot != loadedSnapshot }
    var isInteracting: Bool { interaction != nil }
    var canEditImage: Bool { image != nil && !historyShown && renderError == nil }

    var selected: Annotation? { state.annotations.first { $0.id == selectedID } }
    var nextNumber: Int { (state.annotations.lazy.filter { $0.kind == .number }.map(\.number).max() ?? 0) + 1 }
    var outputSize: CGSize { guard let image else { return .zero }; return ImageRenderer.outputSize(image: image, state: state, style: effectiveStyle) }
    var canApplyCrop: Bool {
        guard let pendingCrop else { return false }
        return pendingCrop.width >= 2 && pendingCrop.height >= 2
    }
    private var sourceRect: CGRect? {
        image.map { ImageRenderer.sourceRect(image: $0, state: state, style: effectiveStyle) }
    }
    private var hasFullCropSelection: Bool { tool == .crop && pendingCrop != nil && pendingCrop == sourceRect }

    func load(_ image: CGImage, windowBounds: CGRect? = nil) {
        saving = nil; copyingImage = nil; renderError = nil
        isCopyingText = false; textSelectionState = .idle; selectedText = ""
        historyShown = false
        captureID = nil
        backgroundShown = false
        backgroundPreview = nil
        documentID = UUID()
        self.image = image
        backgroundHidden = false
        style = Preferences.shared.defaultStyle
        state = EditState(windowBounds: windowBounds)
        tool = .select
        selectedID = nil
        pendingCrop = nil
        zoom = nil
        displayedZoom = 1
        savedURL = nil; savedOutput = nil; copiedOutput = nil; clipboardIsStale = false
        toastTask?.cancel(); toast = nil
        interaction = nil
        past.removeAll(); future.removeAll(); updateHistory()
        loadedSnapshot = snapshot
    }

    func releaseImage() {
        saving = nil; copyingImage = nil; renderError = nil
        tool = .select
        isCopyingText = false; textSelectionState = .idle; selectedText = ""
        historyShown = false
        captureID = nil
        backgroundShown = false
        backgroundPreview = nil
        backgroundHidden = false
        image = nil; state = EditState(); selectedID = nil; pendingCrop = nil
        zoom = nil
        savedURL = nil; savedOutput = nil; copiedOutput = nil; clipboardIsStale = false; interaction = nil
        loadedSnapshot = nil
        toastTask?.cancel(); toast = nil
        past.removeAll(); future.removeAll(); updateHistory()
    }

    func checkpoint() {
        endInteraction()
        past.append(snapshot)
        // History stores vector edits and style only, never copies of the source.
        if past.count > 60 { past.removeFirst() }
        future.removeAll(); updateHistory()
    }
    // A click, an empty text field, or a discarded tiny shape must not create an undo step.
    func beginInteraction() { if interaction == nil { interaction = snapshot } }
    func endInteraction() {
        guard let initial = interaction else { return }
        interaction = nil
        guard initial != snapshot else { return }
        past.append(initial)
        if past.count > 60 { past.removeFirst() }
        future.removeAll(); updateHistory()
    }
    @discardableResult func markSaved(to url: URL, from request: Output? = nil) -> Bool {
        let saved = request ?? output
        guard image != nil, saved.documentID == documentID else { return false }
        savedOutput = saved
        savedURL = url
        return matches(saved)
    }
    func markCopied(from request: Output? = nil) {
        let copied = request ?? output
        guard image != nil, copied.documentID == documentID else { return }
        copiedOutput = copied
        refreshClipboardStatus()
    }
    func refreshClipboardStatus() {
        let stale = copiedOutput.map { !matches($0) } ?? false
        if clipboardIsStale != stale { clipboardIsStale = stale }
    }
    private func updateHistory() {
        let undo = !past.isEmpty || interaction.map { $0 != snapshot } == true
        if canUndo != undo { canUndo = undo }
        if canRedo != !future.isEmpty { canRedo = !future.isEmpty }
    }
    func undo() { finishEditing?(); endInteraction(); guard let value = past.popLast() else { return }; future.append(snapshot); restore(value) }
    func redo() { finishEditing?(); endInteraction(); guard let value = future.popLast() else { return }; past.append(snapshot); restore(value) }
    private func restore(_ value: Snapshot) {
        let oldSource = sourceRect
        state = value.state
        style = value.style
        backgroundHidden = value.backgroundHidden
        if tool == .crop, oldSource != sourceRect { pendingCrop = sourceRect }
        selectedID = nil
        updateHistory()
    }
    func setBackgroundHidden(_ hidden: Bool) {
        guard image != nil, backgroundHidden != hidden, !hidden || style.enabled else { return }
        finishEditing?()
        checkpoint()
        // The untouched selection should still cover the full window when its native margins appear.
        let refreshCrop = hasFullCropSelection
        backgroundHidden = hidden
        if refreshCrop { pendingCrop = sourceRect }
    }
    func changeStyle(_ update: (inout BackgroundStyle) -> Void) {
        var next = style; update(&next)
        guard next != style else { return }
        checkpoint(); style = next
    }
    func updateSelected(_ update: (inout Annotation) -> Void) {
        finishEditing?()
        guard let index = state.annotations.firstIndex(where: { $0.id == selectedID }) else { return }
        var next = state.annotations[index]; update(&next)
        guard next != state.annotations[index] else { return }
        if next.kind == .text, next.fontSize != state.annotations[index].fontSize, let sourceRect {
            next.fitText(in: sourceRect)
        }
        checkpoint(); state.annotations[index] = next
    }
    func duplicateSelected() {
        finishEditing?()
        guard let selected, let sourceRect else { return }
        let offset = CGSize(width: selected.rect.maxX + 16 <= sourceRect.maxX ? 16 : -16,
                            height: selected.rect.maxY + 16 <= sourceRect.maxY ? 16 : -16)
        var copy = selected.moved(by: selected.rect.clampedTranslation(offset, inside: sourceRect))
        copy.id = UUID()
        if copy.kind == .number { copy.number = nextNumber }
        checkpoint()
        state.annotations.append(copy)
        selectedID = copy.id
        tool = .select
    }
    func deleteSelected() {
        finishEditing?()
        guard let selectedID, selected != nil else { return }
        checkpoint(); state.annotations.removeAll { $0.id == selectedID }; self.selectedID = nil
    }
    func selectTool(_ value: EditorTool) {
        guard value != .selectText || TextSelectionOverlay.isSupported else {
            notify(L("此设备不支持图上选字。"))
            return
        }
        finishEditing?()
        tool = value == .selectText && tool == .selectText ? .select : value
        textSelectionState = .idle
        selectedText = ""
        if value != .select { selectedID = nil }
        pendingCrop = value == .crop ? sourceRect : nil
    }
    func applyCrop() {
        guard let sourceRect, let pendingCrop, canApplyCrop else { return }
        let crop = pendingCrop.integral.intersection(sourceRect)
        guard crop.width >= 2, crop.height >= 2 else { return }
        if crop != sourceRect {
            checkpoint()
            state.crop = crop
            zoom = nil
        }
        self.pendingCrop = nil
        tool = .select
    }

    static func clampedZoom(_ value: CGFloat) -> CGFloat { min(8, max(0.01, value)) }
    func zoomBy(_ factor: CGFloat) { zoom = Self.clampedZoom((zoom ?? displayedZoom) * factor) }

    func nudge(by proposed: CGSize, repeating: Bool) {
        guard let sourceRect else { return }
        if tool == .crop, let crop = pendingCrop {
            let delta = crop.clampedTranslation(proposed, inside: sourceRect)
            pendingCrop = crop.offsetBy(dx: delta.width, dy: delta.height)
        } else if let selected, let index = state.annotations.firstIndex(where: { $0.id == selected.id }) {
            let delta = selected.rect.clampedTranslation(proposed, inside: sourceRect)
            guard delta != .zero else { return }
            if !repeating || !canUndo || canRedo { checkpoint() }
            state.annotations[index] = selected.moved(by: delta)
        }
    }
    func notify(_ message: String) {
        toastTask?.cancel(); toast = message
        CaptureFeedback.announce(message)
        toastTask = Task { try? await Task.sleep(for: .seconds(2.4)); guard !Task.isCancelled else { return }; toast = nil }
    }
}
