import AppKit
import CoreText
import RimvaCore
import XCTest
@testable import Rimva

final class OCRWorkflowTests: XCTestCase {
    private var originalStyle: BackgroundStyle?
    private var directory: URL?
    private var controller: AppController?

    @MainActor override func setUp() async throws {
        _ = NSApplication.shared
        originalStyle = Preferences.shared.defaultStyle
        Preferences.shared.defaultStyle = BackgroundStyle(enabled: false, rounded: false)
        let directory = projectDirectory.appendingPathComponent(".tmp/ocr-workflow-\(UUID().uuidString)")
        self.directory = directory
        controller = AppController(hotKey: HotKey(registersShortcuts: false), history: CaptureHistory(directory: directory))
    }

    @MainActor override func tearDown() async throws {
        if let controller {
            await controller.waitForPendingWork()
            await controller.history.flush()
            controller.session.releaseImage()
        }
        controller = nil
        if let originalStyle { Preferences.shared.defaultStyle = originalStyle }
        if let directory, FileManager.default.fileExists(atPath: directory.path) {
            try FileManager.default.removeItem(at: directory)
        }
    }

    private var projectDirectory: URL {
        URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    }

    private func image(lines: [String] = ["Hello Rimva", "你好世界", "let total = 42", "print(total)"]) throws -> CGImage {
        let context = try XCTUnwrap(CGContext(data: nil, width: 1_024, height: 600, bitsPerComponent: 8,
                                            bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                                            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        context.setFillColor(CGColor(gray: 1, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: 1_024, height: 600))
        let font = CTFontCreateWithName("Menlo" as CFString, 32, nil)
        for (index, string) in lines.enumerated() {
            let text = CTLineCreateWithAttributedString(NSAttributedString(string: string, attributes: [
                NSAttributedString.Key(kCTFontAttributeName as String): font,
                NSAttributedString.Key(kCTForegroundColorAttributeName as String): CGColor(gray: 0, alpha: 1)
            ]))
            context.textPosition = CGPoint(x: 48, y: CGFloat(500 - index * 90))
            CTLineDraw(text, context)
        }
        return try XCTUnwrap(context.makeImage())
    }

    @MainActor private func preservingClipboard(_ body: () async throws -> Void) async rethrows {
        let board = NSPasteboard.general
        let saved = (board.pasteboardItems ?? []).map { item in
            let copy = NSPasteboardItem()
            for type in item.types {
                if let data = item.data(forType: type) { copy.setData(data, forType: type) }
            }
            return copy
        }
        defer {
            board.clearContents()
            if !saved.isEmpty { board.writeObjects(saved) }
        }
        try await body()
    }

    @MainActor func testCopyTextCopiesRecognizedLinesAndPreservesDocument() async throws {
        try await preservingClipboard {
            let controller = try XCTUnwrap(self.controller)
            let input = try image()
            // Keep a reusable image for the app's manual OCR and native text-selection checks.
            let fixture = projectDirectory.appendingPathComponent(".tmp/ocr-fixture.png")
            try FileManager.default.createDirectory(at: fixture.deletingLastPathComponent(), withIntermediateDirectories: true)
            try ImageExporter.png(input).write(to: fixture)
            controller.session.load(input)
            let state = controller.session.state, style = controller.session.style
            let revision = controller.session.revision
            let unsaved = controller.session.hasUnsavedChanges
            try ImageExporter.copy(text: "Previous clipboard")
            controller.copyText()
            XCTAssertTrue(controller.session.isCopyingText)
            await controller.waitForPendingWork()
            let text = try XCTUnwrap(NSPasteboard.general.string(forType: .string))
            XCTAssertTrue(text.contains("Hello Rimva"), text)
            XCTAssertTrue(text.contains("你好世界"), text)
            XCTAssertEqual(text.components(separatedBy: "\n").count, 4, text)
            XCTAssertNil(NSPasteboard.general.data(forType: .png))
            XCTAssertTrue(controller.session.image === input)
            XCTAssertEqual(controller.session.state, state)
            XCTAssertEqual(controller.session.style, style)
            XCTAssertEqual(controller.session.revision, revision)
            XCTAssertEqual(controller.session.hasUnsavedChanges, unsaved)
            XCTAssertFalse(controller.session.hasEdits)
            XCTAssertFalse(controller.session.isCopyingText)
            controller.session.state.crop = CGRect(x: 0, y: 0, width: 900, height: 500)
            XCTAssertFalse(controller.session.clipboardIsStale,
                           "Copying text must not mark the screenshot as copied")
        }
    }

    @MainActor func testEmptyRecognitionPreservesClipboard() async throws {
        try await preservingClipboard {
            let controller = try XCTUnwrap(self.controller)
            controller.session.load(try image(lines: []))
            try ImageExporter.copy(text: "Keep this clipboard")
            let version = NSPasteboard.general.changeCount
            controller.copyText()
            await controller.waitForPendingWork()
            XCTAssertEqual(NSPasteboard.general.string(forType: .string), "Keep this clipboard")
            XCTAssertEqual(NSPasteboard.general.changeCount, version)
            XCTAssertEqual(controller.session.toast, L("未识别到文字"))
            XCTAssertFalse(controller.session.isCopyingText)
        }
    }

    @MainActor func testNewClipboardContentWinsOverPendingRecognition() async throws {
        try await preservingClipboard {
            let controller = try XCTUnwrap(self.controller)
            controller.session.load(try image())
            controller.copyText()
            // This write happens before the async task can return to the main actor.
            try ImageExporter.copy(text: "Newer clipboard")
            await controller.waitForPendingWork()
            XCTAssertEqual(NSPasteboard.general.string(forType: .string), "Newer clipboard")
        }
    }

    @MainActor func testNewDocumentPreventsPendingRecognitionFromCopying() async throws {
        try await preservingClipboard {
            let controller = try XCTUnwrap(self.controller)
            controller.session.load(try image())
            try ImageExporter.copy(text: "Keep while replacing image")
            controller.copyText()
            let replacement = try image(lines: ["Replacement document"])
            controller.session.load(replacement)
            await controller.waitForPendingWork()
            XCTAssertEqual(NSPasteboard.general.string(forType: .string), "Keep while replacing image")
            XCTAssertTrue(controller.session.image === replacement)
            XCTAssertFalse(controller.session.hasEdits)
        }
    }

    @MainActor func testCanvasCopyDispatchesSelectedTextThroughResponder() async throws {
        try await preservingClipboard {
            let controller = try XCTUnwrap(self.controller)
            controller.session.load(try image())
            controller.session.tool = .selectText
            let canvas = EditorCanvas(session: controller.session)
            canvas.onCopySelectedText = { controller.copySelectedText() }
            let window = NSWindow(contentRect: CGRect(x: 0, y: 0, width: 600, height: 400),
                                  styleMask: .borderless, backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.contentView = canvas
            defer { canvas.stopTextSelection(); window.close() }
            XCTAssertTrue(window.makeFirstResponder(canvas))
            controller.session.selectedText = "Selected words\n第二行"
            XCTAssertTrue(window.firstResponder?.tryToPerform(#selector(EditorCanvas.copy(_:)), with: nil) == true)
            XCTAssertEqual(NSPasteboard.general.string(forType: .string), "Selected words\n第二行")
            XCTAssertFalse(controller.session.hasEdits)
        }
    }

    @MainActor func testCaptureCopyTextKeepsSelectionForRetryAndDisablesWhileBusy() throws {
        let input = try image()
        let view = CaptureSelectionView(image: input, size: CGSize(width: 512, height: 300), windowRects: [])
        view.isFullScreenMode = true
        view.layoutSubtreeIfNeeded()
        let button = try XCTUnwrap(view.subviews.flatMap(\.subviews).compactMap { $0 as? NSButton }
            .first { $0.accessibilityLabel() == L("复制文字") })
        let selected = view.selectedRect
        var requests = 0
        view.onCopyText = { requests += 1 }
        XCTAssertTrue(button.isEnabled)
        button.performClick(nil)
        XCTAssertEqual(requests, 1)
        view.setTextRecognitionState(isRecognizing: true)
        XCTAssertFalse(button.isEnabled)
        XCTAssertFalse(view.canConfirm)
        button.performClick(nil)
        XCTAssertEqual(requests, 1)
        XCTAssertEqual(view.selectedRect, selected)
        view.setTextRecognitionState(isRecognizing: false, message: L("未识别到文字"))
        XCTAssertTrue(button.isEnabled)
        XCTAssertTrue(view.canConfirm)
        XCTAssertEqual(view.selectedRect, selected)
        XCTAssertEqual(view.selectedImage()?.width, input.width)
        button.performClick(nil)
        XCTAssertEqual(requests, 2)
    }
}
