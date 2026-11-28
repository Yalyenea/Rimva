import AVFoundation
import CoreVideo
import ImageIO
import XCTest
@testable import Rimva

final class ScreenRecordingTests: XCTestCase {
    func testDisplayLocalSelectionUsesTheTopEdgeAsSourceOrigin() throws {
        let geometry = try RecordingGeometry(selection: CGRect(x: -20, y: 650, width: 1421, height: 300),
                                             screenSize: CGSize(width: 1440, height: 900), pointPixelScale: 2)
        XCTAssertEqual(geometry.sourceRect, CGRect(x: 0, y: 0, width: 1401, height: 250))
        XCTAssertEqual(geometry.width, 2802)
        XCTAssertEqual(geometry.height, 500)
    }

    func testLargeRecordingKeepsProportionsWithinEncoderLimits() throws {
        let geometry = try RecordingGeometry(selection: CGRect(x: 10, y: 200, width: 3000, height: 1500),
                                             screenSize: CGSize(width: 3024, height: 1800), pointPixelScale: 2)
        XCTAssertEqual(geometry.sourceRect.origin, CGPoint(x: 10, y: 100))
        XCTAssertEqual(geometry.width, 4096)
        XCTAssertEqual(geometry.height, 2048)
    }

    @MainActor
    func testToolbarCanMoveToTheSideOnASecondaryDisplay() {
        let visible = CGRect(x: -1920, y: 120, width: 1920, height: 1000)
        let region = CGRect(x: -1800, y: 120, width: 1200, height: 1000)
        let toolbar = ScreenRecordingControls.toolbarFrame(for: region, in: visible)
        XCTAssertTrue(visible.contains(toolbar))
        XCTAssertGreaterThan(toolbar.minX, region.maxX)
    }

    func testStaticCaptureKeepsItsDurationInVideoAndGIF() async throws {
        let project = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
        let folder = project.appendingPathComponent(".tmp/recording-tests-\(UUID())")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let source = folder.appendingPathComponent("capture.mp4")
        let video = folder.appendingPathComponent("saved.mp4")
        let animation = folder.appendingPathComponent("saved.gif")

        let writer = try ScreenRecordingWriter(url: source, width: 96, height: 64, onFirstFrame: {},
                                               onError: { XCTFail("\($0)") })
        var storage: CVPixelBuffer?
        XCTAssertEqual(CVPixelBufferCreate(nil, 96, 64, kCVPixelFormatType_32BGRA, nil, &storage), kCVReturnSuccess)
        let pixels = try XCTUnwrap(storage)
        XCTAssertEqual(CVPixelBufferLockBaseAddress(pixels, []), kCVReturnSuccess)
        memset(CVPixelBufferGetBaseAddress(pixels), 0xff, CVPixelBufferGetBytesPerRow(pixels) * 64)
        CVPixelBufferUnlockBaseAddress(pixels, [])
        writer.queue.sync { writer.consume(pixels, at: CMTime(value: 6000, timescale: 600)) }

        // One rendered frame models ScreenCaptureKit after the desktop stops changing.
        try await writer.finish(at: recordingClock() + CMTime(value: 1500, timescale: 600))
        try await RecordingExport.save(source, to: video, format: .mp4)
        let asset = AVURLAsset(url: video)
        let duration = try await asset.load(.duration).seconds
        XCTAssertEqual(duration, 2.5, accuracy: 0.2)

        try await RecordingExport.save(source, to: animation, format: .gif)
        let gif = try XCTUnwrap(CGImageSourceCreateWithURL(animation as CFURL, nil))
        XCTAssertTrue((24...26).contains(CGImageSourceGetCount(gif)))
        let frame = try XCTUnwrap(CGImageSourceCreateImageAtIndex(gif, 0, nil))
        XCTAssertEqual(frame.width, 96)
        XCTAssertEqual(frame.height, 64)
    }
}
