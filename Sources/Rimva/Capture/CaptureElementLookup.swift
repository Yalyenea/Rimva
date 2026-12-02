@preconcurrency import ApplicationServices
import Foundation

@MainActor
final class CaptureElementLookup {
    struct Window: Sendable {
        var processID: pid_t
        var frame: CGRect
    }

    struct Hit: Sendable {
        let rect: CGRect
        let isText: Bool
    }

    struct ElementBounds: Sendable {
        let role: String
        let rect: CGRect
    }

    private struct Query {
        let window: Window
        let point: CGPoint
        let completion: (Hit?) -> Void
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

    func find(in window: Window, at point: CGPoint, completion: @escaping (Hit?) -> Void) {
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
            let hit = await withCheckedContinuation { continuation in
                Self.queue.async { [window = query.window, point = query.point] in
                    continuation.resume(returning: Self.elementHit(in: window, at: point))
                }
            }
            query.completion(hit)
        }
    }

    nonisolated private static func elementHit(in window: Window, at point: CGPoint) -> Hit? {
        // Query the underlying process directly because Rimva's overlay is now frontmost.
        let application = AXUIElementCreateApplication(window.processID)
        AXUIElementSetMessagingTimeout(application, 0.15)
        var hit: AXUIElement?
        guard AXUIElementCopyElementAtPosition(application, Float(point.x), Float(point.y), &hit) == .success,
              let hit, let element = frame(of: hit),
              ![kAXWindowRole, kAXApplicationRole, kAXUnknownRole].contains(element.role),
              element.rect.width >= 1, element.rect.height >= 1 else { return nil }

        let textBounds: CGRect?
        switch element.role {
        case kAXGroupRole:
            textBounds = textChildrenBounds(of: hit)?.intersection(element.rect)
        case kAXStaticTextRole:
            // Browsers can hit either the paragraph or an individual text run inside it.
            textBounds = textGroupParent(of: hit).flatMap { textChildrenBounds(of: $0) }
        default:
            textBounds = nil
        }

        let rect = (textBounds ?? element.rect).intersection(window.frame)
        guard rect != window.frame, rect.contains(point) else { return nil }
        return Hit(rect: rect, isText: textBounds != nil || element.role == kAXStaticTextRole || element.role == kAXHeadingRole)
    }

    nonisolated private static func textGroupParent(of element: AXUIElement) -> AXUIElement? {
        var parentValue: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, kAXParentAttribute as CFString, &parentValue) == .success,
              let parentValue, CFGetTypeID(parentValue) == AXUIElementGetTypeID() else { return nil }
        let parent = parentValue as! AXUIElement
        AXUIElementSetMessagingTimeout(parent, 0.15)
        var role: CFTypeRef?
        guard AXUIElementCopyAttributeValue(parent, kAXRoleAttribute as CFString, &role) == .success,
              role as? String == kAXGroupRole else { return nil }
        return parent
    }

    nonisolated private static func textChildrenBounds(of element: AXUIElement) -> CGRect? {
        // Inspect small text groups without walking large, potentially slow accessibility trees.
        let limit = 24
        var values: CFArray?
        guard AXUIElementCopyAttributeValues(element, kAXChildrenAttribute as CFString, 0, limit + 1, &values) == .success,
              let children = values as? [AXUIElement], children.count <= limit else { return nil }
        return textGroupBounds(children.lazy.map { frame(of: $0) })
    }

    nonisolated static func textGroupBounds(_ children: some Sequence<ElementBounds?>) -> CGRect? {
        var bounds = CGRect.null
        for child in children {
            // Web paragraphs are groups, but groups containing controls keep their original geometry.
            guard let child, child.role == kAXStaticTextRole else { return nil }
            if !child.rect.isEmpty { bounds = bounds.union(child.rect) }
        }
        return bounds.isEmpty ? nil : bounds
    }

    nonisolated private static func frame(of element: AXUIElement) -> ElementBounds? {
        AXUIElementSetMessagingTimeout(element, 0.15)
        let attributes = [kAXRoleAttribute, kAXPositionAttribute, kAXSizeAttribute] as CFArray
        var values: CFArray?
        guard AXUIElementCopyMultipleAttributeValues(element, attributes, .stopOnError, &values) == .success,
              let values = values as? [Any], values.count == 3,
              let role = values[0] as? String,
              let position = geometryValue(values[1]), let size = geometryValue(values[2]) else { return nil }
        var origin = CGPoint.zero
        var dimensions = CGSize.zero
        guard AXValueGetValue(position, .cgPoint, &origin), AXValueGetValue(size, .cgSize, &dimensions),
              [origin.x, origin.y, dimensions.width, dimensions.height].allSatisfy(\.isFinite),
              dimensions.width >= 0, dimensions.height >= 0 else { return nil }
        return ElementBounds(role: role, rect: CGRect(origin: origin, size: dimensions))
    }

    nonisolated private static func geometryValue(_ raw: Any) -> AXValue? {
        let value = raw as CFTypeRef
        guard CFGetTypeID(value) == AXValueGetTypeID() else { return nil }
        return (value as! AXValue)
    }
}
