import AppKit

/// Only advance after a confirmed seam has settled. A static page and the end of
/// a document look identical to the stream, so neither should trigger more input.
struct AutomaticScroll {
    enum Decision: Equatable { case wait, advance, stop }
    private var lastHeight = 0
    private var lastChange: TimeInterval = 0
    private var sent: TimeInterval?

    mutating func next(height: Int, matching: Bool, now: TimeInterval) -> Decision {
        if height != lastHeight {
            lastHeight = height
            lastChange = now
            sent = nil
        }
        if let sent { return now - sent >= 0.9 ? .stop : .wait }
        guard height > 0, !matching, now - lastChange >= 0.16 else { return .wait }
        sent = now
        return .advance
    }

    struct Target: Equatable {
        let process: pid_t
        let window: CGWindowID
        let frame: CGRect

        static func at(_ point: CGPoint, excluding outline: CGWindowID) -> Target? {
            guard let windows = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements],
                                                           kCGNullWindowID) as? [[String: Any]] else { return nil }
            return at(point, excluding: outline, in: windows)
        }

        static func at(_ point: CGPoint, excluding outline: CGWindowID, in windows: [[String: Any]]) -> Target? {
            // WindowServer may list the actual cursor at the pointer position.
            // Skip it and our outline, but stop at any menu or floating panel.
            let cursorLevel = Int(CGWindowLevelForKey(.cursorWindow))
            for window in windows {
                guard let id = window[kCGWindowNumber as String] as? CGWindowID, id != outline,
                      let bounds = window[kCGWindowBounds as String] as? NSDictionary,
                      let frame = CGRect(dictionaryRepresentation: bounds), frame.contains(point),
                      (window[kCGWindowAlpha as String] as? Double) != 0 else { continue }
                let layer = window[kCGWindowLayer as String] as? Int
                if layer == cursorLevel { continue }
                guard layer == 0,
                      let process = window[kCGWindowOwnerPID as String] as? pid_t else { return nil }
                return Target(process: process, window: id, frame: frame)
            }
            return nil
        }
    }

    static let eventTag: Int64 = 0x52494D564153
    static func wheelEvent(at point: CGPoint, regionHeight: CGFloat, process: pid_t) -> CGEvent? {
        let distance = Int32(min(240, (regionHeight / 4).rounded(.down)))
        guard distance > 0, let event = CGEvent(scrollWheelEvent2Source: nil, units: .pixel,
                                               wheelCount: 1, wheel1: -distance, wheel2: 0, wheel3: 0) else { return nil }
        event.location = point
        event.flags = []
        event.setIntegerValueField(.eventTargetUnixProcessID, value: Int64(process))
        event.setIntegerValueField(.eventSourceUserData, value: eventTag)
        return event
    }
}
