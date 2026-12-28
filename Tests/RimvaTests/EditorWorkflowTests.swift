import AppKit
import Carbon
import QuartzCore
import ScreenCaptureKit
import XCTest
import RimvaCore
@testable import Rimva

final class EditorWorkflowTests: XCTestCase {
    private var originalStyle: BackgroundStyle?
    private var originalSaveFolder: URL?
    private var saveFolderFixture: URL?
    private var historyFixtures: [(URL, CaptureHistory)] = []

    @MainActor override func setUp() async throws {
        // Command-line XCTest has no application host, but Preferences uses AppKit's NSApp.
        _ = NSApplication.shared
        originalStyle = Preferences.shared.defaultStyle
        originalSaveFolder = Preferences.shared.saveFolder
        let folder = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().appendingPathComponent(".tmp/workflow-saved-\(UUID().uuidString)")
        saveFolderFixture = folder
        Preferences.shared.saveFolder = folder
    }

    @MainActor override func tearDown() async throws {
        for (url, history) in historyFixtures {
            await history.flush()
            if FileManager.default.fileExists(atPath: url.path) { try FileManager.default.removeItem(at: url) }
        }
        historyFixtures.removeAll()
        if let folder = saveFolderFixture, FileManager.default.fileExists(atPath: folder.path) {
            try FileManager.default.removeItem(at: folder)
        }
        if let originalSaveFolder { Preferences.shared.saveFolder = originalSaveFolder }
        if let originalStyle { Preferences.shared.defaultStyle = originalStyle }
    }

    @MainActor private func makeHistory() -> CaptureHistory {
        let url = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().appendingPathComponent(".tmp/workflow-history-\(UUID().uuidString)")
        let history = CaptureHistory(directory: url)
        historyFixtures.append((url, history))
        return history
    }

    private func image(width: Int = 640, height: Int = 480) throws -> CGImage {
        let context = try XCTUnwrap(CGContext(data: nil, width: width, height: height, bitsPerComponent: 8,
                                            bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                                            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        context.setFillColor(NSColor.red.cgColor)
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        return try XCTUnwrap(context.makeImage())
    }

    @MainActor func testCanvasOnlyRedrawsWhenItsContentOrViewportChanges() throws {
        let session = EditorSession()
        session.load(try image())
        let canvas = EditorCanvas(session: session)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 400, height: 300),
                              styleMask: .borderless, backing: .buffered, defer: false)
        window.contentView = canvas
        defer { window.contentView = nil }
        canvas.wantsLayer = true
        let layer = try XCTUnwrap(canvas.layer)
        canvas.updateDisplay()
        canvas.display()

        session.saving = UUID()
        session.toast = "Saving"
        session.copyingImage = .editor
        canvas.updateDisplay()
        XCTAssertFalse(layer.needsDisplay())

        session.zoom = 1
        canvas.updateDisplay()
        XCTAssertTrue(layer.needsDisplay())
        canvas.displayIfNeeded()
        session.selectTool(.crop)
        canvas.updateDisplay()
        XCTAssertTrue(layer.needsDisplay())
        canvas.displayIfNeeded()
        session.pendingCrop = CGRect(x: 10, y: 12, width: 120, height: 80)
        canvas.updateDisplay()
        XCTAssertTrue(layer.needsDisplay())
        canvas.displayIfNeeded()
        session.state.annotations = [Annotation(kind: .line, start: .zero, end: CGPoint(x: 22, y: 34))]
        canvas.updateDisplay()
        XCTAssertTrue(layer.needsDisplay())
    }

    @MainActor func testQuickCaptureSavesWithoutLeavingUnsavedDocument() async throws {
        let preferences = Preferences.shared
        let originalCopy = preferences.automaticCopy
        let originalSave = preferences.automaticSave
        let originalOpen = preferences.opensEditorAfterCapture
        let originalFolder = preferences.saveFolder
        let originalURL = preferences.lastSavedURL
        let folder = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent(".tmp/capture-test-\(UUID().uuidString)")
        defer {
            preferences.automaticCopy = originalCopy
            preferences.automaticSave = originalSave
            preferences.opensEditorAfterCapture = originalOpen
            preferences.saveFolder = originalFolder
            preferences.lastSavedURL = originalURL
            try? FileManager.default.removeItem(at: folder)
        }
        preferences.automaticCopy = false
        preferences.automaticSave = true
        preferences.opensEditorAfterCapture = false
        preferences.saveFolder = folder
        let controller = AppController(hotKey: HotKey(registersShortcuts: false), history: makeHistory())
        controller.showEditor()
        let window = try XCTUnwrap(NSApp.windows.first { $0.title == "Rimva" && $0.isVisible })
        defer { window.close() }
        for width in [640, 800] {
            let captured = try image(width: width)
            controller.finishCapture(captured)
            await controller.waitForPendingWork()
            let saved = try XCTUnwrap(preferences.lastSavedURL)
            XCTAssertNotNil(try ImageExporter.read(saved))
            XCTAssertNil(controller.session.image)
            XCTAssertFalse(controller.session.hasUnsavedChanges)
            XCTAssertFalse(window.isVisible)
            controller.showEditor()
            for _ in 0..<100 {
                if controller.session.image != nil { break }
                try await Task.sleep(for: .milliseconds(10))
            }
            XCTAssertEqual(controller.session.image?.width, width)
            XCTAssertEqual(controller.session.image?.height, captured.height,
                           "Reopening must restore the original dimensions before padding and rounding")
            controller.session.releaseImage()
            window.orderOut(nil)
        }
        controller.showCaptureLauncher()
        XCTAssertEqual(try sendLauncherShortcut(UInt32(kVK_ANSI_6)), noErr)
        XCTAssertNil(controller.session.image, "Settings must open without reopening the last capture")
        let settings = try XCTUnwrap(NSApp.windows.first { $0.title == L("Rimva 设置") && $0.isVisible })
        settings.close()
        controller.finishCapture(try image(), action: .edit)
        await controller.waitForPendingWork()
        XCTAssertNotNil(controller.session.image)
        XCTAssertTrue(window.isVisible)
        controller.session.state.crop = CGRect(x: 10, y: 10, width: 100, height: 80)
        controller.showEditor()
        XCTAssertEqual(controller.session.state.crop, CGRect(x: 10, y: 10, width: 100, height: 80),
                       "Opening an existing editor must keep the current edits")
    }

    @MainActor func testCaptureCompletionKeepsEditsMadeAfterCaptureStarted() async throws {
        let preferences = Preferences.shared
        let copy = preferences.automaticCopy, save = preferences.automaticSave
        defer { preferences.automaticCopy = copy; preferences.automaticSave = save }
        preferences.automaticCopy = false; preferences.automaticSave = false
        let history = makeHistory()
        let controller = AppController(hotKey: HotKey(registersShortcuts: false), history: history)
        let original = try image(width: 120, height: 80)
        controller.session.load(original)
        let startedAt = controller.session.revision
        controller.session.checkpoint()
        controller.session.state.crop = CGRect(x: 4, y: 4, width: 50, height: 50)
        let edited = controller.session.state
        controller.finishCapture(try image(width: 400), action: .edit, expectedRevision: startedAt)
        await controller.waitForPendingWork()
        await history.flush()
        XCTAssertTrue(controller.session.image === original)
        XCTAssertEqual(controller.session.state, edited)
        XCTAssertTrue(controller.session.canUndo)
        let entry = try XCTUnwrap(history.entries.first)
        let archived = try await history.image(for: entry)
        XCTAssertEqual(archived.width, 400, "The new capture must remain available without replacing the edited document")
        XCTAssertTrue(NSApp.windows.contains { $0.isVisible && $0.title == L("已加入截图记录") })
        controller.session.releaseImage()
    }

    @MainActor func testCaptureExportUsesFrozenStyleAndKeepsNewDocument() async throws {
        let preferences = Preferences.shared
        let copy = preferences.automaticCopy, save = preferences.automaticSave
        let open = preferences.opensEditorAfterCapture, lastURL = preferences.lastSavedURL
        defer {
            preferences.automaticCopy = copy; preferences.automaticSave = save
            preferences.opensEditorAfterCapture = open; preferences.lastSavedURL = lastURL
        }
        preferences.automaticCopy = false; preferences.automaticSave = true
        preferences.opensEditorAfterCapture = false
        var style = preferences.defaultStyle
        style.enabled = false; style.rounded = false
        preferences.defaultStyle = style
        let controller = AppController(hotKey: HotKey(registersShortcuts: false), history: makeHistory())
        controller.finishCapture(try image(width: 400, height: 100))
        // A new document arrives before the asynchronous export finishes.
        let newer = try image(width: 80, height: 60)
        controller.session.load(newer)
        controller.session.style.enabled = true
        controller.session.style.padding = 100
        await controller.waitForPendingWork()
        let saved = try ImageExporter.read(XCTUnwrap(preferences.lastSavedURL))
        XCTAssertEqual(saved.width, 400)
        XCTAssertEqual(saved.height, 100)
        XCTAssertTrue(controller.session.image === newer)
        XCTAssertTrue(controller.session.hasUnsavedChanges)
        controller.session.releaseImage()
    }

    @MainActor func testQueuedSavesKeepNewestSnapshotOnDisk() async throws {
        let controller = AppController(hotKey: HotKey(registersShortcuts: false), history: makeHistory())
        let folder = try XCTUnwrap(saveFolderFixture)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let url = folder.appendingPathComponent("queued.png")
        let lastURL = Preferences.shared.lastSavedURL
        defer { Preferences.shared.lastSavedURL = lastURL }
        controller.session.load(try image(width: 160, height: 100))
        controller.session.style.enabled = false
        controller.session.style.rounded = false
        controller.session.markSaved(to: url)
        controller.session.state.crop = CGRect(x: 0, y: 0, width: 100, height: 80)
        controller.saveImage()
        controller.session.state.crop = CGRect(x: 0, y: 0, width: 60, height: 40)
        controller.saveImage()
        await controller.waitForPendingWork()
        let output = try ImageExporter.read(url)
        XCTAssertEqual(output.width, 60)
        XCTAssertEqual(output.height, 40)
        XCTAssertFalse(controller.session.hasUnsavedChanges)
        controller.session.state.crop = CGRect(x: 0, y: 0, width: 50, height: 30)
        controller.saveImage()
        controller.session.state.crop = CGRect(x: 0, y: 0, width: 20, height: 10)
        await controller.waitForPendingWork()
        XCTAssertEqual(try ImageExporter.read(url).width, 50)
        XCTAssertTrue(controller.session.hasUnsavedChanges, "Edits made after the save request must remain unsaved")
        controller.session.releaseImage()
    }

    @MainActor func testUndoDuringSaveTracksTheVersionThatReachedDisk() async throws {
        let controller = AppController(hotKey: HotKey(registersShortcuts: false), history: makeHistory())
        let session = controller.session
        let previous = Preferences.shared.lastSavedURL
        defer { Preferences.shared.lastSavedURL = previous }
        let folder = try XCTUnwrap(saveFolderFixture)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let url = folder.appendingPathComponent("undo.png")
        let original = try image(width: 200, height: 120)
        session.load(original)
        session.style.enabled = false
        session.markSaved(to: url)
        session.checkpoint()
        session.state.crop = CGRect(x: 5, y: 5, width: 90, height: 50)
        let submitted = session.output
        controller.saveImage()
        session.undo()
        await controller.waitForPendingWork()
        XCTAssertEqual(try ImageExporter.read(url).width, 90)
        XCTAssertTrue(session.hasUnsavedChanges)
        session.markCopied(from: submitted)
        XCTAssertTrue(session.clipboardIsStale)
        session.redo()
        session.refreshClipboardStatus()
        XCTAssertFalse(session.hasUnsavedChanges)
        XCTAssertFalse(session.clipboardIsStale)
        session.load(original)
        XCTAssertFalse(session.markSaved(to: url, from: submitted))
        XCTAssertNil(session.savedURL, "Reusing the same pixels does not reuse the document")
    }

    @MainActor func testShowingEditorDoesNotCancelPendingFileOpen() async throws {
        let controller = AppController(hotKey: HotKey(registersShortcuts: false), history: makeHistory())
        let folder = try XCTUnwrap(saveFolderFixture)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let url = folder.appendingPathComponent("open.png")
        try ImageExporter.save(image(width: 317, height: 165), to: url)
        controller.importImage(url)
        controller.showEditor()
        defer { NSApp.windows.first { $0.title == "Rimva" && $0.isVisible }?.close() }
        await controller.waitForPendingWork()
        XCTAssertEqual(controller.session.image?.width, 317)
    }

    @MainActor func testLoginLaunchDetectionKeepsManualLaunchDistinct() {
        XCTAssertFalse(AppController.isLoginLaunch(nil))
        let event = NSAppleEventDescriptor(eventClass: kCoreEventClass, eventID: kAEOpenApplication,
                                          targetDescriptor: nil, returnID: AEReturnID(kAutoGenerateReturnID),
                                          transactionID: AETransactionID(kAnyTransactionID))
        XCTAssertFalse(AppController.isLoginLaunch(event))
        event.setParam(NSAppleEventDescriptor(enumCode: keyAELaunchedAsLogInItem), forKeyword: keyAEPropData)
        XCTAssertTrue(AppController.isLoginLaunch(event))
    }

    @MainActor func testHistoryOpensInTheSameEditorAndCopyKeepsTheCurrentDocument() async throws {
        let history = makeHistory()
        let first = history.record(try image(width: 120, height: 80))
        let second = history.record(try image(width: 240, height: 160))
        await history.flush()
        let controller = AppController(hotKey: HotKey(registersShortcuts: false), history: history)
        controller.showEditor()
        let editor = try XCTUnwrap(NSApp.windows.first { $0.title == "Rimva" && $0.isVisible })
        defer { editor.close() }
        controller.session.historyShown = true
        controller.openCapture(first)
        for _ in 0..<100 {
            if controller.session.captureID == first.id { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertEqual(controller.session.captureID, first.id)
        XCTAssertEqual(controller.session.image?.width, 120)
        XCTAssertFalse(controller.session.historyShown)
        XCTAssertFalse(controller.session.hasEdits)

        let board = NSPasteboard.general
        let saved: [NSPasteboardItem] = board.pasteboardItems?.map { item in
            let copy = NSPasteboardItem()
            for type in item.types {
                if let data = item.data(forType: type) { copy.setData(data, forType: type) }
            }
            return copy
        } ?? []
        defer { board.clearContents(); if !saved.isEmpty { board.writeObjects(saved) } }
        board.clearContents()
        controller.session.historyShown = true
        controller.copyCapture(second)
        for _ in 0..<100 {
            if board.data(forType: .png) != nil { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        let data = try XCTUnwrap(board.data(forType: .png))
        XCTAssertEqual(NSBitmapImageRep(data: data)?.pixelsWide, 240)
        XCTAssertEqual(controller.session.captureID, first.id)
        XCTAssertTrue(controller.session.historyShown)
        controller.copyCapture(second)
        controller.copyImage()
        await controller.waitForPendingWork()
        let newerCopy = try XCTUnwrap(board.data(forType: .png))
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertEqual(board.data(forType: .png), newerCopy, "A pending history copy must not replace a newer editor copy")
        controller.openCapture(second)
        for _ in 0..<100 {
            if controller.session.captureID == second.id { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertEqual(controller.session.captureID, second.id)
        XCTAssertEqual(controller.session.image?.width, 240)
        XCTAssertEqual(NSApp.windows.filter { $0.title == "Rimva" && $0.isVisible }.count, 1)
        XCTAssertTrue(NSApp.windows.first { $0.title == "Rimva" && $0.isVisible } === editor)
        controller.setHistoryShown(true)
        controller.openCapture(first)
        controller.setHistoryShown(false)
        controller.setHistoryShown(true)
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertEqual(controller.session.captureID, second.id, "Leaving history cancels a pending image even if history is reopened")
        controller.session.state.crop = CGRect(x: 0, y: 0, width: 30, height: 30)
        XCTAssertTrue(controller.session.hasEdits)
        controller.session.historyShown = true
        controller.openCapture(second)
        XCTAssertEqual(controller.session.state.crop?.width, 30, "Opening the current history item keeps its edits")
    }

    @MainActor func testAutomaticCopyKeepsFeedbackVisibleAfterQuickCaptureReleasesTheImage() async throws {
        let preferences = Preferences.shared
        let originalCopy = preferences.automaticCopy
        let originalSave = preferences.automaticSave
        let originalOpen = preferences.opensEditorAfterCapture
        let originalURL = preferences.lastSavedURL
        let pasteboard = NSPasteboard.general
        let items: [NSPasteboardItem] = pasteboard.pasteboardItems?.map { item in
            let saved = NSPasteboardItem()
            for type in item.types {
                if let data = item.data(forType: type) { saved.setData(data, forType: type) }
            }
            return saved
        } ?? []
        defer {
            preferences.automaticCopy = originalCopy
            preferences.automaticSave = originalSave
            preferences.opensEditorAfterCapture = originalOpen
            preferences.lastSavedURL = originalURL
            pasteboard.clearContents()
            if !items.isEmpty { pasteboard.writeObjects(items) }
        }
        preferences.automaticCopy = true
        preferences.automaticSave = true
        preferences.opensEditorAfterCapture = false
        let controller = AppController(hotKey: HotKey(registersShortcuts: false), history: makeHistory())
        let captured = try image(width: 411, height: 291)
        controller.finishCapture(captured)
        await controller.waitForPendingWork()
        XCTAssertNil(controller.session.image)
        XCTAssertNotNil(pasteboard.data(forType: .png))
        let saved = try XCTUnwrap(preferences.lastSavedURL)
        XCTAssertEqual(pasteboard.string(forType: ClipboardImage.fileURLType), saved.absoluteString)
        XCTAssertEqual(try Data(contentsOf: saved), pasteboard.data(forType: .png),
                       "Automatic copy and save must use the same rendered PNG")
        let feedback = try XCTUnwrap(NSApp.windows.first { $0.title == L("已复制") && $0.isVisible })
        XCTAssertFalse(feedback.ignoresMouseEvents, "The Edit action must accept clicks")
        XCTAssertFalse(feedback.isKeyWindow)
        pasteboard.clearContents()
        pasteboard.setString("New clipboard content", forType: .string)
        controller.showEditor()
        defer { NSApp.windows.first { $0.title == "Rimva" && $0.isVisible }?.close() }
        for _ in 0..<100 {
            if controller.session.image != nil { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertEqual(controller.session.image?.width, captured.width, "Reopening must not depend on the clipboard")
        XCTAssertEqual(controller.session.image?.height, captured.height)
        XCTAssertFalse(feedback.isVisible)
    }

    @MainActor func testCompressedCopyKeepsOriginalForSavingAndHistory() async throws {
        let prefs = Preferences.shared
        let previous = (prefs.automaticCopy, prefs.automaticSave, prefs.compressAutomaticCopy,
                        prefs.copyQuality, prefs.opensEditorAfterCapture, prefs.lastSavedURL)
        let board = NSPasteboard.general
        let items = (board.pasteboardItems ?? []).map { item in
            let copy = NSPasteboardItem()
            for type in item.types {
                if let data = item.data(forType: type) { copy.setData(data, forType: type) }
            }
            return copy
        }
        defer {
            (prefs.automaticCopy, prefs.automaticSave, prefs.compressAutomaticCopy,
             prefs.copyQuality, prefs.opensEditorAfterCapture, prefs.lastSavedURL) = previous
            board.clearContents()
            if !items.isEmpty { board.writeObjects(items) }
        }
        prefs.automaticCopy = true
        prefs.automaticSave = true
        prefs.compressAutomaticCopy = true
        prefs.copyQuality = .small
        prefs.opensEditorAfterCapture = false
        prefs.defaultStyle = BackgroundStyle(enabled: false, rounded: false)
        let history = makeHistory()
        let controller = AppController(hotKey: HotKey(registersShortcuts: false), history: history)
        let source = try image(width: 2560, height: 1440)
        controller.finishCapture(source)
        await controller.waitForPendingWork()
        let savedURL = try XCTUnwrap(prefs.lastSavedURL)
        let saved = try ImageExporter.read(savedURL)
        XCTAssertEqual(saved.width, 2560)
        XCTAssertEqual(board.string(forType: ClipboardImage.fileURLType), savedURL.absoluteString)
        let entry = try XCTUnwrap(history.entries.first)
        let original = try await history.image(for: entry)
        XCTAssertEqual(original.width, 2560)
        let copy = try ImageExporter.read(data: XCTUnwrap(board.data(forType: .png)))
        XCTAssertEqual(copy.width, 1280)
        XCTAssertEqual(copy.height, 720)

        controller.finishCapture(source, action: .original)
        await controller.waitForPendingWork()
        XCTAssertEqual(try ImageExporter.read(data: XCTUnwrap(board.data(forType: .png))).width, 2560)
        XCTAssertTrue(prefs.compressAutomaticCopy)

        prefs.automaticCopy = false
        prefs.automaticSave = false
        prefs.compressAutomaticCopy = false
        prefs.copyQuality = .balanced
        controller.finishCapture(source, action: .compressed)
        await controller.waitForPendingWork()
        XCTAssertEqual(try ImageExporter.read(data: XCTUnwrap(board.data(forType: .png))).width, 1920)
        XCTAssertFalse(prefs.automaticCopy)
        XCTAssertFalse(prefs.compressAutomaticCopy)
        controller.copyCapture(entry, compressed: true)
        await controller.waitForPendingWork()
        XCTAssertEqual(try ImageExporter.read(data: XCTUnwrap(board.data(forType: .png))).width, 1920)
        XCTAssertEqual(board.string(forType: ClipboardImage.fileURLType), entry.fileURL.absoluteString)
        controller.session.load(source)
        controller.session.style = prefs.defaultStyle
        controller.copyImage()
        await controller.waitForPendingWork()
        XCTAssertEqual(try ImageExporter.read(data: XCTUnwrap(board.data(forType: .png))).width, 2560)
        XCTAssertNil(board.string(forType: ClipboardImage.fileURLType))
        controller.session.markSaved(to: savedURL)
        controller.copyImage(compressed: true)
        await controller.waitForPendingWork()
        XCTAssertEqual(board.string(forType: ClipboardImage.fileURLType), savedURL.absoluteString)
        controller.session.state.crop = CGRect(x: 12, y: 20, width: 630, height: 520)
        controller.copyImage()
        await controller.waitForPendingWork()
        XCTAssertNil(board.string(forType: ClipboardImage.fileURLType), "Edited pixels no longer match the saved file")
        controller.copyImage(compressed: true)
        try ImageExporter.copy(text: "New copy")
        await controller.waitForPendingWork()
        XCTAssertEqual(board.string(forType: .string), "New copy")
    }

    @MainActor func testArchivedQuickCaptureReleasesPixelsAndReopensAtTheSameWindowSize() async throws {
        let preferences = Preferences.shared
        let originalCopy = preferences.automaticCopy
        let originalSave = preferences.automaticSave
        let originalOpen = preferences.opensEditorAfterCapture
        let originalURL = preferences.lastSavedURL
        defer {
            preferences.automaticCopy = originalCopy
            preferences.automaticSave = originalSave
            preferences.opensEditorAfterCapture = originalOpen
            preferences.lastSavedURL = originalURL
        }
        preferences.automaticCopy = false
        preferences.automaticSave = true
        preferences.opensEditorAfterCapture = false
        let history = makeHistory()
        let controller = AppController(hotKey: HotKey(registersShortcuts: false), history: history)
        weak var retainedOriginal: CGImage?
        var original: CGImage? = try image(width: 1800, height: 1200)
        retainedOriginal = original
        controller.finishCapture(try XCTUnwrap(original))
        await controller.waitForPendingWork()
        original = nil
        await history.flush()
        for _ in 0..<100 {
            if retainedOriginal == nil { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertNil(retainedOriginal, "An archived quick capture and its feedback must release the original pixels")
        controller.showEditor()
        for _ in 0..<100 {
            if controller.session.image != nil { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertEqual(controller.session.image?.width, 1800)
        XCTAssertEqual(controller.session.image?.height, 1200)
        let editor = try XCTUnwrap(NSApp.windows.first { $0.title == "Rimva" && $0.isVisible })
        editor.setContentSize(CGSize(width: 900, height: 560))
        let frame = editor.frame
        editor.close()
        XCTAssertNil(editor.contentView, "Closing must release the SwiftUI tree and its previews")
        XCTAssertNil(controller.session.image)
        let closedFrame = editor.frame
        controller.showEditor()
        XCTAssertEqual(editor.frame, frame, "Frame immediately after closing: \(closedFrame)")
        XCTAssertNotNil(editor.contentView)
        // Closing while disk restoration is pending must cancel it too.
        editor.close()
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertNil(controller.session.image)
        XCTAssertNil(editor.contentView)
    }

    @MainActor func testCaptureLauncherPreservesKeyWindowAndDispatchesScopedShortcuts() async throws {
        let window = NSWindow(contentRect: NSRect(x: 100, y: 100, width: 200, height: 100),
                              styleMask: .titled, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.makeKeyAndOrderFront(nil)
        let originalKey = NSApp.keyWindow
        let launcher = CaptureLauncher()
        defer { launcher.close(); window.close() }
        let bindings: [(UInt32, String)] = [
            (18, "region"), (19, "scrolling"), (20, "window"), (21, "fullScreen"), (23, "editor"),
            (83, "region"), (84, "scrolling"), (85, "window"), (86, "fullScreen"), (87, "editor"),
            (36, "region"), (76, "region"), (22, "settings"), (88, "settings")
        ]
        for (key, expected) in bindings {
            let selected = expectation(description: "Launcher key \(key)")
            var actions: [String] = []
            try launcher.show(on: NSScreen.main, openSettings: { actions.append("settings"); selected.fulfill() },
                              openEditor: { actions.append("editor"); selected.fulfill() }) { mode in
                actions.append(String(describing: mode))
                selected.fulfill()
            }
            XCTAssertTrue(launcher.isVisible)
            XCTAssertTrue(NSApp.keyWindow === originalKey, "Showing the launcher must leave keyboard focus alone")
            XCTAssertEqual(try sendLauncherShortcut(key), noErr)
            await fulfillment(of: [selected], timeout: 1)
            XCTAssertEqual(actions, [expected])
            XCTAssertFalse(launcher.isVisible)
            // A released launcher must not respond to queued hotkeys from its previous session.
            _ = try sendLauncherShortcut(key)
            XCTAssertEqual(actions, [expected])
        }
        try launcher.show(on: NSScreen.main, openSettings: {}, openEditor: { XCTFail("Escape must not open the editor") }) { _ in
            XCTFail("Escape must not choose a mode")
        }
        XCTAssertEqual(try sendLauncherShortcut(53), noErr)
        XCTAssertFalse(launcher.isVisible)
    }

    @MainActor func testCaptureLauncherRegistrationFailureReleasesPartialShortcuts() throws {
        var conflict: EventHotKeyRef?
        let id = EventHotKeyID(signature: 0x54455354, id: 1)
        XCTAssertEqual(RegisterEventHotKey(19, 0, id, GetEventDispatcherTarget(),
                                           OptionBits(kEventHotKeyExclusive), &conflict), noErr)
        let conflictingKey = try XCTUnwrap(conflict)
        defer { UnregisterEventHotKey(conflictingKey) }
        let launcher = CaptureLauncher()
        defer { launcher.close() }
        XCTAssertThrowsError(try launcher.show(on: NSScreen.main, openSettings: {}, openEditor: {}) { _ in })
        XCTAssertFalse(launcher.isVisible)
        // Key 1 registered before the conflict on key 2; failure must release it too.
        var released: EventHotKeyRef?
        XCTAssertEqual(RegisterEventHotKey(18, 0, id, GetEventDispatcherTarget(),
                                           OptionBits(kEventHotKeyExclusive), &released), noErr)
        if let released { UnregisterEventHotKey(released) }
    }

    @MainActor func testCaptureLauncherKeepsTransientPopoverOpenUntilCaptureChoice() async throws {
        let window = NSWindow(contentRect: NSRect(x: 100, y: 100, width: 300, height: 160),
                              styleMask: .titled, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.makeKeyAndOrderFront(nil)
        let anchor = try XCTUnwrap(window.contentView)
        let popover = NSPopover()
        popover.behavior = .transient
        popover.animates = false
        let content = NSViewController()
        content.view = NSView(frame: NSRect(x: 0, y: 0, width: 180, height: 80))
        popover.contentViewController = content
        popover.show(relativeTo: anchor.bounds, of: anchor, preferredEdge: .maxY)
        let launcher = CaptureLauncher()
        defer { launcher.close(); popover.close(); window.close() }
        XCTAssertTrue(popover.isShown)
        let selected = expectation(description: "Popover remains available to capture")
        try launcher.show(on: NSScreen.main, openSettings: {}, openEditor: {}) { _ in
            XCTAssertTrue(popover.isShown, "The capture must start before transient content is dismissed")
            selected.fulfill()
        }
        XCTAssertTrue(popover.isShown)
        XCTAssertEqual(try sendLauncherShortcut(18), noErr)
        await fulfillment(of: [selected], timeout: 1)
        XCTAssertTrue(popover.isShown)
    }

    @MainActor func testCaptureLauncherReleasesShortcutsWhenWorkspaceChanges() throws {
        let launcher = CaptureLauncher()
        defer { launcher.close() }
        let workspace = NSWorkspace.shared.notificationCenter
        let otherApplication = try XCTUnwrap(NSWorkspace.shared.runningApplications.first {
            $0.processIdentifier != ProcessInfo.processInfo.processIdentifier
        })
        for application in [NSRunningApplication.current, otherApplication] {
            try launcher.show(on: NSScreen.main, openSettings: {}, openEditor: {}) { _ in }
            XCTAssertTrue(launcher.isVisible)
            workspace.post(name: NSWorkspace.didActivateApplicationNotification, object: nil,
                           userInfo: [NSWorkspace.applicationUserInfoKey: application])
            XCTAssertFalse(launcher.isVisible)
        }
        try launcher.show(on: NSScreen.main, openSettings: {}, openEditor: {}) { _ in }
        workspace.post(name: NSWorkspace.activeSpaceDidChangeNotification, object: nil)
        XCTAssertFalse(launcher.isVisible)
        try launcher.show(on: NSScreen.main, openSettings: {}, openEditor: {}) { _ in }
        launcher.close()
        launcher.close()
        try launcher.show(on: NSScreen.main, openSettings: {}, openEditor: {}) { _ in }
        XCTAssertTrue(launcher.isVisible)
    }

    @MainActor func testCaptureLauncherReleasesShortcutsBeforeAnotherWindowTakesKeys() throws {
        let launcher = CaptureLauncher()
        let window = NSWindow(contentRect: NSRect(x: 100, y: 100, width: 200, height: 100),
                              styleMask: .titled, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { launcher.close(); window.close() }
        try launcher.show(on: NSScreen.main, openSettings: {}, openEditor: {}) { _ in }
        // XCTest has no foreground application host; deliver AppKit's window transition directly.
        NotificationCenter.default.post(name: NSWindow.didBecomeKeyNotification, object: window)
        XCTAssertFalse(launcher.isVisible, "Editor and file dialogs must receive their normal keys")
        try launcher.show(on: NSScreen.main, openSettings: {}, openEditor: {}) { _ in }
        XCTAssertTrue(launcher.isVisible, "Released shortcuts must be available for the next launcher")
    }

    @MainActor private func sendLauncherShortcut(_ key: UInt32) throws -> OSStatus {
        var created: EventRef?
        XCTAssertEqual(CreateEvent(nil, OSType(kEventClassKeyboard), UInt32(kEventHotKeyPressed),
                                   GetCurrentEventTime(), 0, &created), noErr)
        let event = try XCTUnwrap(created)
        defer { ReleaseEvent(event) }
        var id = EventHotKeyID(signature: 0x52494D4C, id: key)
        XCTAssertEqual(SetEventParameter(event, EventParamName(kEventParamDirectObject), EventParamType(typeEventHotKeyID),
                                         MemoryLayout<EventHotKeyID>.size, &id), noErr)
        return SendEventToEventTarget(event, GetEventDispatcherTarget())
    }

    @MainActor func testToolShortcutsWorkBeforeCanvasFocusAndKeepCommandKeys() async throws {
        let session = EditorSession()
        session.load(try image())
        let window = EditorWindow(contentRect: CGRect(x: 0, y: 0, width: 1008, height: 650), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.session = session
        let container = NSView(frame: window.contentLayoutRect)
        window.contentView = container
        let canvas = EditorCanvas(session: session)
        container.addSubview(canvas)
        XCTAssertTrue(window.makeFirstResponder(nil))
        func press(_ key: String, modifiers: NSEvent.ModifierFlags = []) throws {
            let event = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: modifiers, timestamp: 0,
                                                     windowNumber: window.windowNumber, context: nil, characters: key,
                                                     charactersIgnoringModifiers: key, isARepeat: false, keyCode: 0))
            window.sendEvent(event)
        }
        for (key, tool) in [("a", EditorTool.arrow), ("r", .rectangle), ("t", .text), ("n", .number), ("m", .redact), ("c", .crop), ("v", .select)] {
            try press(key)
            XCTAssertEqual(session.tool, tool)
            if tool == .crop { XCTAssertNotNil(session.pendingCrop) }
        }
        XCTAssertNil(session.pendingCrop)
        XCTAssertTrue(window.makeFirstResponder(canvas))
        try press("b")
        XCTAssertTrue(session.backgroundShown)
        try press("b")
        XCTAssertFalse(session.backgroundShown)
        for modifiers: NSEvent.ModifierFlags in [.command, .option, .control] {
            try press("t", modifiers: modifiers)
            XCTAssertEqual(session.tool, .select)
        }
        try press("R", modifiers: .capsLock)
        XCTAssertEqual(session.tool, .rectangle)
    }

    @MainActor func testKeyboardCropNudgingAndZoomWorkBeforeCanvasFocus() throws {
        let session = EditorSession()
        session.load(try image())
        let window = EditorWindow(contentRect: CGRect(x: 0, y: 0, width: 800, height: 520),
                                  styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.session = session
        defer { window.close() }
        func press(_ code: Int, _ modifiers: NSEvent.ModifierFlags = [], repeating: Bool = false) throws {
            let event = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: modifiers,
                                                     timestamp: 0, windowNumber: window.windowNumber, context: nil,
                                                     characters: "", charactersIgnoringModifiers: "", isARepeat: repeating,
                                                     keyCode: UInt16(code)))
            window.sendEvent(event)
        }
        session.selectTool(.crop)
        session.pendingCrop = CGRect(x: 5, y: 3, width: 240, height: 160)
        try press(kVK_UpArrow, .option)
        try press(kVK_RightArrow)
        try press(kVK_Return)
        XCTAssertEqual(session.tool, .select)
        XCTAssertEqual(session.state.crop, CGRect(x: 6, y: 0, width: 240, height: 160))
        session.undo()
        XCTAssertNil(session.state.crop)
        let mark = Annotation(kind: .redact, start: CGPoint(x: 1, y: 40), end: CGPoint(x: 15, y: 60))
        session.state.annotations = [mark]
        session.selectedID = mark.id
        try press(kVK_RightArrow, .option)
        try press(kVK_RightArrow, .option, repeating: true)
        XCTAssertEqual(session.selected?.start.x, 21)
        session.undo()
        XCTAssertEqual(session.state.annotations, [mark])
        try press(kVK_ANSI_1, .command)
        try press(kVK_ANSI_Equal, .command)
        XCTAssertEqual(session.zoom, 1.25)
        try press(kVK_ANSI_Minus, .command)
        XCTAssertEqual(session.zoom, 1)
        session.pan = CGPoint(x: 15, y: 20)
        try press(kVK_ANSI_0, .command)
        XCTAssertNil(session.zoom)
        XCTAssertEqual(session.pan, .zero)
        session.selectTool(.crop)
        try press(kVK_Escape)
        XCTAssertNil(session.pendingCrop)
        XCTAssertEqual(session.tool, .select)
    }

    @MainActor func testGestureZoomKeepsThePixelUnderThePointerAcrossCoalescedEvents() {
        let session = EditorSession()
        let canvas = EditorCanvas(session: session)
        canvas.frame = CGRect(x: 0, y: 0, width: 800, height: 600)
        let backing = canvas.convertToBacking(CGSize(width: 1, height: 1)).width
        session.zoom = backing
        canvas.zoom(by: 2, around: CGPoint(x: 500, y: 258))
        XCTAssertEqual(session.pan, CGPoint(x: -50, y: 25))
        canvas.zoom(by: 0.5, around: CGPoint(x: 500, y: 258))
        XCTAssertEqual(session.pan, .zero)
    }

    @MainActor func testStyleShortcutsAdjustClampAndUndoBeforeCanvasFocus() throws {
        let session = EditorSession()
        session.load(try image())
        session.style = BackgroundStyle(padding: 20, radius: 10)
        let window = EditorWindow(contentRect: CGRect(x: 0, y: 0, width: 1008, height: 650), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.session = session
        defer { window.close() }
        XCTAssertTrue(window.makeFirstResponder(nil))
        func press(_ code: Int, modifiers: NSEvent.ModifierFlags = .shift, repeating: Bool = false) throws {
            let event = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: modifiers, timestamp: 0,
                                                     windowNumber: window.windowNumber, context: nil, characters: "",
                                                     charactersIgnoringModifiers: "", isARepeat: repeating, keyCode: UInt16(code)))
            window.sendEvent(event)
        }
        try press(kVK_UpArrow)
        XCTAssertEqual(session.style.padding, 32)
        XCTAssertEqual(Preferences.shared.defaultStyle.padding, 32)
        session.undo()
        XCTAssertEqual(session.style.padding, 20)
        session.redo()
        XCTAssertEqual(session.style.padding, 32)
        try press(kVK_DownArrow)
        XCTAssertEqual(session.style.padding, 0)
        for code in [kVK_ANSI_Equal, kVK_ANSI_KeypadPlus] {
            try press(code)
            XCTAssertEqual(session.style.radius, 11)
            try press(kVK_ANSI_Minus)
            XCTAssertEqual(session.style.radius, 10)
        }
        try press(kVK_ANSI_KeypadMinus)
        XCTAssertEqual(session.style.radius, 9)
        try press(kVK_UpArrow, repeating: true)
        XCTAssertEqual(session.style.padding, 32)
        let changed = session.style
        for modifiers: NSEvent.ModifierFlags in [[], [.shift, .command], [.shift, .control], [.shift, .option]] {
            for code in [kVK_UpArrow, kVK_DownArrow, kVK_ANSI_Equal, kVK_ANSI_Minus] {
                try press(code, modifiers: modifiers)
                XCTAssertEqual(session.style, changed)
            }
        }

        session.style.padding = 160; session.style.radius = 40
        session.load(try image())
        try press(kVK_UpArrow); try press(kVK_ANSI_Equal)
        XCTAssertEqual(session.style.padding, 160)
        XCTAssertEqual(session.style.radius, 40)
        XCTAssertFalse(session.canUndo)
        session.style.padding = 0; session.style.radius = 0
        try press(kVK_DownArrow); try press(kVK_ANSI_Minus)
        XCTAssertEqual(session.style.padding, 0)
        XCTAssertEqual(session.style.radius, 0)
        XCTAssertFalse(session.canUndo)

        session.style.enabled = false; session.style.rounded = false
        try press(kVK_UpArrow); try press(kVK_ANSI_Equal)
        XCTAssertEqual(session.style.padding, 0)
        XCTAssertEqual(session.style.radius, 0)
        session.style.enabled = true; session.style.rounded = true
        session.releaseImage()
        try press(kVK_UpArrow); try press(kVK_ANSI_Equal)
        XCTAssertEqual(session.style.padding, 0)
        XCTAssertEqual(session.style.radius, 0)
    }

    @MainActor func testToolShortcutsDoNotInterruptTextEditing() async throws {
        let session = EditorSession()
        session.load(try image())
        session.selectTool(.text)
        let window = EditorWindow(contentRect: CGRect(x: 0, y: 0, width: 1008, height: 650), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.session = session
        let container = NSView(frame: window.contentLayoutRect)
        window.contentView = container
        let text = NSTextView(frame: CGRect(x: 0, y: 0, width: 200, height: 50))
        container.addSubview(text)
        XCTAssertTrue(window.makeFirstResponder(text))
        let event = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
                                                 windowNumber: window.windowNumber, context: nil, characters: "b",
                                                 charactersIgnoringModifiers: "b", isARepeat: false, keyCode: 11))
        window.sendEvent(event)
        XCTAssertEqual(session.tool, .text)
        XCTAssertFalse(session.backgroundShown)
        XCTAssertEqual(text.string, "b")
        let initial = session.style
        // Shift-minus must still type an underscore while entering annotation text.
        let underscore = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: .shift, timestamp: 0,
                                                      windowNumber: window.windowNumber, context: nil, characters: "_",
                                                      charactersIgnoringModifiers: "_", isARepeat: false, keyCode: UInt16(kVK_ANSI_Minus)))
        window.sendEvent(underscore)
        XCTAssertEqual(text.string, "b_")
        XCTAssertEqual(session.style, initial)
    }

    func testPNGExportPreservesTransparentRoundedCornersWithoutBackground() throws {
        let output = try ImageRenderer.render(image: image(width: 40, height: 30), state: EditState(),
                                              style: BackgroundStyle(enabled: false, radius: 10))
        let png = try XCTUnwrap(NSBitmapImageRep(data: ImageExporter.png(output)))
        XCTAssertEqual(png.pixelsWide, 40)
        XCTAssertEqual(png.pixelsHigh, 30)
        XCTAssertEqual(try XCTUnwrap(png.colorAt(x: 0, y: 0)).alphaComponent, 0)
        XCTAssertEqual(try XCTUnwrap(png.colorAt(x: 20, y: 15)).alphaComponent, 1)
    }

    @MainActor func testShapeGesturesPreserveEndpointsAndUndoEachDrag() async throws {
        let session = EditorSession()
        let source = try image(width: 160, height: 160)
        let canvas = EditorCanvas(session: session)
        canvas.frame = CGRect(x: 0, y: 0, width: 224, height: 272)
        let context = try XCTUnwrap(CGContext(data: nil, width: 224, height: 272, bitsPerComponent: 8,
                                             bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                                             bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        func send(_ type: NSEvent.EventType, x: CGFloat, y: CGFloat, modifiers: NSEvent.ModifierFlags = []) throws {
            // At 1:1, the offscreen canvas places the image at (32, 64).
            let location = canvas.convert(CGPoint(x: x + 32, y: y + 64), to: nil)
            let event = try XCTUnwrap(NSEvent.mouseEvent(with: type, location: location,
                modifierFlags: modifiers, timestamp: 0, windowNumber: 0, context: nil,
                eventNumber: 0, clickCount: 1, pressure: 1))
            switch type {
            case .leftMouseDown: canvas.mouseDown(with: event)
            case .leftMouseDragged: canvas.mouseDragged(with: event)
            case .leftMouseUp: canvas.mouseUp(with: event)
            default: XCTFail("Unexpected event type")
            }
        }
        let drags: [(tool: EditorTool, end: CGPoint, modifiers: NSEvent.ModifierFlags)] = [
            (.line, CGPoint(x: 120, y: 80), []),
            (.line, CGPoint(x: 80, y: 40), []),
            (.line, CGPoint(x: 120, y: 120), []),
            (.line, CGPoint(x: 40, y: 40), []),
            (.ellipse, CGPoint(x: 32, y: 48), []),
            (.ellipse, CGPoint(x: 150, y: 172), .shift),
            (.triangle, CGPoint(x: 32, y: 112), [])
        ]
        for drag in drags {
            session.load(source)
            session.zoom = canvas.convertToBacking(CGSize(width: 1, height: 1)).width
            session.style = BackgroundStyle(enabled: false, rounded: false)
            NSGraphicsContext.saveGraphicsState()
            NSGraphicsContext.current = NSGraphicsContext(cgContext: context, flipped: true)
            canvas.draw(canvas.bounds)
            NSGraphicsContext.restoreGraphicsState()
            session.selectTool(drag.tool)
            try send(.leftMouseDown, x: 80, y: 80)
            try send(.leftMouseUp, x: 80, y: 80)
            XCTAssertTrue(session.state.annotations.isEmpty)
            XCTAssertFalse(session.canUndo)

            try send(.leftMouseDown, x: 80, y: 80)
            try send(.leftMouseDragged, x: drag.end.x, y: drag.end.y, modifiers: drag.modifiers)
            let preview = try XCTUnwrap(session.selected)
            XCTAssertEqual(preview.kind, drag.tool.annotation)
            XCTAssertEqual(preview.start, CGPoint(x: 80, y: 80))
            XCTAssertEqual(preview.end, drag.modifiers.contains(.shift) ? CGPoint(x: 160, y: 160) : drag.end)
            try send(.leftMouseUp, x: drag.end.x, y: drag.end.y, modifiers: drag.modifiers)
            session.undo()
            XCTAssertTrue(session.state.annotations.isEmpty)
            session.redo()
            XCTAssertEqual(session.state.annotations, [preview])

            session.selectTool(.select)
            let center = CGPoint(x: preview.rect.midX, y: preview.rect.midY)
            let offset = CGSize(width: -8, height: -6)
            try send(.leftMouseDown, x: center.x, y: center.y)
            XCTAssertEqual(session.selectedID, preview.id)
            try send(.leftMouseDragged, x: center.x + offset.width, y: center.y + offset.height)
            try send(.leftMouseUp, x: center.x + offset.width, y: center.y + offset.height)
            let moved = preview.moved(by: offset)
            XCTAssertEqual(session.selected, moved)

            try send(.leftMouseDown, x: moved.end.x, y: moved.end.y)
            try send(.leftMouseDragged, x: moved.end.x, y: moved.end.y - 12)
            try send(.leftMouseUp, x: moved.end.x, y: moved.end.y - 12)
            var resized = moved
            resized.end.y -= 12
            if drag.tool != .line {
                let rect = resized.rect
                resized.start = rect.origin
                resized.end = CGPoint(x: rect.maxX, y: rect.maxY)
            }
            XCTAssertEqual(session.selected, resized)
            session.undo()
            XCTAssertEqual(session.state.annotations, [moved])
            session.undo()
            XCTAssertEqual(session.state.annotations, [preview])
        }
    }

    func testSelectionFollowsStrokesAndReachesVisibleMarksInsideOutlines() {
        let arrow = Annotation(kind: .arrow, start: CGPoint(x: 20, y: 100), end: CGPoint(x: 180, y: 100), lineWidth: 10)
        let center = CGPoint(x: 100, y: 100)
        let topLeft = CGPoint(x: 2, y: 2)
        XCTAssertEqual([arrow].annotation(at: CGPoint(x: 150, y: 117), scale: 4), arrow)
        XCTAssertNil([arrow].annotation(at: CGPoint(x: 120, y: 117), scale: 4))
        for kind in [AnnotationKind.rectangle, .ellipse, .triangle] {
            let outline = Annotation(kind: kind, start: .zero, end: CGPoint(x: 200, y: 200))
            XCTAssertEqual([outline].annotation(at: center, scale: 1), outline)
            XCTAssertEqual([arrow, outline].annotation(at: center, scale: 1), arrow)
            XCTAssertEqual([outline].annotation(at: topLeft, scale: 1), kind == .rectangle ? outline : nil)
            let cover = Annotation(kind: .redact, start: CGPoint(x: 40, y: 40), end: CGPoint(x: 160, y: 160))
            XCTAssertEqual([arrow, cover, outline].annotation(at: center, scale: 1), cover)
        }
    }

    @MainActor func testNumberDuplicationAndTextResizingAreUndoable() throws {
        let session = EditorSession()
        session.load(try image(width: 240, height: 240))
        let number = Annotation(kind: .number, start: CGPoint(x: 192, y: 192), end: CGPoint(x: 240, y: 240), number: 11)
        session.state.annotations = [number]
        session.selectedID = number.id
        session.duplicateSelected()
        let duplicate = try XCTUnwrap(session.selected)
        XCTAssertEqual(duplicate.number, 12)
        XCTAssertNotEqual(duplicate.id, number.id)
        XCTAssertTrue(CGRect(x: 0, y: 0, width: 240, height: 240).contains(duplicate.rect))
        session.undo()
        XCTAssertEqual(session.state.annotations, [number])
        session.redo()
        XCTAssertEqual(session.state.annotations, [number, duplicate])
        let text = Annotation(kind: .text, start: CGPoint(x: 10, y: 170), end: CGPoint(x: 230, y: 235),
                              text: "First\nSecond", fontSize: 24)
        session.state.annotations.append(text)
        session.selectedID = text.id
        session.updateSelected { $0.fontSize = 48 }
        let larger = try XCTUnwrap(session.selected)
        XCTAssertGreaterThan(larger.rect.height, 95)
        XCTAssertLessThanOrEqual(larger.rect.maxY, 240)
        session.undo()
        XCTAssertEqual(session.state.annotations.last, text)
    }

    func testShapePNGContainsStrokesWithoutArrowheadsOrFills() throws {
        let source = try image(width: 144, height: 80)
        let marks = [
            Annotation(kind: .line, start: CGPoint(x: 42, y: 24), end: CGPoint(x: 8, y: 24), colorHex: "#000000"),
            Annotation(kind: .ellipse, start: CGPoint(x: 92, y: 56), end: CGPoint(x: 52, y: 16), colorHex: "#000000"),
            Annotation(kind: .triangle, start: CGPoint(x: 136, y: 56), end: CGPoint(x: 104, y: 16), colorHex: "#000000")
        ]
        let state = EditState(crop: CGRect(x: 4, y: 8, width: 140, height: 64), annotations: marks)
        let output = try ImageRenderer.render(image: source, state: state, style: BackgroundStyle(enabled: false, rounded: false))
        let png = try XCTUnwrap(NSBitmapImageRep(data: ImageExporter.png(output)))
        XCTAssertEqual(png.pixelsWide, 140)
        XCTAssertEqual(png.pixelsHigh, 64)
        // Sample source coordinates, translated by the crop origin.
        for (x, y) in [(22, 24), (72, 16), (52, 36), (120, 16), (112, 36), (120, 56)] {
            let color = try XCTUnwrap(png.colorAt(x: x - 4, y: y - 8))
            XCTAssertEqual(color.redComponent, 0, accuracy: 0.05, "Stroke at (\(x), \(y))")
        }
        for (x, y) in [(18, 30), (72, 36), (53, 17), (120, 36), (105, 17)] {
            let color = try XCTUnwrap(png.colorAt(x: x - 4, y: y - 8))
            XCTAssertEqual(color.redComponent, 1, accuracy: 0.05, "Background at (\(x), \(y))")
        }
    }

    @MainActor func testSavedStateFollowsUndoAndRedo() async throws {
        let session = EditorSession()
        session.load(try image())
        XCTAssertTrue(session.hasUnsavedChanges)
        session.markSaved(to: URL(fileURLWithPath: "/test.png"))
        XCTAssertFalse(session.hasUnsavedChanges)
        session.beginInteraction()
        session.state.annotations.append(Annotation(kind: .rectangle, start: .zero, end: CGPoint(x: 40, y: 50)))
        session.endInteraction()
        XCTAssertTrue(session.hasUnsavedChanges)
        session.undo()
        XCTAssertFalse(session.hasUnsavedChanges)
        session.redo()
        XCTAssertTrue(session.hasUnsavedChanges)
    }

    @MainActor func testSettingsAndEditorShareStyleAndUndoAcrossBothDirections() async throws {
        let preferences = Preferences.shared
        let session = EditorSession()
        session.load(try image())
        let initial = session.style
        session.beginInteraction()
        for padding in [4.0, 8, 12] { session.style.padding = padding }
        session.endInteraction()
        XCTAssertEqual(preferences.defaultStyle, session.style)
        session.undo()
        XCTAssertEqual(session.style, initial)
        XCTAssertEqual(preferences.defaultStyle, initial)
        session.redo()
        XCTAssertEqual(preferences.defaultStyle.padding, 12)

        session.beginInteraction()
        for opacity in [0.9, 0.8, 0.7] { session.style.contentOpacity = opacity }
        session.endInteraction()
        XCTAssertEqual(preferences.defaultStyle.contentOpacity, 0.7)
        session.undo()
        XCTAssertEqual(session.style.contentOpacity, initial.contentOpacity)
        session.redo()
        XCTAssertEqual(preferences.defaultStyle.contentOpacity, 0.7)

        session.beginInteraction()
        for padding in [16.0, 20, 24] { preferences.defaultStyle.padding = padding }
        session.endInteraction()
        session.undo()
        XCTAssertEqual(session.style.padding, 12)
        XCTAssertEqual(preferences.defaultStyle.padding, 12)

        preferences.defaultStyle = BackgroundStyle(padding: 20, source: .image,
                                                   lightImagePath: "day.png", darkImagePath: "night.png")
        XCTAssertEqual(session.style, preferences.defaultStyle)
        XCTAssertEqual(session.style.darkImagePath, "night.png")
        session.undo()
        XCTAssertEqual(session.style.padding, 12)
        XCTAssertEqual(preferences.defaultStyle, session.style)
        session.load(try image(width: 80, height: 60))
        XCTAssertEqual(session.style, preferences.defaultStyle)
        XCTAssertFalse(session.canUndo)
    }

    @MainActor func testClickAndDiscardedShapeDoNotConsumeUndo() async throws {
        let session = EditorSession()
        session.load(try image())
        session.beginInteraction(); session.endInteraction()
        XCTAssertFalse(session.canUndo)
        session.beginInteraction()
        session.state.annotations.append(Annotation(kind: .arrow, start: .zero, end: .zero))
        session.state.annotations.removeAll()
        session.endInteraction()
        XCTAssertFalse(session.canUndo)
        session.changeStyle { $0.padding += 10 }
        session.undo()
        XCTAssertTrue(session.canRedo)
        session.beginInteraction(); session.endInteraction()
        XCTAssertTrue(session.canRedo)
    }

    @MainActor func testNoOpStyleAndSelectionDoNotCreateHistory() async throws {
        let session = EditorSession()
        session.load(try image())
        let mark = Annotation(kind: .rectangle, start: .zero, end: CGPoint(x: 20, y: 30))
        session.state.annotations = [mark]
        session.selectedID = mark.id
        session.updateSelected { $0.colorHex = mark.colorHex }
        session.changeStyle { $0.padding = session.style.padding }
        XCTAssertFalse(session.canUndo)
    }

    @MainActor func testCopyTracksContentAndUndoRestoresClipboardStatus() async throws {
        let session = EditorSession()
        session.load(try image())
        session.markCopied()
        XCTAssertFalse(session.clipboardIsStale)
        XCTAssertTrue(session.hasUnsavedChanges)
        session.changeStyle { $0.enabled.toggle() }
        session.refreshClipboardStatus()
        XCTAssertTrue(session.clipboardIsStale)
        session.undo(); session.refreshClipboardStatus()
        XCTAssertFalse(session.clipboardIsStale)
    }

    @MainActor func testReplacingImageClearsDocumentSpecificState() async throws {
        let session = EditorSession()
        session.load(try image())
        session.markSaved(to: URL(fileURLWithPath: "/test.png"))
        session.markCopied()
        session.changeStyle { $0.padding += 10 }
        session.zoom = 2
        session.load(try image(width: 100, height: 100))
        XCTAssertNil(session.savedURL)
        XCTAssertNil(session.zoom)
        XCTAssertFalse(session.canUndo)
        XCTAssertFalse(session.canRedo)
        XCTAssertFalse(session.clipboardIsStale)
        XCTAssertTrue(session.hasUnsavedChanges)
    }

    @MainActor func testAppearanceChangeTracksTheRenderedBackground() async throws {
        let preferences = Preferences.shared
        let original = preferences.appearance
        defer { preferences.appearance = original }
        preferences.appearance = .light
        let session = EditorSession()
        session.load(try image())
        session.style = BackgroundStyle(source: .image, lightImagePath: "day.png", darkImagePath: "night.png")
        session.markSaved(to: URL(fileURLWithPath: "/test.png")); session.markCopied()
        preferences.appearance = .dark
        session.refreshClipboardStatus()
        XCTAssertTrue(session.hasUnsavedChanges)
        XCTAssertTrue(session.clipboardIsStale)
        preferences.appearance = .light
        session.refreshClipboardStatus()
        XCTAssertFalse(session.hasUnsavedChanges)
        XCTAssertFalse(session.clipboardIsStale)
    }

    @MainActor func testTextPlacementFitsAtEdgesAndInsideCrop() async {
        for bounds in [CGRect(x: 0, y: 0, width: 800, height: 600), CGRect(x: 100, y: 120, width: 30, height: 20)] {
            let rect = EditorCanvas.placementRect(at: CGPoint(x: bounds.maxX, y: bounds.maxY),
                                                 size: CGSize(width: 360, height: 54), within: bounds)
            XCTAssertGreaterThan(rect.width, 0)
            XCTAssertGreaterThan(rect.height, 0)
            XCTAssertTrue(bounds.contains(rect))
        }
    }

    @MainActor func testCopyShortcutsRejectConflictsAndPersistClearingAndRestoring() throws {
        let suite = "Rimva.Shortcuts.\(UUID().uuidString)"
        let storage = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { storage.removePersistentDomain(forName: suite) }
        let keys = HotKey(registersShortcuts: false, storage: storage)
        let initial = try XCTUnwrap(keys.combination(for: .copyCompressed))
        XCTAssertEqual(initial.label, "⌥⌘↵")
        for conflict in [try XCTUnwrap(keys.combination(for: .launcher)),
                         try XCTUnwrap(keys.combination(for: .copyText)),
                         KeyCombination(keyCode: 76, modifiers: UInt32(cmdKey), label: "⌘↵"),
                         KeyCombination(keyCode: UInt32(kVK_ANSI_0), modifiers: UInt32(cmdKey), label: "⌘0"),
                         KeyCombination(keyCode: UInt32(kVK_ANSI_Equal), modifiers: UInt32(cmdKey | shiftKey), label: "⇧⌘+"),
                         KeyCombination(keyCode: 1, modifiers: UInt32(cmdKey), label: "⌘S")] {
            keys.set(conflict, for: .copyCompressed)
            XCTAssertNotNil(keys.error)
            XCTAssertEqual(keys.combination(for: .copyCompressed), initial)
        }
        let custom = KeyCombination(keyCode: 8, modifiers: UInt32(cmdKey | optionKey), label: "⌥⌘C")
        keys.set(custom, for: .copyCompressed)
        XCTAssertNil(keys.error)
        XCTAssertEqual(custom.menuKey, "c")
        XCTAssertEqual(custom.menuModifiers, [.option, .command])
        func reloaded() -> KeyCombination? {
            HotKey(registersShortcuts: false, storage: storage).combination(for: .copyCompressed)
        }
        XCTAssertEqual(reloaded(), custom)
        keys.set(nil, for: .copyCompressed)
        XCTAssertNil(reloaded())
        keys.set(ShortcutAction.copyCompressed.defaultKey, for: .copyCompressed)
        XCTAssertEqual(reloaded(), initial)
        let existing = KeyCombination(keyCode: UInt32(kVK_ANSI_D), modifiers: UInt32(cmdKey), label: "⌘D")
        storage.set(try JSONEncoder().encode(existing), forKey: "editorShortcut.copyCompressed")
        XCTAssertEqual(reloaded(), existing)
    }

    @MainActor func testCaptureCopyControlsUseCurrentBindingsAndKeepLayout() throws {
        let view = CaptureSelectionView(image: try image(), size: CGSize(width: 900, height: 600), windowRects: [])
        view.isFullScreenMode = true
        view.optionHeld = false
        view.layoutSubtreeIfNeeded()
        let toolbar = try XCTUnwrap(view.subviews.first)
        let buttons = toolbar.subviews.compactMap { $0 as? NSButton }
        XCTAssertEqual(buttons.filter { !$0.isHidden }.count, 4)
        XCTAssertFalse(buttons.contains { $0.title == L("压缩复制") })
        let confirm = try XCTUnwrap(buttons.first { $0.title == L("截图") })
        let frame = toolbar.frame
        let frames = buttons.map(\.frame)
        var actions: [CaptureAction] = []
        var copiedText = false
        view.onConfirm = { actions.append($0) }
        view.onCopyText = { copiedText = true }
        view.optionHeld = true
        view.needsLayout = true
        view.layoutSubtreeIfNeeded()
        XCTAssertEqual(confirm.title, L("压缩截图"))
        XCTAssertEqual(confirm.accessibilityLabel(), L("压缩复制"))
        XCTAssertEqual(toolbar.frame, frame)
        XCTAssertEqual(buttons.map(\.frame), frames)
        view.optionHeld = false
        view.needsLayout = true
        view.layoutSubtreeIfNeeded()
        XCTAssertEqual(confirm.title, L("截图"))
        XCTAssertEqual(toolbar.frame, frame)
        XCTAssertEqual(buttons.map(\.frame), frames)
        XCTAssertEqual(confirm.frame.maxX, toolbar.bounds.maxX - 6)
        func key(_ code: UInt16, _ flags: NSEvent.ModifierFlags) throws -> NSEvent {
            try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: flags, timestamp: 0,
                                          windowNumber: 0, context: nil, characters: "", charactersIgnoringModifiers: "",
                                          isARepeat: false, keyCode: code))
        }
        XCTAssertTrue(view.handleCopyShortcut(try key(36, .command)))
        XCTAssertEqual(actions.last, .original)
        view.copyKeys[.copyCompressed] = KeyCombination(keyCode: 8, modifiers: UInt32(cmdKey | optionKey), label: "⌥⌘C")
        view.copyKeys[.copyText] = KeyCombination(keyCode: 17, modifiers: UInt32(cmdKey | shiftKey), label: "⇧⌘T")
        XCTAssertTrue(confirm.toolTip?.contains("⌥⌘C") == true)
        XCTAssertFalse(view.handleCopyShortcut(try key(36, [.option, .command])))
        XCTAssertFalse(view.handleCopyShortcut(try key(8, [.shift, .command])))
        XCTAssertTrue(view.handleCopyShortcut(try key(8, [.option, .command])))
        XCTAssertEqual(actions.last, .compressed)
        XCTAssertTrue(view.handleCopyShortcut(try key(17, [.shift, .command])))
        XCTAssertTrue(copiedText)
        view.setTextRecognitionState(isRecognizing: true)
        XCTAssertFalse(confirm.isEnabled)
        view.setTextRecognitionState(isRecognizing: false)
        view.copyKeys[.copyCompressed] = nil
        XCTAssertFalse(view.handleCopyShortcut(try key(8, [.option, .command])))
        view.optionHeld = true
        XCTAssertEqual(confirm.toolTip, L("压缩复制"))
        view.isRecordingMode = true
        XCTAssertEqual(confirm.title, L("开始录制"))
        XCTAssertFalse(view.handleCopyShortcut(try key(36, .command)))
    }

    @MainActor func testWindowSelectionCapturesClickedTargetImmediately() throws {
        let view = CaptureSelectionView(image: try image(), size: CGSize(width: 320, height: 240),
                                        windowRects: [CGRect(x: 20, y: 20, width: 100, height: 100),
                                                      CGRect(x: 150, y: 20, width: 100, height: 100)])
        view.isWindowMode = true
        var actions: [CaptureAction] = []
        view.onConfirm = { actions.append($0) }
        view.updateWindowSelection(at: CGPoint(x: 180, y: 40))
        XCTAssertEqual(view.selectedRect, CGRect(x: 150, y: 20, width: 100, height: 100))
        XCTAssertEqual(view.selectedWindowIndex, 1)
        XCTAssertTrue(actions.isEmpty, "Hovering only previews the target")
        let toolbar = try XCTUnwrap(view.subviews.first)
        XCTAssertTrue(toolbar.isHidden)
        let click = try XCTUnwrap(NSEvent.mouseEvent(with: .leftMouseDown, location: CGPoint(x: 40, y: 40),
                                                    modifierFlags: [], timestamp: 0, windowNumber: 0, context: nil,
                                                    eventNumber: 0, clickCount: 1, pressure: 1))
        view.mouseDown(with: click)
        XCTAssertEqual(actions, [.capture], "One click captures without opening the editor explicitly")
        XCTAssertEqual(view.selectedRect, CGRect(x: 20, y: 20, width: 100, height: 100))
        XCTAssertEqual(view.selectedWindowIndex, 0)
        XCTAssertNil(view.selectedImage(), "Window capture must use its native window instead of cropping the desktop")

        let emptyClick = try XCTUnwrap(NSEvent.mouseEvent(with: .leftMouseDown, location: CGPoint(x: 280, y: 200),
                                                         modifierFlags: [], timestamp: 0, windowNumber: 0, context: nil,
                                                         eventNumber: 0, clickCount: 1, pressure: 1))
        view.mouseDown(with: emptyClick)
        XCTAssertEqual(actions, [.capture], "Clicking outside a window cannot capture the previous hover target")
        XCTAssertNil(view.selectedRect)
        XCTAssertNil(view.selectedWindowIndex)

        let optionClick = try XCTUnwrap(NSEvent.mouseEvent(with: .leftMouseDown, location: click.locationInWindow,
                                                          modifierFlags: .option, timestamp: 0, windowNumber: 0, context: nil,
                                                          eventNumber: 0, clickCount: 1, pressure: 1))
        view.mouseDown(with: optionClick)
        XCTAssertEqual(actions.last, .compressed)

        view.isWindowMode = false
        XCTAssertFalse(toolbar.isHidden, "Area selection keeps its confirmation controls")
    }

    @MainActor func testLiveWindowSelectionHasNoFrozenImageAndSelectsTheTopmostPopup() throws {
        let popup = CGRect(x: 120, y: 80, width: 140, height: 120)
        let document = CGRect(x: 20, y: 20, width: 280, height: 200)
        let view = CaptureSelectionView(image: nil, size: CGSize(width: 320, height: 240),
                                        windowRects: [popup, document])
        view.isWindowMode = true
        view.updateWindowSelection(at: CGPoint(x: 150, y: 100))
        XCTAssertEqual(view.selectedWindowIndex, 0)
        XCTAssertEqual(view.selectedRect, popup)
        XCTAssertTrue(view.canConfirm)
        XCTAssertNil(view.selectedImage())
        view.updateWindowSelection(at: CGPoint(x: 50, y: 50))
        XCTAssertEqual(view.selectedWindowIndex, 1)
        view.clearSelection()
        XCTAssertNil(view.selectedWindowIndex)
        XCTAssertFalse(view.canConfirm)
        let panel = CapturePanel(contentRect: view.bounds, styleMask: [.borderless, .nonactivatingPanel],
                                 backing: .buffered, defer: false)
        panel.isReleasedWhenClosed = false
        panel.acceptsSelectionKeys = false
        defer { panel.close() }
        XCTAssertFalse(panel.canBecomeKey)
    }

    @MainActor func testWindowPanelDispatchesOneClickWithoutTakingKeyboardFocus() throws {
        let view = CaptureSelectionView(image: nil, size: CGSize(width: 320, height: 240),
                                        windowRects: [CGRect(x: 20, y: 20, width: 220, height: 160)])
        view.isWindowMode = true
        let panel = CapturePanel(contentRect: view.bounds, styleMask: [.borderless, .nonactivatingPanel],
                                 backing: .buffered, defer: false)
        panel.isReleasedWhenClosed = false
        panel.acceptsSelectionKeys = false
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.ignoresMouseEvents = false
        panel.contentView = view
        panel.orderFrontRegardless()
        defer { panel.close() }
        let keyWindow = NSApp.keyWindow
        var captures = 0
        view.onConfirm = { _ in captures += 1 }
        let click = try XCTUnwrap(NSEvent.mouseEvent(with: .leftMouseDown, location: CGPoint(x: 80, y: 80),
                                                    modifierFlags: [], timestamp: 0, windowNumber: panel.windowNumber,
                                                    context: nil, eventNumber: 0, clickCount: 1, pressure: 1))
        panel.sendEvent(click)
        XCTAssertEqual(captures, 1)
        XCTAssertEqual(view.selectedWindowIndex, 0)
        XCTAssertTrue(NSApp.keyWindow === keyWindow)
        XCTAssertFalse(panel.isKeyWindow)
    }

    @MainActor func testWindowCandidatesIncludeFloatingAndMenuLayers() {
        let frame = CGRect(x: 100, y: 100, width: 280, height: 180)
        for layer in [0, 3, 8, 20, 24, 25, 101] {
            XCTAssertTrue(CaptureCoordinator.isSelectableWindow(layer: layer, frame: frame, ownerPID: 1))
        }
        XCTAssertFalse(CaptureCoordinator.isSelectableWindow(layer: -1, frame: frame, ownerPID: 1))
        XCTAssertFalse(CaptureCoordinator.isSelectableWindow(layer: 1000, frame: frame, ownerPID: 1))
        XCTAssertFalse(CaptureCoordinator.isSelectableWindow(layer: 3, frame: frame,
                                                             ownerPID: ProcessInfo.processInfo.processIdentifier))
        XCTAssertFalse(CaptureCoordinator.isSelectableWindow(layer: 3, frame: .zero, ownerPID: 1))
    }

    func testNativeWindowTrimmingPreservesEveryShadowAndBorderPixel() throws {
        let context = try XCTUnwrap(CGContext(data: nil, width: 40, height: 30, bitsPerComponent: 8,
                                            bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                                            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        context.setFillColor(NSColor.red.withAlphaComponent(1.0 / 255).cgColor)
        context.fill(CGRect(x: 3, y: 4, width: 28, height: 18))
        context.setFillColor(NSColor.blue.cgColor)
        context.fill(CGRect(x: 7, y: 8, width: 20, height: 10))
        let result = try NativeWindowCapture.trimTransparentBorder(try XCTUnwrap(context.makeImage())).image
        XCTAssertEqual(result.width, 28)
        XCTAssertEqual(result.height, 18)
        // The faintest native shadow is kept, rather than thresholded or rounded away.
        let bitmap = NSBitmapImageRep(cgImage: result)
        XCTAssertEqual(try XCTUnwrap(bitmap.colorAt(x: 0, y: 0)).alphaComponent, 1.0 / 255, accuracy: 1.0 / 255)
        XCTAssertGreaterThan(try XCTUnwrap(bitmap.colorAt(x: 10, y: 8)).alphaComponent, 0.99)
    }

    func testNativeWindowTrimmingKeepsAsymmetricAlphaInTheOriginalPixelCoordinates() throws {
        let width = 12, height = 16
        var pixels = [UInt8](repeating: 0, count: width * height * 4)
        let red = (3 * width + 2) * 4
        pixels[red] = 64; pixels[red + 3] = 64
        let blue = (14 * width + 8) * 4
        pixels[blue + 2] = 128; pixels[blue + 3] = 128
        let provider = try XCTUnwrap(CGDataProvider(data: Data(pixels) as CFData))
        let image = try XCTUnwrap(CGImage(width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32,
                                         bytesPerRow: width * 4, space: CGColorSpaceCreateDeviceRGB(),
                                         bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue
                                             | CGBitmapInfo.byteOrder32Big.rawValue),
                                         provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent))
        let result = try NativeWindowCapture.trimTransparentBorder(image).image
        XCTAssertEqual(result.width, 7)
        XCTAssertEqual(result.height, 12)
        let bitmap = NSBitmapImageRep(cgImage: result)
        XCTAssertGreaterThan(try XCTUnwrap(bitmap.colorAt(x: 0, y: 0)).redComponent, 0.99)
        XCTAssertGreaterThan(try XCTUnwrap(bitmap.colorAt(x: 6, y: 11)).blueComponent, 0.99)
    }

    @MainActor func testConfirmingAnUnchangedWindowCropPreservesItsNativeBounds() throws {
        let session = EditorSession()
        let body = CGRect(x: 12, y: 8, width: 60, height: 40)
        session.load(try image(width: 100, height: 80), windowBounds: body)
        session.style.enabled = true
        let state = session.state
        session.selectTool(.crop)
        XCTAssertEqual(session.pendingCrop, body)
        session.applyCrop()
        XCTAssertEqual(session.state, state)
        XCTAssertNil(session.state.crop)
        XCTAssertEqual(session.tool, .select)
    }

    func testNativeWindowBoundsSeparateTheBodyFromAsymmetricShadows() throws {
        for alpha: UInt8 in [16, 128, 255] {
            let width = 80, height = 80
            var pixels = [UInt8](repeating: 0, count: width * height * 4)
            for y in 2..<62 {
                for x in 4..<60 { pixels[(y * width + x) * 4 + 3] = 1 }
            }
            for y in 8..<38 {
                for x in 12..<52 {
                    pixels[(y * width + x) * 4] = alpha
                    pixels[(y * width + x) * 4 + 3] = alpha
                }
            }
            for y in 13..<33 {
                for x in 18..<46 {
                    pixels[(y * width + x) * 4] = 255
                    pixels[(y * width + x) * 4 + 3] = 255
                }
            }
            let provider = try XCTUnwrap(CGDataProvider(data: Data(pixels) as CFData))
            let source = try XCTUnwrap(CGImage(width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32,
                                              bytesPerRow: width * 4, space: CGColorSpaceCreateDeviceRGB(),
                                              bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
                                              provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent))
            let result = try NativeWindowCapture.trimTransparentBorder(source, windowSize: CGSize(width: 40, height: 30))
            XCTAssertEqual(result.image.width, 56)
            XCTAssertEqual(result.image.height, 60)
            XCTAssertEqual(result.windowBounds, CGRect(x: 8, y: 6, width: 40, height: 30))
        }
    }

    @MainActor func testNativeWindowCaptureKeepsTransparencyAndReadsTheLiveWindow() async throws {
        guard !NSScreen.screens.isEmpty else { throw XCTSkip("Native capture needs a display-backed application host") }
        let window = NSWindow(contentRect: NSRect(x: 120, y: 120, width: 220, height: 140),
                              styleMask: .titled, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.hasShadow = true
        window.animationBehavior = .none
        let box = NSBox(frame: NSRect(x: 0, y: 0, width: 220, height: 140))
        box.boxType = .custom
        box.fillColor = NSColor(srgbRed: 1, green: 0, blue: 0, alpha: 1)
        window.contentView = box
        NSApp.activate(ignoringOtherApps: true)
        window.makeKeyAndOrderFront(nil)
        window.displayIfNeeded()
        defer { window.close() }
        // Let WindowServer publish the newly created test surface before asking it for pixels.
        try await Task.sleep(for: .milliseconds(100))
        let id = CGWindowID(window.windowNumber)
        func captureFixture() async throws -> (image: CGImage, windowBounds: CGRect?) {
            if CaptureCoordinator.permissionGranted {
                return try await NativeWindowCapture.capture(of: id, includesCursor: false)
            }
            // XCTest can always exercise its own window without requesting access to other apps.
            guard #available(macOS 14.4, *) else { throw XCTSkip("Own-window capture requires macOS 14.4") }
            let content = try await SCShareableContent.currentProcess
            let own = try XCTUnwrap(content.windows.first { $0.windowID == id && $0.owningApplication?.processID == getpid() })
            return try await NativeWindowCapture.capture(own, includesCursor: false)
        }
        let captured = try await captureFixture()
        let first = captured.image
        XCTAssertNotNil(captured.windowBounds)
        let firstBitmap = NSBitmapImageRep(cgImage: first)
        // ScreenCaptureKit retains the display profile; compare colors in the fixture's sRGB space.
        let red = try XCTUnwrap(firstBitmap.colorAt(x: first.width / 2, y: first.height / 2)?.usingColorSpace(.sRGB))
        XCTAssertGreaterThan(red.redComponent, 0.8)
        XCTAssertGreaterThan(red.redComponent - red.greenComponent, 0.4)
        XCTAssertGreaterThanOrEqual(first.width, Int(window.frame.width * window.backingScaleFactor))
        XCTAssertLessThan(try XCTUnwrap(firstBitmap.colorAt(x: 0, y: 0)).alphaComponent, 0.01)

        box.fillColor = NSColor(srgbRed: 0, green: 1, blue: 0, alpha: 1)
        box.needsDisplay = true
        window.displayIfNeeded()
        try await Task.sleep(for: .milliseconds(80))
        let second = try await captureFixture().image
        let bitmap = NSBitmapImageRep(cgImage: second)
        let green = try XCTUnwrap(bitmap.colorAt(x: second.width / 2, y: second.height / 2)?.usingColorSpace(.sRGB))
        XCTAssertGreaterThan(green.greenComponent, 0.8)
        XCTAssertGreaterThan(green.greenComponent - green.redComponent, 0.25)
        XCTAssertLessThan(green.redComponent, red.redComponent - 0.25,
                          "The second capture must read the changed window, not an earlier screen image")
        XCTAssertGreaterThan(green.greenComponent, red.greenComponent + 0.25)
    }

    @MainActor func testCapturePanelEscapeCancelsWithSelectionButtonAndDimensionFocus() throws {
        let view = CaptureSelectionView(image: try image(), size: CGSize(width: 640, height: 480),
                                        windowRects: [CGRect(x: 20, y: 20, width: 200, height: 160)])
        view.isWindowMode = true
        view.updateWindowSelection(at: CGPoint(x: 40, y: 40))
        view.isWindowMode = false
        let panel = CapturePanel(contentRect: view.bounds, styleMask: .borderless, backing: .buffered, defer: false)
        panel.isReleasedWhenClosed = false
        panel.contentView = view
        defer { panel.close() }
        view.layoutSubtreeIfNeeded()
        let toolbar = try XCTUnwrap(view.subviews.first)
        let cancel = try XCTUnwrap(toolbar.subviews.compactMap { $0 as? NSButton }.first { $0.title == L("取消") })
        let width = try XCTUnwrap(toolbar.subviews.compactMap { $0 as? NSTextField }.first)
        let ratio = try XCTUnwrap(toolbar.subviews.compactMap { $0 as? NSButton }
            .first { $0.accessibilityLabel() == L("选区比例") })
        let escape = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
                                                  windowNumber: panel.windowNumber, context: nil,
                                                  characters: "\u{1b}", charactersIgnoringModifiers: "\u{1b}",
                                                  isARepeat: false, keyCode: 53))
        var cancellations = 0
        panel.onCancel = { cancellations += 1 }
        view.onCancel = { cancellations += 1 }
        for responder in [nil, view, cancel, width] as [NSResponder?] {
            XCTAssertTrue(panel.makeFirstResponder(responder))
            if responder === width { XCTAssertTrue(panel.firstResponder is NSTextView) }
            let previous = cancellations
            panel.sendEvent(escape)
            XCTAssertEqual(cancellations, previous + 1, "Escape must cancel regardless of the focused control")
        }
        ratio.performClick(nil)
        XCTAssertTrue(view.precisionControlsVisible)
        let previous = cancellations
        panel.sendEvent(escape)
        XCTAssertEqual(cancellations, previous + 1, "An open ratio panel must not consume Escape")
        cancel.performClick(nil)
        XCTAssertEqual(cancellations, previous + 2, "Cancel and Escape must use the same cancellation callback")
    }

    @MainActor func testFullScreenSelectionKeepsWholeImage() throws {
        let view = CaptureSelectionView(image: try image(), size: CGSize(width: 320, height: 240), windowRects: [])
        view.isFullScreenMode = true
        XCTAssertTrue(view.canConfirm)
        XCTAssertEqual(view.selectedImage()?.width, 640)
        XCTAssertEqual(view.selectedImage()?.height, 480)
        let right = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
                                                windowNumber: 0, context: nil, characters: "", charactersIgnoringModifiers: "",
                                                isARepeat: false, keyCode: 124))
        view.keyDown(with: right)
        XCTAssertEqual(view.selectedRect, view.bounds)
    }

    @MainActor func testCaptureBackdropPreservesQuadrantsAndRetinaSelectionAlignment() throws {
        let space = try XCTUnwrap(CGColorSpace(name: CGColorSpace.displayP3))
        let source = try XCTUnwrap(CGContext(data: nil, width: 800, height: 600, bitsPerComponent: 8,
                                           bytesPerRow: 0, space: space,
                                           bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        for (x, y, red, green, blue) in [(0, 0, 1.0, 0.0, 0.0), (400, 0, 0.0, 1.0, 0.0),
                                       (0, 300, 0.0, 0.0, 1.0), (400, 300, 1.0, 1.0, 0.0)] {
            source.setFillColor(red: red, green: green, blue: blue, alpha: 1)
            source.fill(CGRect(x: x, y: y, width: 400, height: 300))
        }
        let original = try XCTUnwrap(source.makeImage())
        let view = CaptureSelectionView(image: original, size: CGSize(width: 400, height: 300), windowRects: [])
        let content = view.makeContentView()
        let window = NSWindow(contentRect: content.bounds, styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = content
        defer { window.close() }
        view.isFullScreenMode = true

        let backdrop = try XCTUnwrap(content.subviews.first)
        backdrop.layer?.displayIfNeeded()
        let contents = try XCTUnwrap(backdrop.layer?.contents)
        XCTAssertEqual(CFGetTypeID(contents as CFTypeRef), CGImage.typeID)
        let displayedSource = contents as! CGImage
        XCTAssertTrue(displayedSource === original, "The backdrop must preserve the original pixels and color profile")
        XCTAssertEqual(displayedSource.colorSpace?.name, space.name)
        XCTAssertEqual(displayedSource.width, 800)
        XCTAssertEqual(displayedSource.height, 600)

        let context = try XCTUnwrap(CGContext(data: nil, width: 800, height: 600, bitsPerComponent: 8,
                                             bytesPerRow: 0, space: space,
                                             bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        context.scaleBy(x: 2, y: 2)
        func overlay() throws -> NSBitmapImageRep {
            content.layoutSubtreeIfNeeded()
            // Render the actual overlay through AppKit; native layer composition is checked in the app.
            view.displayIgnoringOpacity(view.bounds, in: NSGraphicsContext(cgContext: context, flipped: false))
            return NSBitmapImageRep(cgImage: try XCTUnwrap(context.makeImage()))
        }
        func alpha(_ bitmap: NSBitmapImageRep, _ x: Int, _ y: Int) throws -> CGFloat {
            try XCTUnwrap(bitmap.colorAt(x: x, y: y)).alphaComponent
        }
        let full = try overlay()
        for (x, y) in [(80, 120), (720, 120), (80, 480), (720, 480)] {
            XCTAssertEqual(try alpha(full, x, y), 0, accuracy: 1.0 / 255)
        }
        view.isFullScreenMode = false
        for (type, point) in [(NSEvent.EventType.leftMouseDown, NSPoint(x: 120, y: 100)),
                              (.leftMouseDragged, NSPoint(x: 280, y: 200)),
                              (.leftMouseUp, NSPoint(x: 280, y: 200))] {
            let event = try XCTUnwrap(NSEvent.mouseEvent(with: type, location: view.convert(point, to: nil),
                                                       modifierFlags: [], timestamp: 0,
                                                       windowNumber: window.windowNumber, context: nil,
                                                       eventNumber: 0, clickCount: 1, pressure: 1))
            switch type {
            case .leftMouseDown: view.mouseDown(with: event)
            case .leftMouseDragged: view.mouseDragged(with: event)
            default: view.mouseUp(with: event)
            }
        }
        XCTAssertEqual(view.selectedRect, NSRect(x: 120, y: 100, width: 160, height: 100))
        let selected = try XCTUnwrap(view.selectedImage())
        XCTAssertEqual(selected.width, 320)
        XCTAssertEqual(selected.height, 200)
        let selectedPixels = NSBitmapImageRep(cgImage: selected)
        let expectedCrop = NSBitmapImageRep(cgImage: try XCTUnwrap(original.cropping(to:
            CGRect(x: 240, y: 200, width: 320, height: 200))))
        // Four quadrants check the crop origin as well as its orientation and Retina scale.
        for (x, y) in [(20, 20), (300, 20), (20, 180), (300, 180)] {
            let actual = try XCTUnwrap(selectedPixels.colorAt(x: x, y: y)?.usingColorSpace(.displayP3))
            let expected = try XCTUnwrap(expectedCrop.colorAt(x: x, y: y)?.usingColorSpace(.displayP3))
            XCTAssertEqual(actual.redComponent, expected.redComponent, accuracy: 2.0 / 255)
            XCTAssertEqual(actual.greenComponent, expected.greenComponent, accuracy: 2.0 / 255)
            XCTAssertEqual(actual.blueComponent, expected.blueComponent, accuracy: 2.0 / 255)
            XCTAssertEqual(actual.alphaComponent, expected.alphaComponent, accuracy: 1.0 / 255)
        }
        let clipped = try overlay()
        XCTAssertEqual(try alpha(clipped, 300, 240), 0, accuracy: 1.0 / 255)
        XCTAssertEqual(try alpha(clipped, 500, 360), 0, accuracy: 1.0 / 255)
        XCTAssertEqual(try alpha(clipped, 80, 120), 0.38, accuracy: 1.0 / 255)
        // Reusing the overlay after expanding the selection must remove the old dimming.
        view.isFullScreenMode = true
        let restored = try overlay()
        for (x, y) in [(80, 120), (720, 120), (80, 480), (720, 480)] {
            XCTAssertEqual(try alpha(restored, x, y), 0, accuracy: 1.0 / 255)
        }
    }

    @MainActor func testRegionCaptureOwnsOnlyItsPixelsAndPreservesOrientationAndAlpha() throws {
        let context = try XCTUnwrap(CGContext(data: nil, width: 1600, height: 1000, bitsPerComponent: 8,
                                            bytesPerRow: 0, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        context.setFillColor(CGColor(srgbRed: 1, green: 0, blue: 0, alpha: 0.5))
        context.fill(CGRect(x: 0, y: 0, width: 1600, height: 500))
        context.setFillColor(CGColor(srgbRed: 0, green: 0, blue: 1, alpha: 1))
        context.fill(CGRect(x: 0, y: 500, width: 1600, height: 500))
        let original = try XCTUnwrap(context.makeImage())
        let view = CaptureSelectionView(image: original, size: CGSize(width: 1600, height: 1000),
                                        windowRects: [CGRect(x: 20, y: 400, width: 120, height: 200)])
        view.isWindowMode = true
        view.updateWindowSelection(at: CGPoint(x: 40, y: 420))
        view.isWindowMode = false
        let selected = try XCTUnwrap(view.selectedImage())
        let reference = try XCTUnwrap(original.cropping(to: CGRect(x: 20, y: 400, width: 120, height: 200)))
        XCTAssertEqual(selected.width, 120)
        XCTAssertEqual(selected.height, 200)
        XCTAssertLessThan(selected.bytesPerRow * selected.height, original.bytesPerRow * original.height / 10,
                          "A small selection must not retain the full-screen stride or backing")
        let actual = NSBitmapImageRep(cgImage: selected)
        let expected = NSBitmapImageRep(cgImage: reference)
        for y in [0, 199] {
            let a = try XCTUnwrap(actual.colorAt(x: 40, y: y)?.usingColorSpace(.sRGB))
            let b = try XCTUnwrap(expected.colorAt(x: 40, y: y)?.usingColorSpace(.sRGB))
            XCTAssertEqual(a.redComponent, b.redComponent, accuracy: 1.0 / 255)
            XCTAssertEqual(a.blueComponent, b.blueComponent, accuracy: 1.0 / 255)
            XCTAssertEqual(a.alphaComponent, b.alphaComponent, accuracy: 1.0 / 255)
        }
    }

    @MainActor func testCaptureToolbarAvoidsNotchDockAndScreenEdges() {
        // Simulate a notched laptop with a visible Dock, including a full-screen target.
        let safe = CGRect(x: 0, y: 80, width: 1512, height: 864)
        let size = CGSize(width: 240, height: 76)
        for selection in [CGRect(x: 0, y: 0, width: 1512, height: 982),
                          CGRect(x: 0, y: 0, width: 1512, height: 944),
                          CGRect(x: 0, y: 900, width: 100, height: 82),
                          CGRect(x: 1450, y: 0, width: 62, height: 40)] {
            let frame = CaptureSelectionView.toolbarFrame(selection: selection, safeBounds: safe, size: size)
            XCTAssertTrue(safe.insetBy(dx: 12, dy: 12).contains(frame))
            if selection.height > 900 { XCTAssertEqual(frame.minY, 92) }
        }
        let ordinary = CGRect(x: 500, y: 400, width: 500, height: 300)
        let below = CaptureSelectionView.toolbarFrame(selection: ordinary, safeBounds: safe, size: size)
        XCTAssertEqual(below.maxY, ordinary.minY - 10)
        let low = CGRect(x: 500, y: 90, width: 500, height: 100)
        let above = CaptureSelectionView.toolbarFrame(selection: low, safeBounds: safe, size: size)
        XCTAssertEqual(above.minY, low.maxY + 10)
    }

    @MainActor func testScrollSelectionRejectsSmallAreaWithoutLosingSelection() async throws {
        let view = CaptureSelectionView(image: try image(), size: CGSize(width: 320, height: 240), windowRects: [])
        view.isScrollingMode = true
        func event(_ type: NSEvent.EventType, _ x: CGFloat, _ y: CGFloat) throws -> NSEvent {
            try XCTUnwrap(NSEvent.mouseEvent(with: type, location: CGPoint(x: x, y: y), modifierFlags: [],
                                            timestamp: 0, windowNumber: 0, context: nil, eventNumber: 0, clickCount: 1, pressure: 1))
        }
        view.mouseDown(with: try event(.leftMouseDown, 10, 10))
        view.mouseDragged(with: try event(.leftMouseDragged, 49, 89))
        XCTAssertFalse(view.canConfirm)
        XCTAssertNotNil(view.selectedRect)
        view.mouseDragged(with: try event(.leftMouseDragged, 50, 90))
        XCTAssertTrue(view.canConfirm)
        view.mouseUp(with: try event(.leftMouseUp, 50, 90))
        let before = try XCTUnwrap(view.selectedRect)
        let right = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
                                                windowNumber: 0, context: nil, characters: "", charactersIgnoringModifiers: "", isARepeat: false, keyCode: 124))
        view.keyDown(with: right)
        XCTAssertEqual(try XCTUnwrap(view.selectedRect).minX - before.minX, 0.5, accuracy: 0.001)
    }

    @MainActor func testInlineDimensionsRemainEditableAndApplyPixelSizeAndRatio() throws {
        let view = CaptureSelectionView(image: try image(), size: CGSize(width: 320, height: 240),
                                        windowRects: [CGRect(x: 20, y: 20, width: 100, height: 100)])
        view.isWindowMode = true
        view.updateWindowSelection(at: CGPoint(x: 40, y: 40))
        view.isWindowMode = false
        view.layoutSubtreeIfNeeded()
        let toolbar = try XCTUnwrap(view.subviews.first)
        XCTAssertEqual(toolbar.frame.height, 40)
        let ratioControl = try XCTUnwrap(toolbar.subviews.compactMap { $0 as? NSButton }
            .first { $0.accessibilityLabel() == L("选区比例") })
        ratioControl.performClick(nil)
        XCTAssertTrue(view.precisionControlsVisible)
        XCTAssertTrue(view.dismissPrecisionControls())
        XCTAssertFalse(view.dismissPrecisionControls())
        XCTAssertTrue(view.canConfirm)
        let fields = view.subviews.flatMap(\.subviews).compactMap { $0 as? NSTextField }
        let width = try XCTUnwrap(fields.first { $0.accessibilityLabel() == L("宽度（像素）") })
        let height = try XCTUnwrap(fields.first { $0.accessibilityLabel() == L("高度（像素）") })
        XCTAssertTrue(width.isEditable && height.isEditable)
        width.integerValue = 180; height.integerValue = 120
        width.sendAction(width.action, to: width.target)
        XCTAssertEqual(view.selectedImage()?.width, 180)
        XCTAssertEqual(view.selectedImage()?.height, 120)
        let ratio = try XCTUnwrap(view.subviews.flatMap(\.subviews).compactMap { $0 as? NSButton }.first { $0.title == "1:1" })
        XCTAssertTrue(ratio.sendAction(ratio.action, to: ratio.target))
        XCTAssertEqual(view.selectedImage()?.width, 180)
        XCTAssertEqual(view.selectedImage()?.height, 180)
    }

    @MainActor func testRatioLockSurvivesEdgeCornerAndKeyboardResizing() throws {
        let view = CaptureSelectionView(image: try image(), size: CGSize(width: 320, height: 240), windowRects: [])
        func drag(_ start: CGPoint, _ end: CGPoint) throws {
            func mouse(_ type: NSEvent.EventType, _ location: CGPoint) throws -> NSEvent {
                try XCTUnwrap(NSEvent.mouseEvent(with: type, location: location, modifierFlags: [], timestamp: 0,
                                                windowNumber: 0, context: nil, eventNumber: 0, clickCount: 1, pressure: 1))
            }
            view.mouseDown(with: try mouse(.leftMouseDown, start))
            view.mouseDragged(with: try mouse(.leftMouseDragged, end))
            view.mouseUp(with: try mouse(.leftMouseUp, end))
        }
        try drag(CGPoint(x: 240, y: 170), CGPoint(x: 80, y: 80))
        let ratio = try XCTUnwrap(view.subviews.flatMap(\.subviews).compactMap { $0 as? NSButton }.first { $0.title == "16:9" })
        XCTAssertTrue(ratio.sendAction(ratio.action, to: ratio.target))
        try drag(CGPoint(x: 240, y: 125), CGPoint(x: 272, y: 120))
        XCTAssertEqual(view.selectedRect, CGRect(x: 80, y: 71, width: 192, height: 108))
        try drag(CGPoint(x: 80, y: 71), CGPoint(x: 48, y: 65))
        XCTAssertEqual(view.selectedRect, CGRect(x: 48, y: 53, width: 224, height: 126))
        let up = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: .option,
                                              timestamp: 0, windowNumber: 0, context: nil, characters: "",
                                              charactersIgnoringModifiers: "", isARepeat: false, keyCode: 126))
        view.keyDown(with: up)
        XCTAssertEqual(view.selectedImage()?.height, 253)
        XCTAssertEqual(view.selectedImage()?.width, 450)
    }

    @MainActor func testLoupeAvoidsScreenEdgesPointerAndActions() {
        let safe = CGRect(x: 0, y: 72, width: 1280, height: 688)
        let toolbar = CGRect(x: 440, y: 100, width: 400, height: 40)
        for point in [CGPoint(x: 1279, y: 779), CGPoint(x: 0, y: 0), CGPoint(x: 510, y: 72),
                      CGPoint(x: 1279, y: 0), CGPoint(x: 0, y: 780), CGPoint(x: 535, y: 286)] {
            let box = CaptureSelectionView.magnifierFrame(near: point, in: safe, avoiding: toolbar)
            XCTAssertTrue(safe.contains(box))
            XCTAssertFalse(box.contains(point))
            XCTAssertFalse(box.intersects(toolbar))
        }
    }

    func testExportUpdatesTheChosenFile() throws {
        let folder = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().appendingPathComponent(".tmp/export-tests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let url = folder.appendingPathComponent("chosen.png")
        try ImageExporter.save(image(width: 20, height: 30), to: url)
        try ImageExporter.save(image(width: 40, height: 50), to: url)
        let saved = try ImageExporter.read(url)
        XCTAssertEqual(saved.width, 40)
        XCTAssertEqual(saved.height, 50)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: folder.path), ["chosen.png"])
    }

    func testAutomaticSaveCreatesFolderAndPreservesEachCapture() throws {
        let folder = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().appendingPathComponent(".tmp/export-tests-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: folder) }
        let first = try ImageExporter.saveAutomatically(image(width: 20, height: 30), in: folder)
        let second = try ImageExporter.saveAutomatically(image(width: 40, height: 50), in: folder)
        XCTAssertNotEqual(first, second)
        XCTAssertEqual(try ImageExporter.read(first).width, 20)
        XCTAssertEqual(try ImageExporter.read(second).width, 40)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: folder.path).count, 2)
    }
}
