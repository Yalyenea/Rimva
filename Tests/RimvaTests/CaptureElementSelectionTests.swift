import AppKit
import XCTest
@testable import Rimva

final class CaptureElementSelectionTests: XCTestCase {
    func testParagraphUsesTheCombinedBoundsOfItsTextRuns() {
        let first = CaptureElementLookup.ElementBounds(role: NSAccessibility.Role.staticText.rawValue,
                                                      rect: CGRect(x: 30, y: 40, width: 260, height: 22))
        let second = CaptureElementLookup.ElementBounds(role: NSAccessibility.Role.staticText.rawValue,
                                                       rect: CGRect(x: 30, y: 62, width: 180, height: 22))
        let control = CaptureElementLookup.ElementBounds(role: NSAccessibility.Role.button.rawValue,
                                                        rect: CGRect(x: 30, y: 90, width: 100, height: 24))

        XCTAssertEqual(CaptureElementLookup.textGroupBounds([first, second]), CGRect(x: 30, y: 40, width: 260, height: 44))
        XCTAssertNil(CaptureElementLookup.textGroupBounds([first, second, control]))
    }

    @MainActor func testClickCommitsPaddedTextClippedToDisplay() throws {
        let view = makeSelectionView(windowRect: CGRect(x: -50, y: 0, width: 450, height: 300))
        let point = CGPoint(x: 30, y: 110)
        view.elementLookup = { _, _, complete in
            complete(.init(rect: CGRect(x: -30, y: 95, width: 95, height: 50), isText: true))
        }

        view.updateHoverSelection(at: point)
        XCTAssertNil(view.selectedRect)
        XCTAssertFalse(view.canConfirm)
        view.mouseDown(with: try mouse(.leftMouseDown, at: point))
        view.mouseUp(with: try mouse(.leftMouseUp, at: point))

        XCTAssertEqual(view.selectedRect, CGRect(x: 0, y: 87, width: 73, height: 66))
        XCTAssertTrue(view.canConfirm)
    }

    @MainActor func testPaddingStaysInsideWindowAndAppliesOnlyToText() throws {
        let window = CGRect(x: 24, y: 20, width: 320, height: 240)
        let element = CGRect(x: 26, y: 100, width: 40, height: 25)
        let point = CGPoint(x: 30, y: 110)

        for isText in [true, false] {
            let view = makeSelectionView(windowRect: window)
            view.elementLookup = { _, _, complete in complete(.init(rect: element, isText: isText)) }

            view.updateHoverSelection(at: point)
            view.mouseDown(with: try mouse(.leftMouseDown, at: point))
            view.mouseUp(with: try mouse(.leftMouseUp, at: point))

            XCTAssertEqual(view.selectedRect, isText ? CGRect(x: 24, y: 92, width: 50, height: 41) : element)
        }
    }

    @MainActor func testClickInPaddingDoesNotCommitHoveredElement() throws {
        let view = makeSelectionView()
        let inside = CGPoint(x: 104, y: 111)
        let inPadding = CGPoint(x: 90, y: 111)
        view.elementLookup = { _, _, complete in
            complete(.init(rect: CGRect(x: 95, y: 100, width: 40, height: 25), isText: true))
        }

        view.updateHoverSelection(at: inside)
        view.mouseDown(with: try mouse(.leftMouseDown, at: inPadding))
        view.mouseUp(with: try mouse(.leftMouseUp, at: inPadding))

        XCTAssertNil(view.selectedRect)
        XCTAssertFalse(view.canConfirm)
    }

    @MainActor func testDraggingFromHoveredElementCreatesManualSelection() throws {
        let view = makeSelectionView()
        let start = CGPoint(x: 104, y: 111)
        let end = CGPoint(x: 209, y: 165)
        view.elementLookup = { _, _, complete in
            complete(.init(rect: CGRect(x: 95, y: 100, width: 40, height: 25), isText: true))
        }

        view.updateHoverSelection(at: start)
        view.mouseDown(with: try mouse(.leftMouseDown, at: start))
        view.mouseDragged(with: try mouse(.leftMouseDragged, at: end))
        view.mouseUp(with: try mouse(.leftMouseUp, at: end))

        XCTAssertEqual(view.selectedRect, CGRect(origin: start, size: CGSize(width: 105, height: 54)))
    }

    @MainActor func testOldHoverResultCannotBecomeTheNewSelection() throws {
        let view = makeSelectionView()
        var completions: [(CaptureElementLookup.Hit?) -> Void] = []
        view.elementLookup = { _, _, complete in completions.append(complete) }
        let oldPoint = CGPoint(x: 100, y: 120)
        let newPoint = CGPoint(x: 190, y: 180)

        view.updateHoverSelection(at: oldPoint)
        view.updateHoverSelection(at: newPoint)
        XCTAssertEqual(completions.count, 2)
        // A broad element could contain both points even though the later hit test is still pending.
        completions.first?(.init(rect: CGRect(x: 90, y: 110, width: 125, height: 85), isText: false))
        view.mouseDown(with: try mouse(.leftMouseDown, at: newPoint))
        view.mouseUp(with: try mouse(.leftMouseUp, at: newPoint))

        XCTAssertNil(view.selectedRect)
        XCTAssertFalse(view.canConfirm)
    }

    @MainActor private func makeSelectionView(windowRect: CGRect? = nil) -> CaptureSelectionView {
        _ = NSApplication.shared
        let bounds = CGRect(x: 0, y: 0, width: 400, height: 300)
        return CaptureSelectionView(image: nil, size: bounds.size, windowRects: [windowRect ?? bounds])
    }

    private func mouse(_ type: NSEvent.EventType, at point: CGPoint) throws -> NSEvent {
        try XCTUnwrap(NSEvent.mouseEvent(with: type, location: point, modifierFlags: [], timestamp: 0,
                                       windowNumber: 0, context: nil, eventNumber: 0, clickCount: 1, pressure: 0))
    }
}
