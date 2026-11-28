import AppKit
import XCTest
@testable import Rimva

final class CaptureElementSelectionTests: XCTestCase {
    @MainActor func testClickCommitsOnlyTheVisiblePartOfTheHoveredElement() throws {
        let view = makeSelectionView()
        let point = CGPoint(x: 30, y: 110)
        view.elementLookup = { _, _, complete in
            complete(CGRect(x: -30, y: 95, width: 95, height: 50))
        }

        view.updateHoverSelection(at: point)
        XCTAssertNil(view.selectedRect)
        XCTAssertFalse(view.canConfirm)
        view.mouseDown(with: try mouse(.leftMouseDown, at: point))
        view.mouseUp(with: try mouse(.leftMouseUp, at: point))

        XCTAssertEqual(view.selectedRect, CGRect(x: 0, y: 95, width: 65, height: 50))
        XCTAssertTrue(view.canConfirm)
    }

    @MainActor func testDraggingFromHoveredElementCreatesManualSelection() throws {
        let view = makeSelectionView()
        let start = CGPoint(x: 104, y: 111)
        let end = CGPoint(x: 209, y: 165)
        view.elementLookup = { _, _, complete in
            complete(CGRect(x: 95, y: 100, width: 40, height: 25))
        }

        view.updateHoverSelection(at: start)
        view.mouseDown(with: try mouse(.leftMouseDown, at: start))
        view.mouseDragged(with: try mouse(.leftMouseDragged, at: end))
        view.mouseUp(with: try mouse(.leftMouseUp, at: end))

        XCTAssertEqual(view.selectedRect, CGRect(origin: start, size: CGSize(width: 105, height: 54)))
    }

    @MainActor func testOldHoverResultCannotBecomeTheNewSelection() throws {
        let view = makeSelectionView()
        var completions: [(CGRect?) -> Void] = []
        view.elementLookup = { _, _, complete in completions.append(complete) }
        let oldPoint = CGPoint(x: 100, y: 120)
        let newPoint = CGPoint(x: 190, y: 180)

        view.updateHoverSelection(at: oldPoint)
        view.updateHoverSelection(at: newPoint)
        XCTAssertEqual(completions.count, 2)
        // A broad element could contain both points even though the later hit test is still pending.
        completions.first?(CGRect(x: 90, y: 110, width: 125, height: 85))
        view.mouseDown(with: try mouse(.leftMouseDown, at: newPoint))
        view.mouseUp(with: try mouse(.leftMouseUp, at: newPoint))

        XCTAssertNil(view.selectedRect)
        XCTAssertFalse(view.canConfirm)
    }

    @MainActor private func makeSelectionView() -> CaptureSelectionView {
        _ = NSApplication.shared
        let bounds = CGRect(x: 0, y: 0, width: 400, height: 300)
        return CaptureSelectionView(image: nil, size: bounds.size, windowRects: [bounds])
    }

    private func mouse(_ type: NSEvent.EventType, at point: CGPoint) throws -> NSEvent {
        try XCTUnwrap(NSEvent.mouseEvent(with: type, location: point, modifierFlags: [], timestamp: 0,
                                       windowNumber: 0, context: nil, eventNumber: 0, clickCount: 1, pressure: 0))
    }
}
