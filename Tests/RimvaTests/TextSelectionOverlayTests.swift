import AppKit
import CoreText
import VisionKit
import XCTest
@testable import Rimva

final class TextSelectionOverlayTests: XCTestCase {
    private func image(height: Int = 300, repeatLines: Bool = false) throws -> CGImage {
        let context = try XCTUnwrap(CGContext(data: nil, width: 1_000, height: height,
                                            bitsPerComponent: 8, bytesPerRow: 0,
                                            space: CGColorSpaceCreateDeviceRGB(),
                                            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        context.setFillColor(CGColor(gray: 1, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: 1_000, height: height))
        let attributes: [NSAttributedString.Key: Any] = [
            NSAttributedString.Key(kCTFontAttributeName as String): CTFontCreateWithName("Menlo" as CFString, 36, nil),
            NSAttributedString.Key(kCTForegroundColorAttributeName as String): CGColor(gray: 0, alpha: 1)
        ]
        let lines = repeatLines
            ? stride(from: 30, to: height - 50, by: 70).map { ("Pending analysis must stay cleared", $0) }
            : [("Hello Rimva", 30), ("你好世界", 110)]
        for (text, top) in lines {
            context.textPosition = CGPoint(x: 32, y: height - top - 36)
            CTLineDraw(CTLineCreateWithAttributedString(NSAttributedString(string: text, attributes: attributes)), context)
        }
        return try XCTUnwrap(context.makeImage())
    }

    @MainActor private func makeOverlay() throws -> (TextSelectionOverlay, ImageAnalysisOverlayView) {
        try XCTSkipUnless(TextSelectionOverlay.isSupported, "Live Text is unavailable on this Mac")
        _ = NSApplication.shared
        let adapter = TextSelectionOverlay()
        adapter.updateFrame(CGRect(x: 32, y: 64, width: 1_000, height: 300))
        return (adapter, try XCTUnwrap(adapter.view.subviews.first as? ImageAnalysisOverlayView))
    }

    @MainActor func testNativeAnalysisSelectsEnglishAndChineseAndReportsSelection() async throws {
        let (adapter, native) = try makeOverlay()
        let hasText = try await adapter.analyze(image())
        XCTAssertTrue(hasText)
        XCTAssertTrue(native.text.contains("Hello Rimva"), native.text)
        XCTAssertTrue(native.text.replacingOccurrences(of: " ", with: "").contains("你好世界"), native.text)
        let changed = expectation(description: "Native selection reaches the editor")
        changed.assertForOverFulfill = false
        var selection = ""
        adapter.onSelectionChanged = {
            selection = $0
            if !$0.isEmpty { changed.fulfill() }
        }
        let text = native.text
        native.selectedRanges = [text.startIndex..<text.endIndex]
        await fulfillment(of: [changed], timeout: 2)
        XCTAssertEqual(selection, native.selectedText)
        XCTAssertTrue(native.selectedText.contains("Hello Rimva"))

        let fullCopy = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero,
                                                    modifierFlags: [.command, .shift], timestamp: 0,
                                                    windowNumber: 0, context: nil, characters: "C",
                                                    charactersIgnoringModifiers: "c", isARepeat: false, keyCode: 8))
        XCTAssertFalse(adapter.overlayView(native, shouldHandleKeyDownEvent: fullCopy))
    }

    @MainActor func testZoomAndPanKeepNativeAnalysisAndUnitContentCoordinates() async throws {
        let (adapter, native) = try makeOverlay()
        _ = try await adapter.analyze(image())
        let analysis = try XCTUnwrap(native.analysis)
        let text = native.text
        let rect = CGRect(x: -250, y: -640, width: 2_000, height: 600)
        adapter.updateFrame(rect)
        XCTAssertEqual(adapter.view.frame, rect)
        XCTAssertEqual(native.frame, adapter.view.bounds)
        XCTAssertEqual(adapter.contentsRect(for: native), CGRect(x: 0, y: 0, width: 1, height: 1))
        XCTAssertTrue(adapter.contentView(for: native) === adapter.view)
        XCTAssertTrue(native.analysis === analysis)
        XCTAssertEqual(native.text, text)
    }

    @MainActor func testCanvasCanRetryANoTextResultAndRecognizeTheNextDocument() async throws {
        try XCTSkipUnless(TextSelectionOverlay.isSupported, "Live Text is unavailable on this Mac")
        _ = NSApplication.shared
        let session = EditorSession()
        let canvas = EditorCanvas(session: session)
        let blank = try XCTUnwrap(image().cropping(to: CGRect(x: 0, y: 200, width: 900, height: 100)))
        session.load(blank)
        session.selectTool(.selectText)
        func analyze() async throws {
            canvas.updateTextSelection()
            for _ in 0..<200 {
                if session.textSelectionState != .idle && session.textSelectionState != .loading { return }
                try await Task.sleep(for: .milliseconds(20))
            }
            XCTFail("Live Text did not finish")
        }
        try await analyze()
        XCTAssertEqual(session.textSelectionState, .empty)
        XCTAssertTrue(session.textSelectionState.canRetry)
        session.textSelectionState = .idle
        try await analyze()
        XCTAssertEqual(session.textSelectionState, .empty)
        session.selectTool(.select)
        canvas.updateTextSelection()
        session.load(try image())
        session.selectTool(.selectText)
        try await analyze()
        XCTAssertEqual(session.textSelectionState, .ready)
        XCTAssertTrue(session.selectedText.isEmpty)
        canvas.stopTextSelection()
    }

    @MainActor func testResetClearsResultsAndRejectsAnalysisThatFinishesLater() async throws {
        let (adapter, native) = try makeOverlay()
        _ = try await adapter.analyze(image())
        let text = native.text
        native.selectedRanges = [text.startIndex..<text.endIndex]
        adapter.reset()
        XCTAssertNil(native.analysis)
        XCTAssertTrue(native.selectedText.isEmpty)
        XCTAssertTrue(adapter.view.isHidden)

        // A populated long image keeps real VisionKit work pending while reset runs.
        let input = try image(height: 8_000, repeatLines: true)
        let started = expectation(description: "Analysis has entered VisionKit")
        let pending = Task {
            started.fulfill()
            return try await adapter.analyze(input)
        }
        await fulfillment(of: [started], timeout: 2)
        adapter.reset()
        do {
            _ = try await pending.value
            XCTFail("A reset must reject the previous analysis result")
        } catch is CancellationError {
        }
        XCTAssertNil(native.analysis)
        XCTAssertTrue(adapter.view.isHidden)
    }
}
