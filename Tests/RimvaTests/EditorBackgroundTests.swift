import AppKit
import RimvaCore
import XCTest
@testable import Rimva

final class EditorBackgroundTests: XCTestCase {
    @MainActor func testTemporaryBackgroundOverrideUsesTheCurrentDocumentHistory() async throws {
        _ = NSApplication.shared
        let preferences = Preferences.shared
        let previousStyle = preferences.defaultStyle
        defer { preferences.defaultStyle = previousStyle }
        let style = BackgroundStyle(padding: 20, radius: 8, contentOpacity: 0.75)
        preferences.defaultStyle = style

        let session = EditorSession()
        let image = try XCTUnwrap(SampleImage.make())
        let window = CGRect(x: 8, y: 8, width: 100, height: 60)
        let url = URL(fileURLWithPath: "/background-test.png")
        let nativeSize = CGSize(width: image.width, height: image.height)
        session.load(image, windowBounds: window)
        session.markSaved(to: url)
        session.markCopied()

        XCTAssertEqual(session.outputSize, CGSize(width: 140, height: 100))
        session.selectTool(.crop)
        XCTAssertEqual(session.pendingCrop, window)
        let revision = session.revision
        session.setBackgroundHidden(true)
        session.refreshClipboardStatus()
        var hiddenStyle = style
        hiddenStyle.enabled = false
        XCTAssertEqual(session.effectiveStyle, hiddenStyle)
        XCTAssertEqual(session.style, style)
        XCTAssertEqual(preferences.defaultStyle, style)
        XCTAssertEqual(session.outputSize, nativeSize)
        XCTAssertEqual(session.pendingCrop, CGRect(origin: .zero, size: nativeSize))
        session.applyCrop()
        XCTAssertNil(session.state.crop)
        XCTAssertGreaterThan(session.revision, revision)
        XCTAssertTrue(session.hasEdits)
        XCTAssertTrue(session.hasUnsavedChanges)
        XCTAssertTrue(session.clipboardIsStale)

        // Disabling the background exposes the full native window, including its margins.
        let recognizedImage = try TextRecognition.imageForRecognition(image, state: session.state, style: session.effectiveStyle)
        XCTAssertEqual(CGSize(width: recognizedImage.width, height: recognizedImage.height), nativeSize)

        session.undo()
        session.refreshClipboardStatus()
        XCTAssertEqual(session.effectiveStyle, style)
        XCTAssertFalse(session.hasEdits)
        XCTAssertFalse(session.hasUnsavedChanges)
        XCTAssertFalse(session.clipboardIsStale)

        session.redo()
        preferences.defaultStyle.padding = 32
        XCTAssertTrue(session.backgroundHidden)
        XCTAssertEqual(session.outputSize, nativeSize)
        session.setBackgroundHidden(false)
        XCTAssertEqual(session.outputSize, CGSize(width: 164, height: 124))
        session.undo()
        XCTAssertTrue(session.backgroundHidden)
        XCTAssertEqual(preferences.defaultStyle.padding, 32)

        session.load(image, windowBounds: window)
        XCTAssertFalse(session.backgroundHidden)
        XCTAssertFalse(session.canUndo)
        XCTAssertEqual(session.effectiveStyle, preferences.defaultStyle)
        session.setBackgroundHidden(true)
        session.releaseImage()
        XCTAssertFalse(session.backgroundHidden)
        XCTAssertFalse(session.canUndo)
    }
}
