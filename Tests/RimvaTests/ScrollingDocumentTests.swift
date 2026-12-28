import AppKit
import RimvaCore
import XCTest
@testable import Rimva

final class ScrollingDocumentTests: XCTestCase {
    func testAutomaticScrollSkipsOnlyPointerAndOutlineAboveTheTarget() {
        let frame = CGRect(x: -950, y: 320, width: 680, height: 540)
        let pointer = CGPoint(x: -640, y: 402)
        func window(_ id: CGWindowID, layer: Int, bounds: CGRect = frame) -> [String: Any] {
            [kCGWindowNumber as String: id, kCGWindowLayer as String: layer, kCGWindowBounds as String: bounds.dictionaryRepresentation,
             kCGWindowOwnerPID as String: pid_t(123), kCGWindowAlpha as String: 1.0]
        }
        let cursor = window(1, layer: Int(CGWindowLevelForKey(.cursorWindow)))
        let outline = window(2, layer: Int(CGWindowLevelForKey(.floatingWindow)))
        let page = window(3, layer: 0)
        let menu = window(4, layer: Int(CGWindowLevelForKey(.popUpMenuWindow)))
        func target(_ windows: [[String: Any]]) -> AutomaticScroll.Target? {
            AutomaticScroll.Target.at(pointer, excluding: 2, in: windows)
        }
        XCTAssertEqual(target([cursor, outline, page]), AutomaticScroll.Target(process: 123, window: 3, frame: frame))
        XCTAssertNil(target([cursor, menu, outline, page]))
        XCTAssertNil(target([outline, window(5, layer: 3), page]))
        XCTAssertNil(target([cursor, outline]))
        XCTAssertEqual(target([cursor, outline, window(6, layer: 0), page])?.window, 6)
        XCTAssertEqual(target([cursor, outline, window(7, layer: 3, bounds: .zero), page])?.window, 3)
    }

    func testAutoScrollWaitsForASettledSeamAndStopsAtAnUnchangedFrame() {
        var pace = AutomaticScroll()
        XCTAssertEqual(pace.next(height: 0, matching: false, now: 0.0), .wait)
        XCTAssertEqual(pace.next(height: 480, matching: false, now: 0.1), .wait)
        XCTAssertEqual(pace.next(height: 480, matching: false, now: 0.3), .advance)
        XCTAssertEqual(pace.next(height: 480, matching: false, now: 0.8), .wait)
        XCTAssertEqual(pace.next(height: 520, matching: false, now: 0.9), .wait)
        XCTAssertEqual(pace.next(height: 580, matching: false, now: 1.0), .wait)
        XCTAssertEqual(pace.next(height: 580, matching: true, now: 1.2), .wait)
        XCTAssertEqual(pace.next(height: 580, matching: false, now: 1.3), .advance)
        XCTAssertEqual(pace.next(height: 580, matching: false, now: 2.3), .stop)
    }

    @MainActor func testNativeScrollingRecoversAfterRollbackAndExportsExactRows() throws {
        _ = NSApplication.shared
        let page = Page(frame: NSRect(x: 0, y: 0, width: 317, height: 905))
        let window = NSWindow(contentRect: page.bounds, styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        window.contentView = page
        let original = try snapshot(page)
        let container = NSScrollView(frame: NSRect(x: 0, y: 0, width: 317, height: 190))
        container.verticalScrollElasticity = .none
        container.drawsBackground = false
        window.contentView = container
        window.setContentSize(NSSize(width: 317, height: 190))
        page.autoresizingMask = []
        page.setFrameSize(NSSize(width: 317, height: 905))
        container.documentView = page
        container.layoutSubtreeIfNeeded()

        // An offscreen scroll view need not process a wheel event or refresh its
        // cached layers synchronously. Scroll its clip view, then draw the actual
        // visible document rect so each sample corresponds to the requested move.
        func frame(after delta: CGFloat) throws -> CGImage {
            let clip = container.contentView
            let proposed = clip.bounds.offsetBy(dx: 0, dy: delta)
            clip.scroll(to: clip.constrainBoundsRect(proposed).origin)
            container.reflectScrolledClipView(clip)
            container.layoutSubtreeIfNeeded()
            return try snapshot(page, in: container.documentVisibleRect)
        }

        let first = try frame(after: 0)
        let scale = Int(window.backingScaleFactor)
        XCTAssertEqual(first.height, 190 * scale)
        var stitcher = try ScrollingStitcher(first: first)
        func scroll(_ amount: CGFloat) throws -> ScrollingAppendResult {
            try stitcher.append(frame(after: amount))
        }
        XCTAssertEqual(try scroll(71), .appended(pixels: 71 * scale))
        XCTAssertEqual(container.documentVisibleRect.minY, 71)
        XCTAssertEqual(try scroll(-32), .noOverlap)
        XCTAssertEqual(container.documentVisibleRect.minY, 39)
        XCTAssertEqual(try scroll(32), .unchanged)
        for _ in 1...9 { XCTAssertEqual(try scroll(71), .appended(pixels: 71 * scale)) }
        XCTAssertEqual(try scroll(71), .appended(pixels: 5 * scale))
        XCTAssertEqual(try scroll(71), .unchanged)
        let stitched = try stitcher.image()
        XCTAssertEqual(stitched.width, original.width)
        XCTAssertEqual(stitched.height, original.height)
        let expected = try ScrollingStitcher(first: original).image()
        let expectedBytes = try XCTUnwrap(expected.dataProvider?.data) as Data
        let stitchedBytes = try XCTUnwrap(stitched.dataProvider?.data) as Data
        XCTAssertTrue(stitchedBytes == expectedBytes, "Every screen row must appear once and in order")
        let output = try ImageRenderer.render(image: stitched, state: EditState(), style: BackgroundStyle(enabled: false, rounded: false))
        let png = try ImageExporter.png(output)
        let originalCopy = try ClipboardImage.make(output, quality: nil)
        XCTAssertTrue(originalCopy.data == png)
        let decoded = try ScrollingStitcher(first: ImageExporter.read(data: png)).image()
        let exportedBytes = try XCTUnwrap(decoded.dataProvider?.data) as Data
        XCTAssertTrue(exportedBytes == expectedBytes, "PNG export must preserve the source pixels")

        // Use the production event's pixel delta without posting input to the desktop.
        var auto = try ScrollingStitcher(first: frame(after: -page.bounds.height))
        XCTAssertEqual(container.documentVisibleRect.minY, 0)
        var pace = AutomaticScroll()
        var stopped = false
        for tick in 0..<120 {
            switch pace.next(height: auto.height, matching: false, now: Double(tick) * 0.1) {
            case .wait: continue
            case .stop: stopped = true
            case .advance:
                let wheel = try XCTUnwrap(AutomaticScroll.wheelEvent(at: .zero, regionHeight: container.bounds.height, process: getpid()))
                XCTAssertEqual(wheel.getIntegerValueField(.eventTargetUnixProcessID), Int64(getpid()))
                XCTAssertEqual(wheel.getIntegerValueField(.eventSourceUserData), AutomaticScroll.eventTag)
                let event = try XCTUnwrap(NSEvent(cgEvent: wheel))
                XCTAssertTrue(event.hasPreciseScrollingDeltas)
                XCTAssertEqual(event.scrollingDeltaY, -47)
                let result = try auto.append(frame(after: -event.scrollingDeltaY))
                XCTAssertNotEqual(result, .noOverlap)
            }
            if stopped { break }
        }
        XCTAssertTrue(stopped)
        XCTAssertEqual(auto.height, original.height)
        let automaticBytes = try XCTUnwrap(auto.image().dataProvider?.data) as Data
        XCTAssertTrue(automaticBytes == expectedBytes)
    }

    @MainActor private func snapshot(_ view: NSView, in area: NSRect? = nil) throws -> CGImage {
        let rect = area ?? view.bounds
        let bitmap = try XCTUnwrap(view.bitmapImageRepForCachingDisplay(in: rect))
        view.cacheDisplay(in: rect, to: bitmap)
        return try XCTUnwrap(bitmap.cgImage)
    }

    private final class Page: NSView {
        override var isFlipped: Bool { true }
        override func draw(_ dirtyRect: NSRect) {
            NSColor.white.setFill()
            bounds.fill()
            for index in 0..<42 where !(12...14).contains(index) {
                let y = CGFloat(index * 22 + 4)
                let line = String(format: "%02d   Rimva  •  %06d", index, index * 2657)
                (line as NSString).draw(at: CGPoint(x: 16, y: y), withAttributes: [
                    .font: NSFont.monospacedSystemFont(ofSize: 12, weight: .medium), .foregroundColor: NSColor.black
                ])
                NSColor.darkGray.setFill()
                NSRect(x: 212, y: y + 3, width: CGFloat(10 + index * 47 % 73), height: 7).fill()
            }
        }
    }
}
