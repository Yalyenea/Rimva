import AppKit
import QuartzCore

/// Carries the capture pixels between two windows without moving the editor itself.
@MainActor
final class CaptureTransition {
    private var panel: NSPanel?
    private weak var canvas: EditorCanvas?

    func play(image: CGImage, from sourceFrame: CGRect, to canvas: EditorCanvas) {
        cancel()
        guard !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion,
              let targetFrame = canvas.captureTransitionFrame,
              !sourceFrame.isEmpty, !targetFrame.isEmpty else { return }
        let fittedSource = Self.aspectFit(image: image, in: sourceFrame)
        let panel = NSPanel(contentRect: fittedSource, styleMask: [.borderless, .nonactivatingPanel],
                            backing: .buffered, defer: false)
        panel.isReleasedWhenClosed = false
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false
        panel.ignoresMouseEvents = true
        panel.hidesOnDeactivate = false
        panel.level = .floating
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient, .ignoresCycle]
        let preview = NSImageView(frame: CGRect(origin: .zero, size: fittedSource.size))
        preview.image = NSImage(cgImage: image, size: fittedSource.size)
        preview.imageScaling = .scaleAxesIndependently
        preview.autoresizingMask = [.width, .height]
        panel.contentView = preview
        self.panel = panel
        self.canvas = canvas
        // Hide the stationary copy until the moving copy arrives at the image bounds.
        canvas.alphaValue = 0
        panel.orderFrontRegardless()
        NSAnimationContext.runAnimationGroup { context in
            context.duration = 0.22
            context.timingFunction = CAMediaTimingFunction(name: .easeOut)
            panel.animator().setFrame(targetFrame, display: true)
        } completionHandler: { [weak self, weak panel] in
            MainActor.assumeIsolated {
                guard let self, let panel, self.panel === panel else { return }
                self.cancel()
            }
        }
    }

    func cancel() {
        canvas?.alphaValue = 1
        canvas = nil
        let closingPanel = panel
        panel = nil
        closingPanel?.orderOut(nil)
        closingPanel?.close()
    }

    private static func aspectFit(image: CGImage, in rect: CGRect) -> CGRect {
        let scale = min(rect.width / CGFloat(image.width), rect.height / CGFloat(image.height))
        let size = CGSize(width: CGFloat(image.width) * scale, height: CGFloat(image.height) * scale)
        return CGRect(x: rect.midX - size.width / 2, y: rect.midY - size.height / 2,
                      width: size.width, height: size.height)
    }
}
