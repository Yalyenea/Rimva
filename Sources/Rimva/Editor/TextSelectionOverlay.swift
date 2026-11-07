import AppKit
import VisionKit

/// Keeps Live Text coordinates local to the displayed screenshot, including when
/// the surrounding canvas is flipped, zoomed, or panned.
@MainActor
final class TextSelectionOverlay: NSObject, ImageAnalysisOverlayViewDelegate {
    enum Failure: Error { case unsupported }

    static var isSupported: Bool { ImageAnalyzer.isSupported }

    let view: NSView
    var onSelectionChanged: ((String) -> Void)?

    private let overlayView = ImageAnalysisOverlayView(frame: .zero)
    private var generation = UUID()

    override init() {
        let host = TextSelectionHostView(frame: .zero)
        view = host
        super.init()
        overlayView.delegate = self
        overlayView.preferredInteractionTypes = .textSelection
        overlayView.isSupplementaryInterfaceHidden = true
        overlayView.autoresizingMask = [.width, .height]
        host.addSubview(overlayView)
        host.isHidden = true
    }

    /// The input must already contain the editor's crop and redactions, so hidden
    /// pixels never become selectable through the analysis result.
    @discardableResult
    func analyze(_ image: CGImage) async throws -> Bool {
        reset()
        guard Self.isSupported else { throw Failure.unsupported }
        let request = generation
        let analyzer = ImageAnalyzer()
        let analysis = try await analyzer.analyze(
            image, orientation: .up, configuration: .init(.text)
        )
        try Task.checkCancellation()
        // VisionKit may finish after the user exits or starts another analysis.
        guard generation == request else { throw CancellationError() }
        overlayView.analysis = analysis
        view.isHidden = false
        return analysis.hasResults(for: .text)
    }

    func reset() {
        generation = UUID()
        overlayView.resetSelection()
        overlayView.analysis = nil
        view.isHidden = true
        onSelectionChanged?("")
    }

    /// Pass the screenshot's full displayed rectangle in the canvas coordinates;
    /// clipping belongs to the canvas, so partial visibility does not rescale text.
    func updateFrame(_ rect: CGRect) {
        guard view.frame != rect else { return }
        view.frame = rect
        overlayView.frame = view.bounds
        overlayView.setContentsRectNeedsUpdate()
    }

    func contentsRect(for overlayView: ImageAnalysisOverlayView) -> CGRect {
        CGRect(x: 0, y: 0, width: 1, height: 1)
    }

    func contentView(for overlayView: ImageAnalysisOverlayView) -> NSView? {
        view
    }

    func textSelectionDidChange(_ overlayView: ImageAnalysisOverlayView) {
        onSelectionChanged?(overlayView.selectedText)
    }

    func overlayView(
        _ overlayView: ImageAnalysisOverlayView,
        shouldBeginAt point: CGPoint,
        forAnalysisType analysisType: ImageAnalysisOverlayView.InteractionTypes
    ) -> Bool {
        !NSEvent.modifierFlags.contains(.option)
    }

    func overlayView(
        _ overlayView: ImageAnalysisOverlayView,
        shouldHandleKeyDownEvent event: NSEvent
    ) -> Bool {
        // Let the canvas handle Escape and app shortcuts while preserving native
        // copy, select-all, and keyboard selection inside Live Text.
        if event.keyCode == 53 { return false }
        let isArrow = (123...126).contains(event.keyCode)
        if event.modifierFlags.contains(.command) {
            let key = event.charactersIgnoringModifiers?.lowercased() ?? ""
            if key == "c", event.modifierFlags.contains(.shift) { return false }
            return isArrow || ["a", "c"].contains(key)
        }
        if event.modifierFlags.contains(.option), !isArrow { return false }
        return true
    }
}

@MainActor
private final class TextSelectionHostView: NSView {
    override var isFlipped: Bool { true }

    override func hitTest(_ point: NSPoint) -> NSView? {
        // ImageAnalysisOverlayView is final. Route canvas gestures before they
        // reach it so Option-drag, scrolling, and pinch retain their usual meaning.
        let event = NSApp.currentEvent
        if NSEvent.modifierFlags.contains(.option)
            || event?.type == .scrollWheel || event?.type == .magnify {
            return nil
        }
        return super.hitTest(point)
    }

    override func scrollWheel(with event: NSEvent) {
        superview?.scrollWheel(with: event)
    }

    override func magnify(with event: NSEvent) {
        superview?.magnify(with: event)
    }
}
