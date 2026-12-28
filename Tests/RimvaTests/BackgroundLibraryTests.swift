import Foundation
import XCTest
@testable import Rimva

final class BackgroundLibraryTests: XCTestCase {
    // Keep the first scan alive after cancellation so a newer refresh can publish first.
    private final class ScanGate: @unchecked Sendable {
        let started = XCTestExpectation(description: "Scan started")
        let cancelled = XCTestExpectation(description: "Detached scan received cancellation")
        private let condition = NSCondition()
        private var released = false
        private var calls = 0

        func isFirstScan() -> Bool {
            condition.lock()
            defer { condition.unlock() }
            calls += 1
            return calls == 1
        }

        func wait() {
            condition.lock()
            defer { condition.unlock() }
            started.fulfill()
            var reportedCancellation = false
            while !released {
                if Task.isCancelled, !reportedCancellation {
                    reportedCancellation = true
                    cancelled.fulfill()
                }
                _ = condition.wait(until: Date(timeIntervalSinceNow: 0.01))
            }
        }

        func release() {
            condition.lock()
            released = true
            condition.broadcast()
            condition.unlock()
        }
    }

    private func defaults() -> UserDefaults {
        UserDefaults(suiteName: "Rimva.BackgroundLibraryTests.\(UUID().uuidString)")!
    }

    private static func result(_ name: String, unreadableFolder: String? = nil) -> BackgroundLibrary.ScanResult {
        let asset = BackgroundAsset(url: URL(fileURLWithPath: "/\(name).png"))
        return BackgroundLibrary.ScanResult(images: [asset], folders: ["/folder": [asset]], wallpapers: [asset],
                                            unreadableFolder: unreadableFolder)
    }

    private static func waitForSignal(_ signal: DispatchSemaphore) {
        XCTAssertEqual(signal.wait(timeout: .now() + 2), .success)
    }

    @MainActor func testCancellingRefreshCancelsDetachedScanAndDoesNotPublish() async throws {
        let gate = ScanGate()
        defer { gate.release() }
        let library = BackgroundLibrary(storage: defaults()) { _, _ in
            gate.wait()
            return Self.result("cancelled", unreadableFolder: "cancelled")
        }
        let refresh = library.refresh()
        await fulfillment(of: [gate.started], timeout: 2)
        refresh.cancel()
        await fulfillment(of: [gate.cancelled], timeout: 2)
        gate.release()
        do {
            try await refresh.value
            XCTFail("A cancelled refresh must throw CancellationError")
        } catch is CancellationError {}
        XCTAssertTrue(library.images.isEmpty)
        XCTAssertTrue(library.wallpapers.isEmpty)
        XCTAssertTrue(library.assets(in: URL(fileURLWithPath: "/folder")).isEmpty)
        XCTAssertNil(library.error)
    }

    @MainActor func testNewRefreshCancelsOldScanAndKeepsNewResultsWhenOldScanReturns() async throws {
        let gate = ScanGate()
        defer { gate.release() }
        let library = BackgroundLibrary(storage: defaults()) { _, _ in
            if gate.isFirstScan() {
                gate.wait()
                return Self.result("old", unreadableFolder: "old")
            }
            return Self.result("new")
        }
        let oldRefresh = library.refresh()
        await fulfillment(of: [gate.started], timeout: 2)
        try await library.refresh().value
        await fulfillment(of: [gate.cancelled], timeout: 2)
        XCTAssertEqual(library.images.map(\.name), ["new"])
        gate.release()
        _ = await oldRefresh.result
        XCTAssertEqual(library.images.map(\.name), ["new"])
        XCTAssertEqual(library.wallpapers.map(\.name), ["new"])
        XCTAssertEqual(library.assets(in: URL(fileURLWithPath: "/folder")).map(\.name), ["new"])
        XCTAssertNil(library.error)
    }

    @MainActor func testExplicitCancellationStopsScanWithoutAnotherRefresh() async throws {
        let gate = ScanGate()
        defer { gate.release() }
        let library = BackgroundLibrary(storage: defaults()) { _, _ in
            gate.wait()
            return Self.result("cancelled")
        }
        let refresh = library.refresh()
        await fulfillment(of: [gate.started], timeout: 2)
        library.cancelRefresh()
        await fulfillment(of: [gate.cancelled], timeout: 2)
        gate.release()
        _ = await refresh.result
        XCTAssertTrue(library.images.isEmpty)
    }

    func testProductionScannerChecksCancellationBeforeScanning() async throws {
        let ready = DispatchSemaphore(value: 0)
        let scan = Task.detached {
            Self.waitForSignal(ready)
            return try BackgroundLibrary.scanAssets([], [])
        }
        scan.cancel()
        ready.signal()
        do {
            _ = try await scan.value
            XCTFail("The scanner must stop when cancelled")
        } catch is CancellationError {}
    }

    @MainActor func testMissingBackgroundCanBeRestoredOrRemovedWithoutDeletingOriginal() async throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().appendingPathComponent(".tmp/background-tests/\(UUID())", isDirectory: true)
        let image = root.appendingPathComponent("day.png")
        let storage = defaults()
        storage.set([image.path], forKey: "backgroundImagePaths")
        storage.set([root.path], forKey: "backgroundFolderPaths")
        let library = BackgroundLibrary(storage: storage)
        defer {
            library.cancelRefresh()
            try? FileManager.default.removeItem(at: root)
        }
        try await library.refresh().value
        XCTAssertEqual(library.missingImages, [image])
        XCTAssertNotNil(library.error)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let expected = Data("local fixture".utf8)
        try expected.write(to: image)
        try await library.refresh().value
        XCTAssertNil(library.error)
        XCTAssertTrue(library.missingImages.isEmpty)
        XCTAssertEqual(library.images.map(\.url), [image])
        XCTAssertEqual(library.assets(in: root).map(\.url), [image])
        library.removeImage(image)
        library.removeFolder(root)
        try await library.refresh().value
        XCTAssertTrue(library.images.isEmpty)
        XCTAssertTrue(library.folders.isEmpty)
        XCTAssertEqual(try Data(contentsOf: image), expected)
        XCTAssertFalse(library.isLoading)
    }
}
