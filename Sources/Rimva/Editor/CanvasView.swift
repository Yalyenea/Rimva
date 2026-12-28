import AppKit
import SwiftUI
import RimvaCore

extension Array where Element == Annotation {
    func annotation(at point: CGPoint, scale: CGFloat) -> Annotation? {
        var enclosing: Annotation?
        for mark in reversed() {
            let tolerance = (mark.kind.usesEndpoints ? 8 : 6) / scale
            let radius = tolerance + (mark.kind.supportsLineWidth ? mark.lineWidth / 2 : 0)
            // Reject distant marks before building paths on every pointer movement.
            let margin = radius + (mark.kind == .arrow ? mark.arrowheadLength : 1)
            guard mark.rect.insetBy(dx: -margin, dy: -margin).contains(point) else { continue }
            let path = mark.shapePath
            let inside = !mark.kind.usesEndpoints && path.contains(point)
            if inside && !mark.kind.supportsLineWidth { return mark }
            if path.copy(strokingWithWidth: radius * 2, lineCap: .round, lineJoin: .round, miterLimit: 1)
                .contains(point) { return mark }
            // An empty outline can be dragged from its center, while content
            // visibly enclosed by it remains directly selectable.
            if inside && enclosing == nil { enclosing = mark }
        }
        return enclosing
    }
}

extension Annotation {
    var hasUsableSize: Bool {
        if kind.usesEndpoints { return hypot(end.x - start.x, end.y - start.y) >= 2 }
        return rect.width >= 2 && rect.height >= 2
    }

    @MainActor mutating func fitText(in bounds: CGRect) {
        let height = (text as NSString).boundingRect(
            with: CGSize(width: max(1, rect.width), height: .greatestFiniteMagnitude),
            options: [.usesLineFragmentOrigin, .usesFontLeading],
            attributes: [.font: ImageRenderer.annotationFont(size: fontSize)]
        ).height
        let size = CGSize(width: rect.width, height: max(fontSize * 1.6, ceil(height) + 4))
        let fitted = EditorCanvas.placementRect(at: rect.origin, size: size, within: bounds)
        start = fitted.origin
        end = CGPoint(x: fitted.maxX, y: fitted.maxY)
    }
}

struct CanvasView: NSViewRepresentable {
    @ObservedObject var session: EditorSession
    var onPaste: () -> Void
    var onCopySelectedText: () -> Void
    func makeNSView(context: Context) -> EditorCanvas {
        let view = EditorCanvas(session: session)
        view.onPaste = onPaste; view.onCopySelectedText = onCopySelectedText
        return view
    }
    func updateNSView(_ view: EditorCanvas, context: Context) {
        if session.tool != .text && view.textEditor != nil { view.finishTextEditing() }
        view.updateDisplay()
        view.updateTextSelection()
    }
    static func dismantleNSView(_ view: EditorCanvas, coordinator: ()) { view.stopTextSelection() }
}

@MainActor
final class EditorCanvas: NSView, NSTextViewDelegate {
    private struct DisplayState: Equatable {
        let revision: UInt64
        let zoom: CGFloat?
        let pan: CGPoint
        let tool: EditorTool
        let selection: UUID?
        let crop: CGRect?
        let preview: RenderAppearance?
    }

    private let session: EditorSession
    private var displayState: DisplayState?
    var onPaste: (() -> Void)?
    var onCopySelectedText: (() -> Void)?
    private var origin = CGPoint.zero
    private var scale: CGFloat = 1
    private var imageArea = CGRect.zero
    private var cropOrigin = CGPoint.zero
    private var dragStart = CGPoint.zero
    private var initialMark: Annotation?
    private var resizeHandle: Int?
    private var draggingCrop = false
    private var movingCrop = false
    private var originalCrop = CGRect.zero
    private var cropHandle: Int?
    private var drawingNew = false
    private(set) var textEditor: NSTextView?
    private var editingID: UUID?
    private var renderingError: String?
    private var panStart: CGPoint?
    private var tracking: NSTrackingArea?
    private var hoveredHandle: CGPoint?
    private weak var displayedImage: CGImage?
    private let textSelection = TextSelectionOverlay()
    private var textSelectionTask: Task<Void, Never>?
    private var textSelectionRevision: UInt64?
    private var textSelectionID: UUID?
    private static let resizeCursors: [NSCursor] = [false, true].map { mirrored in
        let image = NSImage(size: NSSize(width: 20, height: 20), flipped: false) { _ in
            func point(_ x: CGFloat, _ y: CGFloat) -> NSPoint { NSPoint(x: mirrored ? 20 - x : x, y: y) }
            let arrow = NSBezierPath()
            arrow.move(to: point(4, 4)); arrow.line(to: point(16, 16))
            arrow.move(to: point(4, 10)); arrow.line(to: point(4, 4)); arrow.line(to: point(10, 4))
            arrow.move(to: point(10, 16)); arrow.line(to: point(16, 16)); arrow.line(to: point(16, 10))
            NSColor.white.setStroke(); arrow.lineWidth = 4; arrow.stroke()
            NSColor.black.setStroke(); arrow.lineWidth = 1.5; arrow.stroke()
            return true
        }
        return NSCursor(image: image, hotSpot: NSPoint(x: 10, y: 10))
    }
    override var isFlipped: Bool { true }
    override var acceptsFirstResponder: Bool { true }

    init(session: EditorSession) {
        self.session = session
        super.init(frame: .zero)
        clipsToBounds = true
        session.finishEditing = { [weak self] in self?.finishTextEditing() }
        addSubview(textSelection.view)
        textSelection.onSelectionChanged = { [weak self] text in
            guard let self, let id = self.textSelectionID else { return }
            DispatchQueue.main.async { [weak self] in
                guard let self, self.textSelectionID == id, self.session.tool == .selectText,
                      self.session.selectedText != text else { return }
                self.session.selectedText = text
            }
        }
        setAccessibilityLabel(L("图片编辑画布"))
        setAccessibilityRole(.image)
        NotificationCenter.default.addObserver(self, selector: #selector(backgroundFilesChanged),
                                               name: .rimvaBackgroundLibraryChanged, object: nil)
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    @objc private func backgroundFilesChanged() { needsDisplay = true }

    func updateDisplay() {
        // A save, clipboard update or toast must not redraw the source while it is being exported.
        let state = DisplayState(revision: session.revision, zoom: session.zoom, pan: session.pan,
                                 tool: session.tool, selection: session.selectedID, crop: session.pendingCrop,
                                 preview: session.backgroundShown ? session.backgroundPreview : nil)
        guard state != displayState else { return }
        displayState = state
        needsDisplay = true
        window?.invalidateCursorRects(for: self)
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        needsDisplay = true
    }

    override func setFrameSize(_ newSize: NSSize) {
        let resized = frame.size != newSize
        super.setFrameSize(newSize)
        guard resized else { return }
        // SwiftUI can resize the native view after its first draw. Recompute fit and
        // hit coordinates even when shrinking the view exposes no new dirty region.
        needsDisplay = true
        window?.invalidateCursorRects(for: self)
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        needsDisplay = true
    }

    // Reserve equal space across tools so a new selection never shifts the canvas.
    private var viewport: CGRect {
        CGRect(x: 32, y: 64, width: max(1, bounds.width - 64), height: max(1, bounds.height - 64 - 48))
    }

    private func reportRenderError(_ message: String?) {
        guard renderingError != message || session.renderError != message else { return }
        renderingError = message
        let revision = session.revision
        // NSView drawing is part of a SwiftUI update. Publish only after it ends,
        // and never transfer a stale error to a different document.
        DispatchQueue.main.async { [weak self] in
            guard let self, self.session.revision == revision, self.renderingError == message,
                  self.session.renderError != message else { return }
            self.session.renderError = message
            if let message { CaptureFeedback.announce(message) }
        }
    }

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        guard let image = session.image, let context = NSGraphicsContext.current?.cgContext else { return }
        let style = session.effectiveStyle
        let layout: RimvaCore.ImageRenderer.Layout
        do { layout = try RimvaCore.ImageRenderer.layout(image: image, state: session.state, style: style) }
        catch { reportRenderError(error.localizedDescription); return }
        let size = layout.size
        displayedImage = image
        let available = viewport
        let backing = convertToBacking(CGSize(width: 1, height: 1)).width
        let fit = min(1 / backing, min(available.width / size.width, available.height / size.height))
        scale = session.zoom.map { $0 / backing } ?? fit
        let zoom = scale * backing
        if abs(session.displayedZoom - zoom) > 0.0001 {
            DispatchQueue.main.async { [weak self] in self?.session.displayedZoom = zoom }
        }
        let horizontal = max(0, (size.width - available.width / scale) / 2)
        let vertical = max(0, (size.height - available.height / scale) / 2)
        session.pan.x = min(horizontal, max(-horizontal, session.pan.x))
        session.pan.y = min(vertical, max(-vertical, session.pan.y))
        origin = CGPoint(x: available.midX + (session.pan.x - size.width / 2) * scale,
                         y: available.midY + (session.pan.y - size.height / 2) * scale)
        // Odd pixel dimensions and fractional trackpad deltas can otherwise put
        // the whole image half a backing pixel out of register at actual size.
        let pixel = convertToBacking(origin)
        origin = convertFromBacking(CGPoint(x: pixel.x.rounded(), y: pixel.y.rounded()))
        cropOrigin = layout.crop.origin
        imageArea = layout.content
        context.saveGState()
        context.translateBy(x: origin.x, y: origin.y)
        context.scaleBy(x: scale, y: scale)
        var visibleState = session.state
        if let editingID { visibleState.annotations.removeAll { $0.id == editingID } }
        let actual: RenderAppearance = effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua ? .dark : .light
        let appearance = session.backgroundShown ? session.backgroundPreview ?? actual : actual
        do {
            try drawCanvas(image: image, state: visibleState, style: style, appearance: appearance,
                           size: size, zoom: zoom, in: context)
            reportRenderError(nil)
        }
        catch {
            reportRenderError(error.localizedDescription)
            context.restoreGState()
            return
        }
        context.restoreGState()
        if session.tool == .crop, let crop = session.pendingCrop { drawCrop(crop, context: context) }
        else if let mark = session.selected, mark.id != editingID { drawSelection(mark, context: context) }
        positionTextEditor()
        textSelection.updateFrame(viewRect(layout.crop))
    }

    private func drawCanvas(image: CGImage, state: EditState, style: RimvaCore.BackgroundStyle,
                            appearance: RenderAppearance, size: CGSize, zoom: CGFloat, in context: CGContext) throws {
        // Sending the original to Core Animation for a small preview can keep a
        // second full-size texture alive. Rasterize only the visible device pixels.
        guard zoom < 1 else {
            try ImageRenderer.draw(image: image, state: state, style: style, appearance: appearance, in: context)
            return
        }
        let visible = CGRect(origin: .zero, size: size).intersection(context.boundingBoxOfClipPath)
        guard !visible.isEmpty else { return }
        let transform = context.ctm
        let pixels = visible.applying(transform).integral
        guard let preview = CGContext(data: nil, width: Int(pixels.width), height: Int(pixels.height),
                                      bitsPerComponent: 8, bytesPerRow: 0,
                                      space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else {
            throw ImageRenderingError.allocationFailed
        }
        preview.translateBy(x: -pixels.minX, y: -pixels.minY)
        preview.concatenate(transform)
        try ImageRenderer.draw(image: image, state: state, style: style, appearance: appearance, in: preview)
        guard let output = preview.makeImage() else { throw ImageRenderingError.allocationFailed }
        context.concatenate(transform.inverted())
        context.interpolationQuality = .none
        context.draw(output, in: pixels)
    }

    func updateTextSelection() {
        guard session.tool == .selectText, !session.historyShown, let image = session.image else {
            if textSelectionRevision != nil { stopTextSelection() }
            return
        }
        let revision = session.revision
        guard textSelectionRevision != revision || (session.textSelectionState == .idle && textSelectionTask == nil) else { return }
        stopTextSelection()
        textSelectionRevision = revision
        let id = UUID()
        textSelectionID = id
        let state = session.state, style = session.effectiveStyle
        textSelectionTask = Task { [weak self] in
            guard let self, !Task.isCancelled, self.textSelectionID == id,
                  self.session.revision == revision, self.session.tool == .selectText else { return }
            defer { if self.textSelectionID == id { self.textSelectionTask = nil } }
            self.session.selectedText = ""
            self.session.textSelectionState = .loading
            do {
                let rendered = try await Task.detached(priority: .userInitiated) {
                    try Task.checkCancellation()
                    return try autoreleasepool { try TextRecognition.imageForRecognition(image, state: state, style: style) }
                }.value
                try Task.checkCancellation()
                let hasText = try await self.textSelection.analyze(rendered)
                try Task.checkCancellation()
                guard self.session.revision == revision, self.session.tool == .selectText else { return }
                self.session.textSelectionState = hasText ? .ready : .empty
                if !hasText { CaptureFeedback.announce(EditorSession.TextSelectionState.empty.message) }
            } catch is CancellationError {
            } catch {
                guard !Task.isCancelled, self.session.revision == revision, self.session.tool == .selectText else { return }
                self.session.textSelectionState = .failed
                CaptureFeedback.announce(EditorSession.TextSelectionState.failed.message)
            }
        }
    }

    func stopTextSelection() {
        textSelectionTask?.cancel()
        textSelectionTask = nil
        textSelectionRevision = nil
        textSelectionID = nil
        textSelection.reset()
    }

    private func viewPoint(_ p: CGPoint) -> CGPoint {
        CGPoint(x: origin.x + (imageArea.minX + p.x - cropOrigin.x) * scale,
                y: origin.y + (imageArea.minY + p.y - cropOrigin.y) * scale)
    }
    private func imagePoint(_ p: CGPoint) -> CGPoint {
        CGPoint(x: (p.x - origin.x) / scale - imageArea.minX + cropOrigin.x,
                y: (p.y - origin.y) / scale - imageArea.minY + cropOrigin.y)
    }
    private func viewRect(_ rect: CGRect) -> CGRect { CGRect(origin: viewPoint(rect.origin), size: CGSize(width: rect.width * scale, height: rect.height * scale)) }
    var captureTransitionFrame: CGRect? {
        guard let window, let image = session.image, displayedImage === image else { return nil }
        let rect = viewRect(sourceBounds)
        guard bounds.contains(rect) else { return nil }
        return window.convertToScreen(convert(rect, to: nil))
    }

    private var sourceBounds: CGRect {
        guard let image = session.image else { return .zero }
        return ImageRenderer.sourceRect(image: image, state: session.state, style: session.effectiveStyle)
    }
    private func clamped(_ p: CGPoint) -> CGPoint {
        let bounds = sourceBounds
        return CGPoint(x: min(bounds.maxX, max(bounds.minX, p.x)), y: min(bounds.maxY, max(bounds.minY, p.y)))
    }
    private func corners(_ rect: CGRect) -> [CGPoint] {
        [CGPoint(x: rect.minX, y: rect.minY), CGPoint(x: rect.maxX, y: rect.minY), CGPoint(x: rect.minX, y: rect.maxY), CGPoint(x: rect.maxX, y: rect.maxY)]
    }
    private func handles(for mark: Annotation) -> [CGPoint] {
        mark.kind.usesEndpoints ? [mark.start, mark.end] : corners(mark.rect)
    }
    private func squareCorner(from anchor: CGPoint, toward point: CGPoint) -> CGPoint {
        let bounds = sourceBounds
        let dx = point.x - anchor.x, dy = point.y - anchor.y
        // An axis with no drag yet has no direction. Use the half with more room.
        let left = dx < 0 || (dx == 0 && anchor.x > bounds.midX)
        let up = dy < 0 || (dy == 0 && anchor.y > bounds.midY)
        let width = left ? anchor.x - bounds.minX : bounds.maxX - anchor.x
        let height = up ? anchor.y - bounds.minY : bounds.maxY - anchor.y
        let side = min(max(abs(dx), abs(dy)), width, height)
        return CGPoint(x: anchor.x + (left ? -side : side), y: anchor.y + (up ? -side : side))
    }

    private func constrainedPoint(for kind: AnnotationKind, from anchor: CGPoint, to point: CGPoint, shift: Bool) -> CGPoint {
        if kind == .number { return squareCorner(from: anchor, toward: point) }
        guard shift, kind != .text else { return point }
        if kind.usesEndpoints {
            let dx = abs(point.x - anchor.x), dy = abs(point.y - anchor.y)
            let cutoff = tan(CGFloat.pi / 8)
            if dy < dx * cutoff { return CGPoint(x: point.x, y: anchor.y) }
            if dx < dy * cutoff { return CGPoint(x: anchor.x, y: point.y) }
        }
        return squareCorner(from: anchor, toward: point)
    }
    private func drawHandle(_ p: CGPoint, context: CGContext) {
        let side: CGFloat = hoveredHandle.map { hypot($0.x - p.x, $0.y - p.y) < 1 } == true ? 10 : 8
        let rect = CGRect(x: p.x - side / 2, y: p.y - side / 2, width: side, height: side)
        context.setFillColor(NSColor.white.cgColor); context.fillEllipse(in: rect)
        context.setStrokeColor(Preferences.shared.palette.accent.cgColor); context.setLineWidth(1); context.strokeEllipse(in: rect)
    }
    private func drawSelection(_ mark: Annotation, context: CGContext) {
        if !mark.kind.usesEndpoints {
            context.setStrokeColor(Preferences.shared.palette.accent.cgColor); context.setLineWidth(1)
            context.stroke(viewRect(mark.rect).insetBy(dx: -3, dy: -3))
        }
        handles(for: mark).forEach { drawHandle(viewPoint($0), context: context) }
    }
    private func drawCrop(_ crop: CGRect, context: CGContext) {
        let all = viewRect(sourceBounds), selection = viewRect(crop)
        let mask = CGMutablePath(); mask.addRect(all); mask.addRect(selection)
        context.addPath(mask); context.setFillColor(NSColor.black.withAlphaComponent(0.46).cgColor); context.fillPath(using: .evenOdd)
        context.setStrokeColor(NSColor.white.cgColor); context.setLineWidth(1); context.stroke(selection)
        crop.resizeHandles.forEach { drawHandle(viewPoint($0), context: context) }
    }

    override func mouseDown(with event: NSEvent) {
        guard session.image != nil else { return }
        finishTextEditing()
        window?.makeFirstResponder(self)
        let view = convert(event.locationInWindow, from: nil)
        if event.modifierFlags.contains(.option) {
            panStart = view; NSCursor.closedHand.set(); return
        }
        let point = clamped(imagePoint(view))
        guard viewRect(sourceBounds).insetBy(dx: -8, dy: -8).contains(view) else { session.selectedID = nil; return }
        dragStart = point
        if session.tool == .crop {
            originalCrop = session.pendingCrop ?? sourceBounds
            cropHandle = originalCrop.resizeHandles.map(viewPoint).nearestHandle(to: view)
            movingCrop = cropHandle == nil && originalCrop.contains(point) && originalCrop != sourceBounds
            draggingCrop = true
            if !movingCrop && cropHandle == nil { session.pendingCrop = CGRect(origin: point, size: .zero) }
            return
        }
        if let selected = session.selected, let index = handles(for: selected).map(viewPoint).nearestHandle(to: view) {
            session.beginInteraction(); initialMark = selected; resizeHandle = index; return
        }
        if session.tool == .select || session.tool == .text {
            let hit = session.state.annotations.annotation(at: imagePoint(view), scale: scale)
            if let hit, session.tool == .select || hit.kind == .text {
                session.selectedID = hit.id
                session.colorHex = hit.colorHex; session.lineWidth = hit.lineWidth; session.fontSize = hit.fontSize
                if hit.kind == .text && (session.tool == .text || event.clickCount == 2) {
                    session.tool = .text; beginTextEditing(hit); return
                }
                session.beginInteraction(); initialMark = hit; resizeHandle = nil
                return
            }
            session.selectedID = nil
            if session.tool == .select { return }
        }
        guard let kind = session.tool.annotation else { return }
        session.beginInteraction()
        let number = kind == .number ? session.nextNumber : 1
        let rect: CGRect
        switch kind {
        case .text:
            let size = CGSize(width: 360, height: max(54, session.fontSize * 1.6))
            rect = Self.placementRect(at: point, size: size, within: sourceBounds)
        case .number:
            let side = min(48, sourceBounds.width, sourceBounds.height)
            let origin = CGPoint(x: point.x - side / 2, y: point.y - side / 2)
            rect = Self.placementRect(at: origin, size: CGSize(width: side, height: side), within: sourceBounds)
        default: rect = CGRect(origin: point, size: .zero)
        }
        let mark = Annotation(kind: kind, start: rect.origin, end: CGPoint(x: rect.maxX, y: rect.maxY), colorHex: session.colorHex, lineWidth: session.lineWidth, fontSize: session.fontSize, number: number)
        session.state.annotations.append(mark); session.selectedID = mark.id
        if kind == .text { beginTextEditing(mark) }
        else { initialMark = mark; drawingNew = kind != .number }
    }

    override func mouseDragged(with event: NSEvent) {
        let view = convert(event.locationInWindow, from: nil)
        if let panStart {
            session.pan.x += (view.x - panStart.x) / scale
            session.pan.y += (view.y - panStart.y) / scale
            self.panStart = view; needsDisplay = true; return
        }
        let point = clamped(imagePoint(view))
        if draggingCrop {
            var rect: CGRect
            if movingCrop {
                let movement = CGSize(width: (point.x - dragStart.x).rounded(), height: (point.y - dragStart.y).rounded())
                let delta = originalCrop.clampedTranslation(movement, inside: sourceBounds)
                rect = originalCrop.offsetBy(dx: delta.width, dy: delta.height)
            } else if let cropHandle {
                rect = originalCrop.resizing(handle: cropHandle, to: point)
            } else { rect = CGRect(x: min(dragStart.x, point.x), y: min(dragStart.y, point.y), width: abs(point.x-dragStart.x), height: abs(point.y-dragStart.y)) }
            session.pendingCrop = rect.integral.intersection(sourceBounds)
            return
        }
        guard let initialMark, let index = session.state.annotations.firstIndex(where: { $0.id == initialMark.id }) else { return }
        var mark = initialMark
        let shift = event.modifierFlags.contains(.shift)
        if drawingNew {
            mark.end = constrainedPoint(for: mark.kind, from: mark.start, to: point, shift: shift)
        } else if let resizeHandle {
            if mark.kind.usesEndpoints {
                let anchor = resizeHandle == 0 ? mark.end : mark.start
                let end = constrainedPoint(for: mark.kind, from: anchor, to: point, shift: shift)
                if resizeHandle == 0 { mark.start = end } else { mark.end = end }
            } else {
                let anchor = corners(initialMark.rect)[3-resizeHandle]
                let corner = constrainedPoint(for: mark.kind, from: anchor, to: point, shift: shift)
                mark.start = CGPoint(x: min(anchor.x, corner.x), y: min(anchor.y, corner.y))
                mark.end = CGPoint(x: max(anchor.x, corner.x), y: max(anchor.y, corner.y))
            }
        }
        else {
            let delta = CGSize(width: point.x - dragStart.x, height: point.y - dragStart.y)
            mark = initialMark.moved(by: initialMark.rect.clampedTranslation(delta, inside: sourceBounds))
        }
        session.state.annotations[index] = mark
    }

    override func mouseUp(with event: NSEvent) {
        if panStart != nil { panStart = nil; window?.invalidateCursorRects(for: self); return }
        if draggingCrop, !session.canApplyCrop { session.pendingCrop = originalCrop }
        if let initialMark, let index = session.state.annotations.firstIndex(where: { $0.id == initialMark.id }) {
            if !session.state.annotations[index].hasUsableSize {
                if drawingNew { session.state.annotations.remove(at: index); session.selectedID = nil }
                else { session.state.annotations[index] = initialMark }
            } else if resizeHandle != nil, initialMark.kind == .text, initialMark != session.state.annotations[index] {
                session.state.annotations[index].fitText(in: sourceBounds)
            }
        }
        initialMark = nil; resizeHandle = nil; drawingNew = false; draggingCrop = false; cropHandle = nil
        if textEditor == nil { session.endInteraction() }
    }

    static func placementRect(at point: CGPoint, size: CGSize, within bounds: CGRect) -> CGRect {
        let size = CGSize(width: min(size.width, bounds.width), height: min(size.height, bounds.height))
        return CGRect(x: max(bounds.minX, min(point.x, bounds.maxX - size.width)),
                      y: max(bounds.minY, min(point.y, bounds.maxY - size.height)), width: size.width, height: size.height)
    }

    private func beginTextEditing(_ mark: Annotation) {
        session.beginInteraction()
        editingID = mark.id
        let text = NSTextView(frame: viewRect(mark.rect))
        text.isRichText = false; text.drawsBackground = false; text.textContainerInset = .zero
        text.allowsUndo = true
        text.isAutomaticQuoteSubstitutionEnabled = false
        text.isAutomaticDashSubstitutionEnabled = false
        text.textContainer?.lineFragmentPadding = 0
        text.font = ImageRenderer.annotationFont(size: mark.fontSize * scale)
        text.textColor = ImageRenderer.color(hex: mark.colorHex)
        text.insertionPointColor = text.textColor ?? .labelColor
        text.string = mark.text; text.delegate = self
        text.isVerticallyResizable = true; text.isHorizontallyResizable = false
        text.textContainer?.widthTracksTextView = true
        text.setAccessibilityLabel(L("标注文字"))
        textEditor = text; addSubview(text); window?.makeFirstResponder(text)
        needsDisplay = true
    }
    private func positionTextEditor() {
        guard let text = textEditor, let mark = session.state.annotations.first(where: { $0.id == editingID }) else { return }
        text.frame = viewRect(mark.rect)
        guard !text.hasMarkedText() else { return }
        text.font = ImageRenderer.annotationFont(size: mark.fontSize * scale)
        text.textColor = ImageRenderer.color(hex: mark.colorHex)
    }
    func textDidChange(_ notification: Notification) {
        guard let text = textEditor, let index = session.state.annotations.firstIndex(where: { $0.id == editingID }) else { return }
        session.beginInteraction()
        var mark = session.state.annotations[index]; mark.text = text.string
        mark.fitText(in: sourceBounds)
        session.state.annotations[index] = mark
    }
    func textView(_ textView: NSTextView, doCommandBy commandSelector: Selector) -> Bool {
        guard commandSelector == #selector(cancelOperation(_:)), !textView.hasMarkedText() else { return false }
        session.selectTool(.select)
        window?.makeFirstResponder(self)
        return true
    }
    func textDidEndEditing(_ notification: Notification) { finishTextEditing() }
    func finishTextEditing() {
        guard let text = textEditor else { return }
        let id = editingID
        text.delegate = nil; textEditor = nil; editingID = nil
        text.removeFromSuperview()
        if let id, let index = session.state.annotations.firstIndex(where: { $0.id == id }), session.state.annotations[index].text.isEmpty { session.state.annotations.remove(at: index); session.selectedID = nil }
        session.endInteraction()
        needsDisplay = true
    }

    override func scrollWheel(with event: NSEvent) {
        if event.modifierFlags.contains(.command) {
            zoom(by: exp(event.scrollingDeltaY * 0.015), around: convert(event.locationInWindow, from: nil))
        } else {
            let multiplier: CGFloat = event.hasPreciseScrollingDeltas ? 1 : 12
            session.pan.x += event.scrollingDeltaX * multiplier / scale
            session.pan.y += event.scrollingDeltaY * multiplier / scale
            needsDisplay = true
            window?.invalidateCursorRects(for: self)
        }
    }

    override func magnify(with event: NSEvent) {
        zoom(by: 1 + event.magnification, around: convert(event.locationInWindow, from: nil))
    }

    func zoom(by factor: CGFloat, around anchor: CGPoint) {
        let backing = convertToBacking(CGSize(width: 1, height: 1)).width
        let old = session.zoom ?? (scale * backing)
        let next = EditorSession.clampedZoom(old * factor)
        // Preserve the source pixel under the gesture, even between coalesced draws.
        let delta = backing * (1 / next - 1 / old)
        session.pan.x += (anchor.x - viewport.midX) * delta
        session.pan.y += (anchor.y - viewport.midY) * delta
        session.zoom = next
    }

    private var activeHandles: [CGPoint] {
        if session.tool == .crop, let crop = session.pendingCrop { return crop.resizeHandles.map(viewPoint) }
        guard let mark = session.selected else { return [] }
        return handles(for: mark).map(viewPoint)
    }

    override func updateTrackingAreas() {
        if let tracking { removeTrackingArea(tracking) }
        let next = NSTrackingArea(rect: .zero, options: [.mouseMoved, .mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect], owner: self)
        addTrackingArea(next); tracking = next
        super.updateTrackingAreas()
    }

    override func mouseMoved(with event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)
        let handles = activeHandles
        let next = handles.nearestHandle(to: point).map { handles[$0] }
        if next != hoveredHandle { hoveredHandle = next; needsDisplay = true }
        if session.tool == .select && next == nil {
            let hit = viewRect(sourceBounds).insetBy(dx: -8, dy: -8).contains(point)
                && session.state.annotations.annotation(at: imagePoint(point), scale: scale) != nil
            (hit ? NSCursor.openHand : .arrow).set()
        }
    }

    override func mouseExited(with event: NSEvent) { hoveredHandle = nil; needsDisplay = true }

    override func resetCursorRects() {
        if session.tool == .selectText { addCursorRect(bounds, cursor: .arrow); return }
        addCursorRect(bounds, cursor: session.tool == .select ? .arrow : session.tool == .text ? .iBeam : .crosshair)
        if session.tool == .crop, let crop = session.pendingCrop, crop != sourceBounds {
            addCursorRect(viewRect(crop), cursor: .openHand)
        }
        for (index, point) in activeHandles.enumerated() {
            let cursor: NSCursor
            if session.tool == .crop {
                switch index {
                case 1, 5: cursor = .resizeUpDown
                case 3, 7: cursor = .resizeLeftRight
                default: cursor = Self.resizeCursors[index.isMultiple(of: 4) ? 1 : 0]
                }
            } else {
                cursor = session.selected?.kind.usesEndpoints == true
                    ? .crosshair : Self.resizeCursors[[0, 3].contains(index) ? 1 : 0]
            }
            addCursorRect(CGRect(x: point.x - 10, y: point.y - 10, width: 20, height: 20), cursor: cursor)
        }
    }

    @objc func paste(_ sender: Any?) { onPaste?() }
    @objc func copy(_ sender: Any?) {
        if session.tool == .selectText { onCopySelectedText?() }
    }
    @objc func undo(_ sender: Any?) { finishTextEditing(); session.undo() }
    @objc func redo(_ sender: Any?) { finishTextEditing(); session.redo() }
}
