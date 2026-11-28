@preconcurrency import ApplicationServices
import Foundation

@MainActor
final class CaptureElementLookup {
    struct Window: Sendable {
        var processID: pid_t
        var frame: CGRect
    }

    private struct Query {
        let window: Window
        let point: CGPoint
        let completion: (CGRect?) -> Void
    }

    static let shared = CaptureElementLookup()
    private static let queue = DispatchQueue(label: "Rimva.capture.element-lookup", qos: .userInitiated)
    private var pending: Query?
    private var isRunning = false

    static var permissionGranted: Bool { AXIsProcessTrusted() }

    static func requestPermission() {
        let options = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary
        AXIsProcessTrustedWithOptions(options)
    }

    private init() {}

    func find(in window: Window, at point: CGPoint, completion: @escaping (CGRect?) -> Void) {
        pending = Query(window: window, point: point, completion: completion)
        guard !isRunning else { return }
        isRunning = true
        Task { await resolvePendingQueries() }
    }

    private func resolvePendingQueries() async {
        defer { isRunning = false }
        while pending != nil {
            // Keep one AX request in flight and coalesce pointer motion, even across displays.
            try? await Task.sleep(for: .milliseconds(30))
            guard let query = pending else { return }
            pending = nil
            let rect = await withCheckedContinuation { continuation in
                Self.queue.async { [window = query.window, point = query.point] in
                    continuation.resume(returning: Self.elementFrame(in: window, at: point))
                }
            }
            query.completion(rect)
        }
    }

    nonisolated private static func elementFrame(in window: Window, at point: CGPoint) -> CGRect? {
        // Query the underlying process directly because Rimva's overlay is now frontmost.
        let application = AXUIElementCreateApplication(window.processID)
        AXUIElementSetMessagingTimeout(application, 0.15)
        var hit: AXUIElement?
        guard AXUIElementCopyElementAtPosition(application, Float(point.x), Float(point.y), &hit) == .success,
              let hit else { return nil }

        AXUIElementSetMessagingTimeout(hit, 0.15)
        let attributes = [kAXRoleAttribute, kAXPositionAttribute, kAXSizeAttribute] as CFArray
        var values: CFArray?
        guard AXUIElementCopyMultipleAttributeValues(hit, attributes, .stopOnError, &values) == .success,
              let values = values as? [Any], values.count == 3,
              let role = values[0] as? String, ![kAXWindowRole, kAXApplicationRole, kAXUnknownRole].contains(role),
              let position = geometryValue(values[1]), let size = geometryValue(values[2]) else { return nil }
        var origin = CGPoint.zero
        var dimensions = CGSize.zero
        guard AXValueGetValue(position, .cgPoint, &origin), AXValueGetValue(size, .cgSize, &dimensions),
              [origin.x, origin.y, dimensions.width, dimensions.height].allSatisfy(\.isFinite),
              dimensions.width >= 1, dimensions.height >= 1 else { return nil }

        let rect = CGRect(origin: origin, size: dimensions).intersection(window.frame)
        guard rect != window.frame, rect.contains(point) else { return nil }
        return rect
    }

    nonisolated private static func geometryValue(_ raw: Any) -> AXValue? {
        let value = raw as CFTypeRef
        guard CFGetTypeID(value) == AXValueGetTypeID() else { return nil }
        return (value as! AXValue)
    }
}
