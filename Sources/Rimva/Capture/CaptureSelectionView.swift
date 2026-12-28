import AppKit
import RimvaCore

/// Selection geometry uses AppKit points; only the final crop converts to native image pixels.
@MainActor
final class CaptureSelectionView: NSView, NSTextFieldDelegate {
    private static let textPadding: CGFloat = 8

    var copyKeys = ShortcutAction.defaultCopyKeys { didSet { refreshLabels() } }
    var optionHeld = NSEvent.modifierFlags.contains(.option) {
        didSet { if optionHeld != oldValue { updateConfirmButton() } }
    }

    var onActivate: (() -> Void)?
    var onConfirm: ((CaptureAction) -> Void)?
    var onCopyText: (() -> Void)?
    var onCancel: (() -> Void)?
    var elementLookup: ((Int, NSPoint, @escaping (CaptureElementLookup.Hit?) -> Void) -> Void)? { didSet { refreshLabels() } }
    var toolbarSafeBounds: NSRect { didSet { needsLayout = true } }
    var isWindowMode = false { didSet { refreshLabels(); refresh() } }
    var isScrollingMode = false { didSet { refreshLabels(); refresh() } }
    var isRecordingMode = false { didSet { refreshLabels(); refresh() } }
    var isFullScreenMode = false { didSet { selection = isFullScreenMode ? bounds : nil; refreshLabels(); refresh() } }
    var selectedRect: NSRect? { selection }
    private(set) var selectedWindowIndex: Int?
    var canConfirm: Bool {
        guard !isRecognizingText else { return false }
        if isWindowMode { return selectedWindowIndex != nil }
        guard let selection, let pixelRect else { return false }
        if isRecordingMode { return pixelRect.width >= 2 && pixelRect.height >= 2 }
        return isScrollingMode ? selection.width >= 40 && selection.height >= 80 : pixelRect.width >= 1 && pixelRect.height >= 1
    }

    private let image: CGImage?
    private let windowRects: [NSRect]
    private var selection: NSRect?
    private var drag: Drag?
    private var elementCandidate: (windowIndex: Int, hitRect: NSRect, selectionRect: NSRect)?
    private var hasCommittedScrollingSelection = false
    private var canHoverWindows: Bool {
        isWindowMode || (isScrollingMode && !hasCommittedScrollingSelection && drag == nil)
    }
    private var canHoverElements: Bool {
        elementLookup != nil && !isWindowMode && !isScrollingMode && !isRecordingMode && !isFullScreenMode
            && !isRecognizingText && selection == nil && drag == nil
    }
    private var canAdjustSelection: Bool { !isScrollingMode || hasCommittedScrollingSelection }
    private var startPoint = NSPoint.zero
    private var startRect = NSRect.zero
    private var tracking: NSTrackingArea?
    private let toolbar = CaptureToolbarSurface()
    private let cancelButton = CaptureActionButton(title: "", target: nil, action: nil)
    private let editorButton = CaptureActionButton(title: "", target: nil, action: nil)
    private let copyTextButton = CaptureActionButton(title: "", target: nil, action: nil)
    private let confirmButton = CaptureActionButton(title: "", target: nil, action: nil)
    private let widthField = NSTextField(string: "")
    private let heightField = NSTextField(string: "")
    private let ratioButton = CaptureActionButton(title: "", target: nil, action: nil)
    private let ratioPanel = CaptureToolbarSurface()
    private var ratioButtons: [CaptureActionButton] = []
    private var ratioIndex = 0
    var precisionControlsVisible: Bool { !ratioPanel.isHidden }
    private var pointer: NSPoint?
    private(set) var isRecognizingText = false
    private var recognitionMessage: String?
    private var selectedRatio: CGFloat? {
        guard ratioIndex != 0, let image else { return nil }
        let ratios: [CGFloat] = [0, 1, 4 / 3, 16 / 9]
        let scaleX = bounds.width / CGFloat(image.width)
        let scaleY = bounds.height / CGFloat(image.height)
        return ratios[ratioIndex] * scaleX / scaleY
    }

    private enum Drag: Equatable {
        case windowCandidate, elementCandidate, create, move, resize(Int)
    }

    init(image: CGImage?, size: NSSize, windowRects: [NSRect]) {
        self.image = image
        self.windowRects = windowRects
        toolbarSafeBounds = NSRect(origin: .zero, size: size)
        super.init(frame: NSRect(origin: .zero, size: size))
        appearance = Preferences.shared.appearance.native
        addSubview(toolbar)
        for button in [cancelButton, copyTextButton, editorButton, confirmButton] {
            button.cell = CaptureActionCell(textCell: "")
            button.setButtonType(.momentaryPushIn)
            button.isBordered = false
            button.focusRingType = .none
            button.font = .systemFont(ofSize: 12, weight: .medium)
            button.target = self
            toolbar.addSubview(button)
        }
        (cancelButton.cell as? CaptureActionCell)?.symbol = "xmark"
        (editorButton.cell as? CaptureActionCell)?.symbol = "pencil"
        (copyTextButton.cell as? CaptureActionCell)?.symbol = "text.viewfinder"
        (confirmButton.cell as? CaptureActionCell)?.symbol = "viewfinder"
        cancelButton.action = #selector(cancelSelection)
        editorButton.action = #selector(editSelection)
        copyTextButton.action = #selector(copySelectionText)
        copyTextButton.isEnabled = false
        editorButton.isEnabled = false
        confirmButton.action = #selector(confirmSelection)
        confirmButton.isEnabled = false
        for field in [widthField, heightField] {
            field.cell = CaptureDimensionCell(textCell: "")
            field.font = .monospacedDigitSystemFont(ofSize: 14, weight: .medium)
            field.alignment = .center
            field.isEditable = true; field.isSelectable = true
            field.isBezeled = false; field.isBordered = false; field.drawsBackground = false
            field.focusRingType = .none
            field.target = self; field.action = #selector(resizeFromFields(_:))
            field.delegate = self
            field.formatter = {
                let formatter = NumberFormatter(); formatter.allowsFloats = false; formatter.minimum = 1
                return formatter
            }()
            toolbar.addSubview(field)
        }
        for button in [ratioButton] {
            let cell = CaptureActionCell(textCell: "")
            button.cell = cell
            button.setButtonType(.momentaryPushIn)
            button.isBordered = false; button.focusRingType = .none
            button.font = .systemFont(ofSize: 12, weight: .medium)
            button.target = self
            toolbar.addSubview(button)
        }
        (ratioButton.cell as? CaptureActionCell)?.symbol = "rectangle"
        (ratioButton.cell as? CaptureActionCell)?.showsTitle = false
        ratioButton.action = #selector(toggleRatio)
        addSubview(ratioPanel); ratioPanel.isHidden = true
        for (index, title) in [L("自由"), "1:1", "4:3", "16:9"].enumerated() {
            let button = CaptureActionButton(title: title, target: self, action: #selector(chooseRatio(_:)))
            button.cell = CaptureActionCell(textCell: title)
            button.isBordered = false; button.focusRingType = .none
            button.font = .systemFont(ofSize: 11)
            button.target = self; button.action = #selector(chooseRatio(_:))
            button.tag = index
            button.frame = NSRect(x: 8 + index * 46, y: 8, width: 42, height: 28)
            ratioPanel.addSubview(button); ratioButtons.append(button)
        }
        NotificationCenter.default.addObserver(self, selector: #selector(refreshLabels), name: .rimvaLanguageChanged, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(refreshAppearance), name: .rimvaThemeChanged, object: nil)
        refreshLabels()
        refreshAppearance()
    }

    deinit { NotificationCenter.default.removeObserver(self) }
    @objc private func refreshLabels() {
        cancelButton.title = L("取消")
        cancelButton.setAccessibilityLabel(cancelButton.title)
        cancelButton.toolTip = L("取消 Esc")
        editorButton.title = L("编辑")
        editorButton.toolTip = L("在编辑器中打开")
        editorButton.setAccessibilityLabel(L("在编辑器中打开"))
        editorButton.isHidden = isScrollingMode || isRecordingMode
        copyTextButton.title = L("复制文字")
        copyTextButton.toolTip = isRecognizingText ? L("正在识别文字…") : shortcutHelp(.copyText)
        copyTextButton.setAccessibilityLabel(L("复制文字"))
        copyTextButton.isHidden = isScrollingMode || isWindowMode || isRecordingMode
        updateConfirmButton()
        ratioButtons.first?.title = L("自由")
        widthField.setAccessibilityLabel(L("宽度（像素）"))
        heightField.setAccessibilityLabel(L("高度（像素）"))
        widthField.toolTip = L("宽度（像素）")
        heightField.toolTip = L("高度（像素）")
        ratioButton.setAccessibilityLabel(L("选区比例"))
        updateRatioButtons()
        if isWindowMode {
            setAccessibilityLabel(L("窗口截图。单击窗口截图，空格切换区域，Escape 取消。"))
        } else if isFullScreenMode {
            setAccessibilityLabel(L("全屏截图。回车截图，Escape 取消。"))
        } else if isRecordingMode {
            setAccessibilityLabel(L("录屏选区。拖动框选，回车录制，Escape 取消。"))
        } else if elementLookup != nil {
            setAccessibilityLabel(L("截图选区。单击选择元素或拖动框选，空格切换窗口，回车截图，Escape 取消。"))
        } else {
            setAccessibilityLabel(isScrollingMode ? L("长截屏选区。单击选择窗口或拖动框选，回车开始，Escape 取消。") : L("截图选区。拖动选择，空格切换窗口，回车截图，Escape 取消。"))
        }
        needsLayout = true; needsDisplay = true
        toolbar.needsDisplay = true
    }
    private func shortcutHelp(_ action: ShortcutAction) -> String {
        action.title + (copyKeys[action].map { " (\($0.label))" } ?? "")
    }

    private func updateConfirmButton() {
        let compress = optionHeld && !isScrollingMode && !isRecordingMode
        let cell = confirmButton.cell as? CaptureActionCell
        cell?.symbol = isRecordingMode ? "record.circle" : compress ? "compress" : "viewfinder"
        cell?.selected = compress
        confirmButton.title = isRecordingMode ? L("开始录制") : isScrollingMode ? L("开始") : compress ? L("压缩截图") : L("截图")
        confirmButton.setAccessibilityLabel(compress ? L("压缩复制") : confirmButton.title)
        if isScrollingMode || isRecordingMode {
            confirmButton.toolTip = L("按回车开始")
        } else if compress {
            confirmButton.toolTip = shortcutHelp(.copyCompressed)
        } else {
            let shortcut = copyKeys[.copyCompressed].map { " (\($0.label))" } ?? ""
            var help = [L("按回车截图"), L("按住 ⌥ 压缩复制") + shortcut]
            if copyKeys[.copyImage] != nil { help.append(shortcutHelp(.copyImage)) }
            confirmButton.toolTip = help.joined(separator: "\n")
        }
        confirmButton.needsDisplay = true
    }

    @objc private func refreshAppearance() {
        appearance = Preferences.shared.appearance.native
        for field in [widthField, heightField] { field.textColor = Preferences.shared.palette.text }
        for view in [toolbar, cancelButton, copyTextButton, editorButton, confirmButton, ratioButton, ratioPanel, widthField, heightField] { view.needsDisplay = true }
        needsDisplay = true
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func makeContentView() -> NSView {
        guard let image else { return self }
        let content = NSView(frame: bounds)
        content.wantsLayer = true
        let backdrop = CaptureBackdropView(image: image, frame: content.bounds)
        backdrop.autoresizingMask = [.width, .height]
        content.addSubview(backdrop)
        frame = content.bounds
        autoresizingMask = [.width, .height]
        content.addSubview(self)
        return content
    }
    override var acceptsFirstResponder: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func layout() {
        super.layout()
        let showPrecision = selection != nil && !isWindowMode && !isFullScreenMode && canAdjustSelection
        let buttons = isScrollingMode || isRecordingMode ? [cancelButton, confirmButton] : [copyTextButton, editorButton, cancelButton, confirmButton]
        // Text width + 14-point icon + 5-point gap + symmetric 8-point padding.
        let font = confirmButton.font ?? NSFont.systemFont(ofSize: 12, weight: .medium)
        func buttonWidth(_ title: String) -> CGFloat { ceil((title as NSString).size(withAttributes: [.font: font]).width) + 35 }
        var actionWidths = buttons.map { button -> CGFloat in
            if button === confirmButton && !isScrollingMode && !isRecordingMode {
                return max(buttonWidth(L("截图")), buttonWidth(L("压缩截图")))
            }
            return buttonWidth(button.title)
        }
        let precisionWidth: CGFloat = showPrecision ? 162 : 0
        let fixedWidth = 12 + CGFloat(buttons.count - 1) * 6 + precisionWidth
        let compact = fixedWidth + actionWidths.reduce(0, +) > toolbarSafeBounds.width - 24
        for button in buttons {
            guard let cell = button.cell as? CaptureActionCell, cell.showsTitle == compact else { continue }
            cell.showsTitle = !compact
            button.needsDisplay = true
        }
        if compact { actionWidths = Array(repeating: 28, count: buttons.count) }
        let width = fixedWidth + actionWidths.reduce(0, +)
        toolbar.frame = Self.toolbarFrame(selection: selection, safeBounds: toolbarSafeBounds,
                                          size: NSSize(width: width, height: 40))
        widthField.isHidden = !showPrecision
        heightField.isHidden = !showPrecision
        ratioButton.isHidden = !showPrecision
        toolbar.showsDimensions = showPrecision
        let precisionX: CGFloat = 6
        widthField.frame = NSRect(x: precisionX, y: 6, width: 52, height: 28)
        heightField.frame = NSRect(x: precisionX + 72, y: 6, width: 52, height: 28)
        ratioButton.frame = NSRect(x: precisionX + 128, y: 6, width: 28, height: 28)
        toolbar.multiplicationX = precisionX + 56
        // Keep Cancel beside Capture; precision controls lead the action buttons.
        var buttonX: CGFloat = 6 + precisionWidth
        for (index, button) in buttons.enumerated() {
            button.frame = NSRect(x: buttonX, y: 6, width: actionWidths[index], height: 28)
            buttonX += actionWidths[index] + 6
        }
        if !showPrecision { dismissPrecisionControls() }
        positionPanel(ratioPanel, size: NSSize(width: 196, height: 44), anchor: ratioButton)
    }

    private func positionPanel(_ panel: NSView, size: NSSize, anchor: NSView) {
        let safe = toolbarSafeBounds.insetBy(dx: 12, dy: 12)
        let below = toolbar.frame.minY - size.height - 6
        let y = below >= safe.minY ? below : toolbar.frame.maxY + 6
        let x = toolbar.frame.minX + anchor.frame.minX
        panel.frame = NSRect(x: min(max(safe.minX, x), safe.maxX - size.width),
                            y: min(max(safe.minY, y), safe.maxY - size.height), width: size.width, height: size.height)
    }

    @discardableResult func dismissPrecisionControls() -> Bool {
        let visible = precisionControlsVisible
        ratioPanel.isHidden = true
        if visible { window?.makeFirstResponder(self) }
        return visible
    }

    @objc private func toggleRatio() {
        let show = ratioPanel.isHidden
        dismissPrecisionControls()
        ratioPanel.isHidden = !show
        updateRatioButtons()
    }

    private func updateRatioButtons() {
        let value = ratioButtons[ratioIndex].title
        ratioButton.toolTip = L("%@（%@）", L("选区比例"), value)
        ratioButton.setAccessibilityValue(value)
        (ratioButton.cell as? CaptureActionCell)?.selected = ratioIndex != 0
        ratioButton.needsDisplay = true
        for button in ratioButtons {
            (button.cell as? CaptureActionCell)?.selected = button.tag == ratioIndex
            button.setAccessibilitySelected(button.tag == ratioIndex)
            button.needsDisplay = true
        }
    }

    @objc private func chooseRatio(_ sender: NSButton) {
        ratioIndex = sender.tag
        if selectedRatio != nil { applyDimensions(widthField) }
        updateRatioButtons()
        dismissPrecisionControls()
    }

    static func toolbarFrame(selection: NSRect?, safeBounds: NSRect, size: NSSize) -> NSRect {
        let safe = safeBounds.insetBy(dx: 12, dy: 12)
        let x = min(max(safe.minX, (selection?.midX ?? safe.midX) - size.width / 2), safe.maxX - size.width)
        var y = safe.minY
        if let selection {
            let below = selection.minY - 10 - size.height
            let above = selection.maxY + 10
            if below >= safe.minY {
                y = below
            } else if above + size.height <= safe.maxY {
                y = above
            } else {
                // A maximized window has no room outside it. Keep actions inside its lower edge,
                // rather than pushing them into the menu bar or camera housing.
                y = max(safe.minY, selection.minY + 12)
            }
        }
        y = min(max(safe.minY, y), safe.maxY - size.height)
        return NSRect(origin: NSPoint(x: x, y: y), size: size)
    }

    override func updateTrackingAreas() {
        if let tracking { removeTrackingArea(tracking) }
        let next = NSTrackingArea(rect: .zero, options: [.mouseMoved, .mouseEnteredAndExited, .activeAlways, .inVisibleRect], owner: self)
        addTrackingArea(next)
        tracking = next
        super.updateTrackingAreas()
    }

    override func resetCursorRects() {
        if isFullScreenMode { addCursorRect(bounds, cursor: .arrow); return }
        addCursorRect(bounds, cursor: isWindowMode ? .pointingHand : .crosshair)
        guard !isWindowMode, canAdjustSelection, let selection else { return }
        addCursorRect(selection, cursor: .openHand)
        for (index, point) in selection.resizeHandles.enumerated() {
            let cursor: NSCursor = [1, 5].contains(index) ? .resizeUpDown : ([3, 7].contains(index) ? .resizeLeftRight : .crosshair)
            addCursorRect(NSRect(x: point.x - 7, y: point.y - 7, width: 14, height: 14), cursor: cursor)
        }
    }

    func clearSelection() {
        selection = nil
        selectedWindowIndex = nil
        elementCandidate = nil
        pointer = nil
        drag = nil
        hasCommittedScrollingSelection = false
        refresh()
    }

    func updateWindowSelection(at point: NSPoint) {
        guard canHoverWindows else { return }
        let index = windowRects.firstIndex(where: { $0.contains(point) })
        let rect = index.map { windowRects[$0].intersection(bounds) }
        guard index != selectedWindowIndex || rect != selection else { return }
        selectedWindowIndex = index
        selection = rect
        refresh()
    }

    func updateHoverSelection(at point: NSPoint) {
        if canHoverWindows {
            onActivate?()
            updateWindowSelection(at: point)
            if isWindowMode || selection != nil { return }
        }
        // Once committed, the selection is stationary and has no loupe to redraw.
        guard selection == nil, drag == nil else { return }
        pointer = clamped(point)
        needsDisplay = true
        guard canHoverElements, !toolbar.frame.contains(point),
              let windowIndex = windowRects.firstIndex(where: { $0.contains(point) }) else {
            elementCandidate = nil
            return
        }
        if let candidate = elementCandidate, candidate.windowIndex != windowIndex || !candidate.hitRect.contains(point) {
            elementCandidate = nil
        }
        elementLookup?(windowIndex, point) { [weak self] hit in
            guard let self, self.canHoverElements, self.pointer == point else { return }
            let visibleWindow = self.windowRects[windowIndex].intersection(self.bounds)
            if let hit, visibleWindow.contains(point), hit.rect.contains(point) {
                // Keep the hit target tight and clip the text's surroundings to its own window.
                let padding = hit.isText ? Self.textPadding : 0
                let selectionRect = hit.rect.insetBy(dx: -padding, dy: -padding).intersection(visibleWindow)
                self.elementCandidate = (windowIndex, hit.rect.intersection(visibleWindow), selectionRect)
            } else {
                self.elementCandidate = nil
            }
            self.needsDisplay = true
        }
    }

    override func mouseEntered(with event: NSEvent) {
        updateHoverSelection(at: convert(event.locationInWindow, from: nil))
    }
    override func mouseMoved(with event: NSEvent) {
        updateHoverSelection(at: convert(event.locationInWindow, from: nil))
    }

    override func mouseExited(with event: NSEvent) {
        pointer = nil
        if drag != .elementCandidate { elementCandidate = nil }
        needsDisplay = true
    }

    override func mouseDown(with event: NSEvent) {
        guard !isRecognizingText else { return }
        dismissPrecisionControls()
        onActivate?()
        if !isWindowMode {
            window?.makeKey()
            window?.makeFirstResponder(self)
        }
        guard !isFullScreenMode else { return }
        let point = clamped(convert(event.locationInWindow, from: nil))
        pointer = point
        if isWindowMode {
            // Resolve the target at the click, even if no hover event arrived first.
            updateWindowSelection(at: point)
            confirm(using: event.modifierFlags)
            return
        }
        startPoint = point
        if isScrollingMode && !hasCommittedScrollingSelection {
            updateWindowSelection(at: point)
            // Keep the suggested window until the gesture distinguishes a click from a manual drag.
            drag = .windowCandidate
            return
        }
        if canHoverElements, let candidate = elementCandidate, candidate.hitRect.contains(point),
           windowRects.firstIndex(where: { $0.contains(point) }) == candidate.windowIndex {
            // A click commits the visible hint; a drag still draws a free selection from here.
            drag = .elementCandidate
            return
        }
        if let selection {
            startRect = selection
            if let handle = selection.resizeHandles.nearestHandle(to: point) {
                drag = .resize(handle)
                return
            }
            if selection.contains(point) {
                if event.clickCount == 2 { confirm(using: event.modifierFlags); return }
                drag = .move
                NSCursor.closedHand.set()
                return
            }
        }
        elementCandidate = nil
        selectedWindowIndex = nil
        selection = NSRect(origin: point, size: .zero)
        startRect = .zero
        drag = .create
        refresh()
    }

    override func mouseDragged(with event: NSEvent) {
        guard !isRecognizingText else { return }
        guard let drag else { return }
        let point = clamped(convert(event.locationInWindow, from: nil))
        pointer = point
        switch drag {
        case .windowCandidate, .elementCandidate, .create:
            if drag != .create {
                guard hypot(point.x - startPoint.x, point.y - startPoint.y) >= 3 else { return }
                if drag == .windowCandidate { hasCommittedScrollingSelection = true }
                elementCandidate = nil
                selectedWindowIndex = nil
                self.drag = .create
            }
            let ratio = selectedRatio ?? (event.modifierFlags.contains(.shift) ? 1 : nil)
            selection = ratio.map { fittedRect(from: startPoint, to: point, ratio: $0) }
                ?? rect(between: startPoint, and: point)
        case .move:
            let x = min(max(0, startRect.minX + point.x - startPoint.x), bounds.width - startRect.width)
            let y = min(max(0, startRect.minY + point.y - startPoint.y), bounds.height - startRect.height)
            selection = NSRect(origin: NSPoint(x: x, y: y), size: startRect.size)
        case .resize(let handle):
            if let ratio = selectedRatio {
                let opposite = startRect.resizeHandles[(handle + 4) % 8]
                selection = fittedRect(from: opposite, to: point, ratio: ratio, handle: handle)
                break
            }
            selection = startRect.resizing(handle: handle, to: point)
        }
        refresh()
    }

    // A corner pins the opposite corner. A side pins the opposite midpoint and
    // expands equally on either side of it, stopping at the first screen edge.
    private func fittedRect(from anchor: CGPoint, to point: CGPoint, ratio: CGFloat, handle: Int? = nil) -> CGRect {
        let centerX = handle == 1 || handle == 5
        let centerY = handle == 3 || handle == 7
        let left = point.x < anchor.x || (point.x == anchor.x && anchor.x == bounds.maxX)
        let down = point.y < anchor.y || (point.y == anchor.y && anchor.y == bounds.maxY)
        let maxWidth = centerX ? 2 * min(anchor.x, bounds.width - anchor.x) : left ? anchor.x : bounds.width - anchor.x
        let maxHeight = centerY ? 2 * min(anchor.y, bounds.height - anchor.y) : down ? anchor.y : bounds.height - anchor.y
        let width = min(maxWidth, maxHeight * ratio,
                        max(centerX ? 0 : abs(point.x - anchor.x), centerY ? 0 : abs(point.y - anchor.y) * ratio))
        let height = width / ratio
        return CGRect(x: anchor.x - (centerX ? width / 2 : left ? width : 0),
                      y: anchor.y - (centerY ? height / 2 : down ? height : 0),
                      width: width, height: height)
    }

    override func mouseUp(with event: NSEvent) {
        switch drag {
        case .windowCandidate:
            hasCommittedScrollingSelection = selection != nil
        case .elementCandidate:
            selection = elementCandidate?.selectionRect
        default:
            break
        }
        if selection?.isEmpty == true { selection = nil }
        elementCandidate = nil
        drag = nil
        refresh()
        if canHoverElements { updateHoverSelection(at: convert(event.locationInWindow, from: nil)) }
    }

    override func draw(_ dirtyRect: NSRect) {
        // The screenshot lives in its own layer; clear the transparent overlay on each redraw.
        if image != nil { NSGraphicsContext.current?.cgContext.clear(bounds) }
        let mask = NSBezierPath(rect: bounds)
        let highlightedRect = selection ?? elementCandidate?.selectionRect
        if let highlightedRect, !highlightedRect.isEmpty { mask.appendRect(highlightedRect) }
        mask.windingRule = .evenOdd
        NSColor.black.withAlphaComponent(image == nil ? 0.22 : 0.38).setFill()
        mask.fill()
        if let highlightedRect, !highlightedRect.isEmpty {
            Preferences.shared.palette.accent.setStroke()
            let outline = NSBezierPath(rect: highlightedRect.insetBy(dx: 0.5, dy: 0.5))
            outline.lineWidth = 2
            outline.stroke()
        }
        if let selection, !selection.isEmpty {
            if !isWindowMode && !isFullScreenMode && canAdjustSelection {
                for point in selection.resizeHandles {
                    let handle = NSBezierPath(roundedRect: NSRect(x: point.x - 4, y: point.y - 4, width: 8, height: 8), xRadius: 2, yRadius: 2)
                    NSColor.white.setFill()
                    handle.fill()
                    Preferences.shared.palette.accent.setStroke()
                    handle.lineWidth = 1
                    handle.stroke()
                }
            }
            // Region dimensions already live in the toolbar; only window mode and validation need a badge.
            if let pixelRect, isWindowMode || ((isScrollingMode || isRecordingMode) && !canConfirm) {
                let text = isScrollingMode ? L("长截屏选区至少为 40 × 80 pt")
                    : isRecordingMode ? L("录屏选区至少为 2 × 2 px") : "\(Int(pixelRect.width)) × \(Int(pixelRect.height)) px"
                let y = selection.maxY + 10 > bounds.height - 80 ? max(80, selection.minY - 36) : selection.maxY + 10
                drawBadge(text, centerX: selection.midX, y: y, fontSize: 11)
            }
        }
        if let pointer, !isWindowMode, !isFullScreenMode, elementCandidate == nil, drag != .move,
           (selection == nil && !toolbar.frame.contains(pointer)) || drag != nil {
            drawMagnifier(at: pointer)
        }

        if let message = recognitionMessage {
            let above = toolbar.frame.maxY + 8
            let y = above + 28 < toolbarSafeBounds.maxY ? above : toolbar.frame.minY - 34
            drawBadge(message, centerX: toolbar.frame.midX, y: y, fontSize: 12)
        }

    }

    func selectedImage() -> CGImage? {
        // Window mode passes its selected window ID to ScreenCaptureKit, never a desktop crop.
        guard !isWindowMode, let image, let pixelRect, pixelRect.width >= 1, pixelRect.height >= 1 else { return nil }
        if pixelRect == CGRect(x: 0, y: 0, width: image.width, height: image.height) { return image }
        guard let colorSpace = image.colorSpace,
              let cropped = image.cropping(to: pixelRect),
              let context = CGContext(data: nil, width: cropped.width, height: cropped.height,
                                      bitsPerComponent: 8, bytesPerRow: 0,
                                      space: colorSpace,
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        // A CGImage subimage retains the entire screen backing; keep only the selected pixels.
        context.draw(cropped, in: CGRect(x: 0, y: 0, width: cropped.width, height: cropped.height))
        return context.makeImage()
    }

    private var pixelRect: CGRect? {
        guard let selection, !selection.isEmpty else { return nil }
        let scaleX = image.map { CGFloat($0.width) / bounds.width } ?? window?.backingScaleFactor ?? 1
        let scaleY = image.map { CGFloat($0.height) / bounds.height } ?? window?.backingScaleFactor ?? 1
        // CGImage crops from the top-left; AppKit selection coordinates start at the bottom-left.
        let left = (selection.minX * scaleX).rounded()
        let right = (selection.maxX * scaleX).rounded()
        let top = ((bounds.height - selection.maxY) * scaleY).rounded()
        let bottom = ((bounds.height - selection.minY) * scaleY).rounded()
        return CGRect(x: left, y: top, width: right - left, height: bottom - top)
            .intersection(CGRect(x: 0, y: 0, width: bounds.width * scaleX, height: bounds.height * scaleY))
    }

    private func refresh() {
        recognitionMessage = nil
        toolbar.isHidden = isWindowMode
        if isWindowMode { dismissPrecisionControls() }
        confirmButton.isEnabled = canConfirm
        editorButton.isEnabled = canConfirm
        copyTextButton.isEnabled = canConfirm
        needsLayout = true
        if let pixelRect {
            widthField.integerValue = Int(pixelRect.width); heightField.integerValue = Int(pixelRect.height)
        }
        needsDisplay = true
        invalidateCursorRects()
    }

    func handleCopyShortcut(_ event: NSEvent) -> Bool {
        guard !isScrollingMode, !isRecordingMode, !isWindowMode,
              let command = copyKeys.first(where: { $0.value.matches(event) })?.key else { return false }
        if window?.firstResponder is NSTextView, window?.makeFirstResponder(self) != true { return true }
        guard canConfirm else { NSSound.beep(); return true }
        if command == .copyText { copySelectionText() }
        else { onConfirm?(CaptureAction(shortcut: command)) }
        return true
    }

    override func keyDown(with event: NSEvent) {
        if handleCopyShortcut(event) { return }
        guard !isRecognizingText else { return }
        guard [123, 124, 125, 126].contains(event.keyCode), !isWindowMode, !isFullScreenMode,
              let image, var selection else { super.keyDown(with: event); return }
        let step: CGFloat = event.modifierFlags.contains(.shift) ? 10 : 1
        let dx: CGFloat = event.keyCode == 123 ? -step : event.keyCode == 124 ? step : 0
        let dy: CGFloat = event.keyCode == 125 ? -step : event.keyCode == 126 ? step : 0
        let scaleX = bounds.width / CGFloat(image.width), scaleY = bounds.height / CGFloat(image.height)
        if event.modifierFlags.contains(.option) {
            let proposed = CGSize(width: max(scaleX, selection.width + dx * scaleX),
                                  height: max(scaleY, selection.height + dy * scaleY))
            let available = CGSize(width: bounds.maxX - selection.minX, height: bounds.maxY - selection.minY)
            selection.size = fittedSize(proposed, in: available, useHeight: dy != 0)
        } else {
            selection.origin.x = min(bounds.maxX - selection.width, max(0, selection.minX + dx * scaleX))
            selection.origin.y = min(bounds.maxY - selection.height, max(0, selection.minY + dy * scaleY))
        }
        if isScrollingMode { hasCommittedScrollingSelection = true }
        self.selection = selection; refresh()
    }

    @objc private func resizeFromFields(_ sender: Any?) {
        applyDimensions(sender)
        dismissPrecisionControls()
    }

    private func applyDimensions(_ sender: Any?) {
        guard let image, var selection else { return }
        let proposed = CGSize(width: max(1, CGFloat(widthField.integerValue)) * bounds.width / CGFloat(image.width),
                              height: max(1, CGFloat(heightField.integerValue)) * bounds.height / CGFloat(image.height))
        selection.size = fittedSize(proposed, in: bounds.size, useHeight: sender as? NSTextField === heightField)
        selection.origin.x = min(selection.minX, bounds.maxX - selection.width)
        selection.origin.y = min(selection.minY, bounds.maxY - selection.height)
        self.selection = selection
        refresh()
    }

    private func fittedSize(_ proposed: CGSize, in limit: CGSize, useHeight: Bool) -> CGSize {
        guard let ratio = selectedRatio else {
            return CGSize(width: min(proposed.width, limit.width), height: min(proposed.height, limit.height))
        }
        let width = min(limit.width, limit.height * ratio, useHeight ? proposed.height * ratio : proposed.width)
        return CGSize(width: width, height: width / ratio)
    }

    func controlTextDidBeginEditing(_ notification: Notification) {
        (notification.object as? NSTextField)?.needsDisplay = true
    }

    func controlTextDidEndEditing(_ notification: Notification) {
        (notification.object as? NSTextField)?.needsDisplay = true
        applyDimensions(notification.object)
    }

    static func magnifierFrame(near point: CGPoint, in safeBounds: CGRect, avoiding toolbar: CGRect) -> CGRect {
        let safe = safeBounds.insetBy(dx: 8, dy: 8)
        let side: CGFloat = 102
        let offset: CGFloat = 24
        let xs = [point.x + offset, point.x - offset - side]
        let ys = [point.y + offset, point.y - offset - side, toolbar.maxY + 8, toolbar.minY - side - 8]
        for x in xs {
            for y in ys {
                let frame = CGRect(x: x, y: y, width: side, height: side)
                if safe.contains(frame), !frame.intersects(toolbar) { return frame }
            }
        }
        // When one axis is tight, slide along the edge without crossing the pointer.
        let x = point.x < safe.midX ? xs[0] : xs[1]
        let y = point.y < safe.midY ? ys[0] : ys[1]
        return CGRect(x: min(max(safe.minX, x), safe.maxX - side),
                      y: min(max(safe.minY, y), safe.maxY - side), width: side, height: side)
    }

    private func drawMagnifier(at point: NSPoint) {
        guard let image else { return }
        let scaleX = CGFloat(image.width) / bounds.width, scaleY = CGFloat(image.height) / bounds.height
        let x = min(image.width - 1, Int((point.x * scaleX).rounded()))
        let y = min(image.height - 1, Int(((bounds.height - point.y) * scaleY).rounded()))
        let source = CGRect(x: x - 8, y: y - 8, width: 17, height: 17)
        let sample = source.intersection(CGRect(x: 0, y: 0, width: image.width, height: image.height))
        guard let crop = image.cropping(to: sample) else { return }
        let box = Self.magnifierFrame(near: point, in: toolbarSafeBounds, avoiding: toolbar.frame)
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current?.imageInterpolation = .none
        NSColor.black.setFill(); box.fill()
        let destination = NSRect(x: box.minX + (sample.minX - source.minX) * 6,
                                 y: box.maxY - (sample.maxY - source.minY) * 6,
                                 width: sample.width * 6, height: sample.height * 6)
        let magnified = NSImage(cgImage: crop, size: .zero)
        magnified.cacheMode = .never
        magnified.draw(in: destination)
        let path = NSBezierPath(rect: box)
        // Leave the sampled pixel visible on both light and dark content.
        path.appendRect(box.insetBy(dx: 47, dy: 47))
        for sign: CGFloat in [-1, 1] {
            path.move(to: NSPoint(x: box.midX + sign * 6, y: box.midY))
            path.line(to: NSPoint(x: box.midX + sign * 18, y: box.midY))
            path.move(to: NSPoint(x: box.midX, y: box.midY + sign * 6))
            path.line(to: NSPoint(x: box.midX, y: box.midY + sign * 18))
        }
        NSColor.black.withAlphaComponent(0.7).setStroke()
        path.lineWidth = 2; path.stroke()
        NSColor.white.setStroke()
        path.lineWidth = 1; path.stroke()
        NSGraphicsContext.restoreGraphicsState()
    }

    private func invalidateCursorRects() { window?.invalidateCursorRects(for: self) }
    private func clamped(_ p: NSPoint) -> NSPoint {
        NSPoint(x: min(max(0, p.x), bounds.width), y: min(max(0, p.y), bounds.height))
    }
    private func rect(between a: NSPoint, and b: NSPoint) -> NSRect {
        NSRect(x: min(a.x, b.x), y: min(a.y, b.y), width: abs(a.x - b.x), height: abs(a.y - b.y))
    }
    private func drawBadge(_ text: String, centerX: CGFloat, y: CGFloat, fontSize: CGFloat) {
        let palette = Preferences.shared.palette
        let attributes: [NSAttributedString.Key: Any] = [.font: NSFont.monospacedDigitSystemFont(ofSize: fontSize, weight: .regular), .foregroundColor: palette.secondary]
        let size = (text as NSString).size(withAttributes: attributes)
        let width = size.width + 16
        let box = NSRect(x: min(max(12, centerX - width / 2), bounds.width - width - 12), y: y, width: width, height: size.height + 12)
        let shape = NSBezierPath(roundedRect: box, xRadius: 6, yRadius: 6)
        palette.background.setFill(); shape.fill()
        palette.separator.setStroke(); shape.lineWidth = 0.5; shape.stroke()
        (text as NSString).draw(at: NSPoint(x: box.minX + 8, y: box.minY + 6), withAttributes: attributes)
    }

    @objc private func cancelSelection() { onCancel?() }
    @objc private func copySelectionText() {
        guard canConfirm, !isWindowMode, !isScrollingMode, !isRecordingMode else { return }
        onCopyText?()
    }

    func setTextRecognitionState(isRecognizing: Bool, message: String? = nil) {
        isRecognizingText = isRecognizing
        refresh()
        recognitionMessage = isRecognizing ? L("正在识别文字…") : message
        (copyTextButton.cell as? CaptureActionCell)?.symbol = isRecognizing ? "hourglass" : "text.viewfinder"
        for field in [widthField, heightField] { field.isEnabled = !isRecognizing }
        ratioButton.isEnabled = !isRecognizing
        refreshLabels()
    }
    @objc private func editSelection() { if canConfirm { onConfirm?(.edit) } else { NSSound.beep() } }
    @objc private func confirmSelection() { confirm(using: NSEvent.modifierFlags) }

    private func confirm(using flags: NSEvent.ModifierFlags) {
        guard canConfirm else { NSSound.beep(); return }
        onConfirm?(flags.contains(.option) ? .compressed : .capture)
    }
}

@MainActor
private enum CaptureToolbarDrawing {
    static func cell(_ rect: NSRect, pressed: Bool = false, focused: Bool = false) {
        let palette = Preferences.shared.palette
        let shape = NSBezierPath(roundedRect: rect.insetBy(dx: 0.5, dy: 0.5), xRadius: 6, yRadius: 6)
        (pressed ? palette.selection : palette.elevated).setFill(); shape.fill()
        (focused ? palette.accent : palette.separator).setStroke()
        shape.lineWidth = focused ? 1 : 0.5; shape.stroke()
    }

    static func label(_ title: String, in rect: NSRect, font: NSFont = .systemFont(ofSize: 12),
                      color: NSColor? = nil) {
        let paragraph = NSMutableParagraphStyle(); paragraph.alignment = .center
        let attributes: [NSAttributedString.Key: Any] = [
            .font: font, .foregroundColor: color ?? Preferences.shared.palette.text, .paragraphStyle: paragraph
        ]
        let height = (title as NSString).size(withAttributes: attributes).height
        (title as NSString).draw(in: NSRect(x: rect.minX, y: rect.midY - height / 2, width: rect.width, height: height),
                                withAttributes: attributes)
    }
}

@MainActor
private final class CaptureToolbarSurface: NSView {
    var multiplicationX: CGFloat = 0 { didSet { if oldValue != multiplicationX { needsDisplay = true } } }
    var showsDimensions = false { didSet { if oldValue != showsDimensions { needsDisplay = true } } }
    override func draw(_ dirtyRect: NSRect) {
        let palette = Preferences.shared.palette
        let shape = NSBezierPath(roundedRect: bounds.insetBy(dx: 0.5, dy: 0.5), xRadius: 9, yRadius: 9)
        // Use exactly the launcher's theme colors; screenshots and mockups can carry different color profiles.
        palette.background.setFill(); shape.fill()
        palette.separator.setStroke(); shape.lineWidth = 0.5; shape.stroke()
        if showsDimensions {
            // Use the mathematical multiplication glyph, centered in the same 28-point control row.
            CaptureToolbarDrawing.label("×", in: NSRect(x: multiplicationX, y: 6, width: 12, height: 28),
                                        font: .systemFont(ofSize: 17, weight: .regular), color: palette.secondary)
        }

    }

    override func resetCursorRects() { addCursorRect(bounds, cursor: .arrow) }
    // Toolbar gaps belong to the toolbar, so clicking them cannot create a new selection behind it.
    override func mouseDown(with event: NSEvent) {}
}

@MainActor
private final class CaptureActionButton: NSButton {
    private var hoverTracking: NSTrackingArea?

    override func updateTrackingAreas() {
        if let hoverTracking { removeTrackingArea(hoverTracking) }
        let area = NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect], owner: self)
        addTrackingArea(area); hoverTracking = area
        super.updateTrackingAreas()
    }
    override func mouseEntered(with event: NSEvent) {
        (cell as? CaptureActionCell)?.hovered = true; needsDisplay = true
    }
    override func mouseExited(with event: NSEvent) {
        (cell as? CaptureActionCell)?.hovered = false; needsDisplay = true
    }
}

@MainActor
private final class CaptureActionCell: NSButtonCell {
    var symbol = ""
    var showsTitle = true
    var hovered = false
    var selected = false

    override func draw(withFrame cellFrame: NSRect, in controlView: NSView) {
        drawInterior(withFrame: cellFrame, in: controlView)
    }

    override func drawInterior(withFrame rect: NSRect, in controlView: NSView) {
        let palette = Preferences.shared.palette
        let focused = controlView.window?.firstResponder === controlView
        let active = isEnabled && (hovered || isHighlighted || focused || selected)
        let shape = NSBezierPath(roundedRect: rect.insetBy(dx: 0.25, dy: 0.25), xRadius: 6, yRadius: 6)
        (active ? palette.selection : palette.elevated).setFill(); shape.fill()
        (active ? palette.accent : palette.separator).setStroke(); shape.lineWidth = 0.5; shape.stroke()
        let foreground = isEnabled ? palette.text : palette.secondary.withAlphaComponent(0.5)
        let labelFont = font ?? .systemFont(ofSize: 12, weight: .medium)
        let attributes: [NSAttributedString.Key: Any] = [.font: labelFont, .foregroundColor: foreground]
        let textSize = showsTitle ? (title as NSString).size(withAttributes: attributes) : .zero
        let iconSize: CGFloat = 14
        let hasIcon = !symbol.isEmpty
        let groupWidth = textSize.width + (hasIcon ? iconSize + (showsTitle ? 5 : 0) : 0)
        let startX = rect.midX - groupWidth / 2
        if hasIcon {
            drawSymbol(at: NSPoint(x: startX, y: rect.midY - iconSize / 2), color: foreground, flipped: controlView.isFlipped)
        }
        if showsTitle {
            (title as NSString).draw(at: NSPoint(x: startX + (hasIcon ? iconSize + 5 : 0), y: rect.midY - textSize.height / 2), withAttributes: attributes)
        }
    }

    private func drawSymbol(at origin: NSPoint, color: NSColor, flipped: Bool) {
        // A shared 14-point grid and stroke avoids SF Symbols' differing optical insets.
        NSGraphicsContext.saveGraphicsState()
        defer { NSGraphicsContext.restoreGraphicsState() }
        let transform = NSAffineTransform()
        transform.translateX(by: origin.x, yBy: origin.y + (flipped ? 14 : 0))
        if flipped { transform.scaleX(by: 1, yBy: -1) }
        transform.concat()
        let path = NSBezierPath()
        path.lineWidth = 1.25; path.lineCapStyle = .round; path.lineJoinStyle = .round
        switch symbol {
        case "compress":
            for (x, y, d) in [(5.5, 8.5, -1.0), (8.5, 5.5, 1.0)] {
                path.move(to: NSPoint(x: x + d * 5, y: y - d * 5))
                path.line(to: NSPoint(x: x, y: y))
                path.line(to: NSPoint(x: x + d * 4, y: y))
                path.move(to: NSPoint(x: x, y: y))
                path.line(to: NSPoint(x: x, y: y - d * 4))
            }
        case "xmark":
            path.move(to: NSPoint(x: 1, y: 1)); path.line(to: NSPoint(x: 13, y: 13))
            path.move(to: NSPoint(x: 1, y: 13)); path.line(to: NSPoint(x: 13, y: 1))
        case "pencil":
            path.move(to: NSPoint(x: 1, y: 1))
            for point in [NSPoint(x: 2, y: 5), NSPoint(x: 10, y: 13), NSPoint(x: 13, y: 10), NSPoint(x: 5, y: 2)] {
                path.line(to: point)
            }
            path.close()
            path.move(to: NSPoint(x: 8, y: 11)); path.line(to: NSPoint(x: 11, y: 8))
        case "viewfinder", "text.viewfinder":
            for (x, y, dx, dy) in [(1.0, 1.0, 1.0, 1.0), (13.0, 1.0, -1.0, 1.0),
                                    (13.0, 13.0, -1.0, -1.0), (1.0, 13.0, 1.0, -1.0)] {
                path.move(to: NSPoint(x: x, y: y + 3 * dy))
                path.line(to: NSPoint(x: x, y: y)); path.line(to: NSPoint(x: x + 3 * dx, y: y))
            }
            if symbol == "text.viewfinder" {
                for y in [5.0, 7.0, 9.0] {
                    path.move(to: NSPoint(x: 5, y: y)); path.line(to: NSPoint(x: 9, y: y))
                }
            }
        case "hourglass":
            path.move(to: NSPoint(x: 3, y: 1)); path.line(to: NSPoint(x: 11, y: 1))
            path.line(to: NSPoint(x: 11, y: 4)); path.line(to: NSPoint(x: 3, y: 10))
            path.line(to: NSPoint(x: 3, y: 13)); path.line(to: NSPoint(x: 11, y: 13))
            path.line(to: NSPoint(x: 11, y: 10)); path.line(to: NSPoint(x: 3, y: 4)); path.close()
        case "rectangle":
            path.appendRoundedRect(NSRect(x: 1, y: 3, width: 12, height: 8), xRadius: 1, yRadius: 1)
        default: return
        }
        color.setStroke(); path.stroke()
    }

}

@MainActor
private final class CaptureDimensionCell: NSTextFieldCell {
    override func drawingRect(forBounds rect: NSRect) -> NSRect {
        let textSize = ("0" as NSString).size(withAttributes: [.font: font ?? NSFont.monospacedDigitSystemFont(ofSize: 14, weight: .medium)])
        let height = min(rect.height, ceil(textSize.height))
        return NSRect(x: rect.minX + 4, y: rect.midY - height / 2, width: max(0, rect.width - 8), height: height)
    }

    override func draw(withFrame cellFrame: NSRect, in controlView: NSView) {
        let editing = (controlView as? NSTextField)?.currentEditor() != nil
        CaptureToolbarDrawing.cell(cellFrame, focused: editing)
        if editing {
            super.draw(withFrame: cellFrame, in: controlView)
        } else {
            CaptureToolbarDrawing.label(stringValue, in: cellFrame,
                                        font: font ?? .monospacedDigitSystemFont(ofSize: 12, weight: .regular))
        }
    }
}

/// A separate image layer avoids routing a full display through the overlay's CPU drawing context.
@MainActor
private final class CaptureBackdropView: NSView {
    private let image: CGImage
    override var wantsUpdateLayer: Bool { true }

    init(image: CGImage, frame: NSRect) {
        self.image = image
        super.init(frame: frame)
        wantsLayer = true
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func updateLayer() {
        layer?.contents = image
        layer?.contentsGravity = .resize
        if let window { layer?.contentsScale = window.backingScaleFactor }
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        needsDisplay = true
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        needsDisplay = true
    }
}
