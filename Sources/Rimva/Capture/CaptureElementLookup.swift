@preconcurrency import ApplicationServices
import AppKit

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
        case "AXWebArea":
            // A browser can report the viewport itself when the pointer is between paragraphs.
            textBounds = textChildrenBounds(of: hit, containing: point)?.intersection(element.rect)
        case kAXStaticTextRole, NSAccessibility.Role.link.rawValue:
            // Browsers can hit either the paragraph or one of its text runs or links.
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

    nonisolated private static func textChildrenBounds(of element: AXUIElement, containing point: CGPoint? = nil) -> CGRect? {
        textGroupBounds(of: element, containing: point, frame: frame(of:)) { node, count in
            var values: CFArray?
            guard AXUIElementCopyAttributeValues(node, kAXChildrenAttribute as CFString, 0, count, &values) == .success else { return nil }
            return values as? [AXUIElement]
        }
    }

    nonisolated static func textGroupBounds<Node>(
        of group: Node, containing point: CGPoint? = nil,
        frame: (Node) -> ElementBounds?, children: (Node, Int) -> [Node]?
    ) -> CGRect? {
        // Share one budget across the walk so large accessibility trees cannot monopolize hover lookup.
        var remaining = 64

        func textBounds(in group: Node) -> CGRect? {
            guard remaining > 0, let nodes = children(group, remaining + 1), nodes.count <= remaining else { return nil }
            var bounds = CGRect.null
            var containsText = false
            for node in nodes {
                guard remaining > 0, let element = frame(node) else { return nil }
                remaining -= 1
                let rect: CGRect
                switch element.role {
                case kAXStaticTextRole, kAXHeadingRole:
                    rect = element.rect
                    if !rect.isEmpty { containsText = true }
                case kAXGroupRole:
                    guard let nested = textBounds(in: node) else { return nil }
                    rect = nested.intersection(element.rect)
                    if !rect.isEmpty { containsText = true }
                case NSAccessibility.Role.link.rawValue:
                    // Include inline links alongside prose without treating link-only groups as text.
                    rect = element.rect
                default:
                    return nil
                }
                if !rect.isEmpty { bounds = bounds.union(rect) }
            }
            return containsText ? bounds : nil
        }

        func textBounds(at point: CGPoint, below group: Node) -> CGRect? {
            guard remaining > 0, let nodes = children(group, remaining + 1), nodes.count <= remaining else { return nil }
            for node in nodes {
                guard remaining > 0 else { return nil }
                remaining -= 1
                guard let element = frame(node), element.rect.contains(point) else { continue }
                if element.role == kAXGroupRole {
                    if let bounds = textBounds(in: node)?.intersection(element.rect), bounds.contains(point) {
                        return bounds
                    }
                    if let nested = textBounds(at: point, below: node) { return nested.intersection(element.rect) }
                } else if element.role == kAXStaticTextRole || element.role == kAXHeadingRole {
                    return element.rect
                }
            }
            return nil
        }

        if let point { return textBounds(at: point, below: group) }
        return textBounds(in: group)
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
