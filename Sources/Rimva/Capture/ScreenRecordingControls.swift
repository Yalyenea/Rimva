import AppKit
import RimvaCore
import SwiftUI

@MainActor
final class ScreenRecordingControls: ObservableObject {
    enum Phase {
        case starting, recording(Date), finishing, exporting(RecordingExport.Format, Double)
    }

    @Published private(set) var phase = Phase.starting
    var hasStarted: Bool {
        if case .recording = phase { return true }
        return false
    }

    private let outline: NSPanel
    private let toolbar: NSPanel

    init(screen: NSScreen, selection: CGRect, stop: @escaping () -> Void, cancel: @escaping () -> Void) {
        let region = selection.offsetBy(dx: screen.frame.minX, dy: screen.frame.minY)
        outline = Self.panel(frame: region.insetBy(dx: -1, dy: -1), shadow: false)
        outline.ignoresMouseEvents = true
        outline.contentView = RecordingOutline()

        let insets = screen.safeAreaInsets
        let safe = CGRect(x: screen.frame.minX + insets.left, y: screen.frame.minY + insets.bottom,
                          width: screen.frame.width - insets.left - insets.right,
                          height: screen.frame.height - insets.top - insets.bottom)
        let frame = Self.toolbarFrame(for: region, in: screen.visibleFrame.intersection(safe))
        toolbar = Self.panel(frame: frame, shadow: true)
        toolbar.title = L("录屏")
        toolbar.contentView = NSHostingView(rootView: RecordingToolbar(controls: self, stop: stop, cancel: cancel)
            .ignoresSafeArea())
    }

    func show() {
        outline.orderFrontRegardless()
        toolbar.orderFrontRegardless()
    }

    func startClock() { phase = .recording(Date()) }

    func showProgress() {
        phase = .finishing
        outline.orderOut(nil)
        toolbar.orderFrontRegardless()
    }

    func showExport(_ format: RecordingExport.Format, progress: Double) {
        phase = .exporting(format, progress)
        if !toolbar.isVisible { toolbar.orderFrontRegardless() }
    }

    func hide() {
        outline.orderOut(nil)
        toolbar.orderOut(nil)
    }

    func close() {
        for panel in [outline, toolbar] {
            panel.orderOut(nil)
            panel.contentView = nil
            panel.close()
        }
    }

    static func toolbarFrame(for region: CGRect, in visible: CGRect) -> CGRect {
        let safe = visible.insetBy(dx: 8, dy: 8)
        let width = min(226, safe.width)
        let height = min(38, safe.height)
        let centeredX = min(max(safe.minX, region.midX - width / 2), safe.maxX - width)
        let centeredY = min(max(safe.minY, region.midY - height / 2), safe.maxY - height)
        let below = CGRect(x: centeredX, y: region.minY - height - 10, width: width, height: height)
        let above = CGRect(x: centeredX, y: region.maxY + 10, width: width, height: height)
        let right = CGRect(x: region.maxX + 10, y: centeredY, width: width, height: height)
        let left = CGRect(x: region.minX - width - 10, y: centeredY, width: width, height: height)
        // Keep controls outside the capture where possible. ScreenCaptureKit excludes our windows
        // when a large selection requires the toolbar to sit inside the border.
        return [below, above, right, left].first(where: safe.contains)
            ?? CGRect(x: centeredX, y: safe.minY, width: width, height: height)
    }

    private static func panel(frame: CGRect, shadow: Bool) -> NSPanel {
        let panel = RecordingPanel(contentRect: frame, styleMask: [.borderless, .nonactivatingPanel],
                                   backing: .buffered, defer: false)
        panel.isReleasedWhenClosed = false
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = shadow
        panel.hidesOnDeactivate = false
        panel.level = .floating
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient, .ignoresCycle]
        panel.appearance = Preferences.shared.appearance.native
        return panel
    }
}

@MainActor
private final class RecordingPanel: NSPanel {
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
}

@MainActor
private final class RecordingOutline: NSView {
    override func draw(_ dirtyRect: NSRect) {
        Preferences.shared.palette.error.setStroke()
        let path = NSBezierPath(rect: bounds.insetBy(dx: 0.5, dy: 0.5))
        path.lineWidth = 1
        path.stroke()
    }
}

@MainActor
private struct RecordingToolbar: View {
    @ObservedObject var controls: ScreenRecordingControls
    let stop: () -> Void
    let cancel: () -> Void
    @ObservedObject private var preferences = Preferences.shared
    @State private var confirmsDiscard = false

    var body: some View {
        let palette = preferences.palette
        HStack(spacing: 6) {
            switch controls.phase {
            case .finishing:
                ProgressView().controlSize(.small)
                Text(L("正在生成…"))
            case .exporting(let format, let fraction):
                Text(format.rawValue)
                if format == .gif {
                    ProgressView(value: fraction).progressViewStyle(.linear).tint(Color(nsColor: palette.accent))
                    Text(verbatim: "\(Int(fraction * 100))%").frame(width: 36, alignment: .trailing)
                } else {
                    Text(L("正在保存…"))
                    Spacer()
                }
                cancelButton(L("取消导出，返回保存"))
            case .recording where confirmsDiscard:
                Button(L("继续录制")) { confirmsDiscard = false }.buttonStyle(ThemedActionStyle())
                Spacer(minLength: 0)
                Button(L("丢弃录屏"), action: cancel).buttonStyle(ThemedActionStyle(destructive: true))
            case .starting, .recording:
                status(color: Color(nsColor: palette.error))
                Spacer(minLength: 2)
                cancelButton(controls.hasStarted ? L("丢弃录屏") : L("取消"))
                Button(action: stop) {
                    Label(L("停止"), systemImage: "stop.fill").fixedSize()
                }
                .buttonStyle(ThemedActionStyle(prominent: true))
                .disabled(!controls.hasStarted)
            }
        }
        .font(.system(size: 12, weight: .medium).monospacedDigit())
        .foregroundStyle(Color(nsColor: palette.text))
        .lineLimit(1)
        .padding(.horizontal, 6)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color(nsColor: palette.background), in: RoundedRectangle(cornerRadius: 10))
        .overlay { RoundedRectangle(cornerRadius: 10).strokeBorder(Color(nsColor: palette.separator)) }
    }

    private func cancelButton(_ title: String) -> some View {
        Button {
            if controls.hasStarted { confirmsDiscard = true }
            else { cancel() }
        } label: { Image(systemName: "xmark") }
            .buttonStyle(ThemedActionStyle())
            .accessibilityLabel(title)
            .help(title)
    }

    @ViewBuilder private func status(color: Color) -> some View {
        switch controls.phase {
        case .starting: Text(L("正在准备…"))
        case .recording(let start):
            HStack(spacing: 6) {
                Circle().fill(color).frame(width: 7, height: 7).accessibilityHidden(true)
                TimelineView(.periodic(from: start, by: 1)) { context in
                    let seconds = max(0, Int(context.date.timeIntervalSince(start)))
                    let timer = seconds < 3600 ? String(format: "%02d:%02d", seconds / 60, seconds % 60)
                        : String(format: "%d:%02d:%02d", seconds / 3600, seconds / 60 % 60, seconds % 60)
                    Text(timer).accessibilityLabel(L("录屏")).accessibilityValue(timer)
                }
            }
        case .finishing, .exporting: EmptyView()
        }
    }
}
