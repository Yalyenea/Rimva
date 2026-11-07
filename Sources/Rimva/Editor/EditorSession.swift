import AppKit
import Combine
import RimvaCore

enum EditorTool: String, CaseIterable, Identifiable {
    case select, arrow, rectangle, text, number, redact, crop, selectText
    var id: String { rawValue }
    var title: String { switch self { case .select: return L("选择"); case .arrow: return L("箭头"); case .rectangle: return L("矩形"); case .text: return L("文字"); case .number: return L("序号"); case .redact: return L("遮挡"); case .crop: return L("裁剪"); case .selectText: return L("选取文字") } }
    var symbol: String { switch self { case .select: return "cursorarrow"; case .arrow: return "arrow.up.right"; case .rectangle: return "rectangle"; case .text: return "textformat"; case .number: return "1.circle"; case .redact: return "eye.slash.fill"; case .crop: return "crop"; case .selectText: return "character.cursor.ibeam" } }
    var annotation: AnnotationKind? { AnnotationKind(rawValue: rawValue) }
    var shortcut: String {
        switch self {
        case .select: "v"
        case .arrow: "a"
        case .rectangle: "r"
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
    private struct Snapshot: Equatable { var state: EditState; var style: BackgroundStyle }
    private(set) var revision: UInt64 = 0
    @Published private(set) var image: CGImage? { didSet { revision &+= 1 } }
    @Published var historyShown = false
    var captureID: UUID?
    @Published var state = EditState() { didSet { if state != oldValue { revision &+= 1 }; updateHistory() } }
    @Published var style = BackgroundStyle() {
        didSet {
            if style != oldValue { revision &+= 1 }
            updateHistory()
            if style != Preferences.shared.defaultStyle { Preferences.shared.defaultStyle = style }
        }
    }
    @Published var tool: EditorTool = .select
    @Published var backgroundShown = false
    @Published var selectedID: UUID?
    @Published var pendingCrop: CGRect?
    @Published var colorHex = "#EB6F92"
    @Published var lineWidth: Double = 6
    @Published var fontSize: Double = 32
    @Published var toast: String?
    @Published var isCopyingText = false
    @Published var textSelectionLoading = false
    @Published var selectedText = ""
    // nil fits the window; a value is displayed pixels divided by source pixels.
    @Published var zoom: CGFloat?
    @Published var displayedZoom: CGFloat = 1
    @Published private(set) var savedURL: URL?
    @Published private(set) var clipboardIsStale = false
    @Published private(set) var canUndo = false
    @Published private(set) var canRedo = false
    private var past: [Snapshot] = []
    private var future: [Snapshot] = []
    private var toastTask: Task<Void, Never>?
    private var savedSnapshot: Snapshot?
    private var copiedSnapshot: Snapshot?
    private var loadedSnapshot: Snapshot?
    private var savedBackgroundPath: String?
    private var copiedBackgroundPath: String?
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

    private var snapshot: Snapshot { Snapshot(state: state, style: style) }
    private var renderedBackgroundPath: String? {
        style.enabled && style.source == .image ? style.imagePath(for: Preferences.shared.renderAppearance) : nil
    }
    var hasUnsavedChanges: Bool { image != nil && (snapshot != savedSnapshot || renderedBackgroundPath != savedBackgroundPath) }
    var hasEdits: Bool { image != nil && snapshot != loadedSnapshot }
    var isInteracting: Bool { interaction != nil }

    var selected: Annotation? { state.annotations.first { $0.id == selectedID } }
    var outputSize: CGSize { guard let image else { return .zero }; return ImageRenderer.outputSize(image: image, state: state, style: style) }

    func load(_ image: CGImage, windowBounds: CGRect? = nil) {
        isCopyingText = false; textSelectionLoading = false; selectedText = ""
        historyShown = false
        captureID = nil
        self.image = image
        style = Preferences.shared.defaultStyle
        state = EditState(windowBounds: windowBounds)
        tool = .select
        selectedID = nil
        pendingCrop = nil
        zoom = nil
        savedURL = nil; savedSnapshot = nil; copiedSnapshot = nil; clipboardIsStale = false
        savedBackgroundPath = nil; copiedBackgroundPath = nil
        toastTask?.cancel(); toast = nil
        interaction = nil
        past.removeAll(); future.removeAll(); updateHistory()
        loadedSnapshot = snapshot
    }

    func releaseImage() {
        tool = .select
        isCopyingText = false; textSelectionLoading = false; selectedText = ""
        historyShown = false
        captureID = nil
        backgroundShown = false
        image = nil; state = EditState(); selectedID = nil; pendingCrop = nil
        savedURL = nil; savedSnapshot = nil; copiedSnapshot = nil; clipboardIsStale = false; interaction = nil
        savedBackgroundPath = nil; copiedBackgroundPath = nil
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
    func markSaved(to url: URL) { savedSnapshot = snapshot; savedBackgroundPath = renderedBackgroundPath; savedURL = url }
    func markCopied() { copiedSnapshot = snapshot; copiedBackgroundPath = renderedBackgroundPath; clipboardIsStale = false }
    func refreshClipboardStatus() {
        let stale = copiedSnapshot.map { $0 != snapshot || copiedBackgroundPath != renderedBackgroundPath } ?? false
        if clipboardIsStale != stale { clipboardIsStale = stale }
    }
    private func updateHistory() {
        let undo = !past.isEmpty || interaction.map { $0 != snapshot } == true
        if canUndo != undo { canUndo = undo }
        if canRedo != !future.isEmpty { canRedo = !future.isEmpty }
    }
    func undo() { finishEditing?(); endInteraction(); guard let value = past.popLast() else { return }; future.append(snapshot); state = value.state; style = value.style; selectedID = nil; updateHistory() }
    func redo() { finishEditing?(); endInteraction(); guard let value = future.popLast() else { return }; past.append(snapshot); state = value.state; style = value.style; selectedID = nil; updateHistory() }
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
        checkpoint(); state.annotations[index] = next
    }
    func deleteSelected() {
        finishEditing?()
        guard let selectedID else { return }
        checkpoint(); state.annotations.removeAll { $0.id == selectedID }; self.selectedID = nil
    }
    func selectTool(_ value: EditorTool) {
        guard value != .selectText || TextSelectionOverlay.isSupported else {
            notify(L("此设备不支持图上选字。"))
            return
        }
        finishEditing?()
        tool = value == .selectText && tool == .selectText ? .select : value
        selectedText = ""
        if value != .select { selectedID = nil }
        if value == .crop, let image { pendingCrop = ImageRenderer.sourceRect(image: image, state: state, style: style) }
        else { pendingCrop = nil }
    }
    func applyCrop() {
        guard let image, let pendingCrop, pendingCrop.width >= 2, pendingCrop.height >= 2 else { return }
        if pendingCrop.integral == ImageRenderer.sourceRect(image: image, state: state, style: style) {
            self.pendingCrop = nil; tool = .select; return
        }
        checkpoint(); state.crop = pendingCrop.integral; self.pendingCrop = nil; tool = .select
    }
    func notify(_ message: String) {
        toastTask?.cancel(); toast = message
        toastTask = Task { try? await Task.sleep(for: .seconds(2.4)); guard !Task.isCancelled else { return }; toast = nil }
    }
}
