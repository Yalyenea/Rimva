import AppKit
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

    func testGIFKeepsFinalChangeAndCancelledExportAllowsRetry() async throws {
        let project = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
        let folder = project.appendingPathComponent(".tmp/recording-tests-\(UUID())")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let video = folder.appendingPathComponent("source.mp4")
        let destination = folder.appendingPathComponent("result.gif")
        let writer = try ScreenRecordingWriter(url: video, width: 96, height: 64, onFirstFrame: {},
                                               onError: { XCTFail("\($0)") })
        for (time, color) in [(0, UInt32(0xffff0000)), (465, 0xff0000ff)] {
            var storage: CVPixelBuffer?
            XCTAssertEqual(CVPixelBufferCreate(nil, 96, 64, kCVPixelFormatType_32BGRA, nil, &storage), kCVReturnSuccess)
            let buffer = try XCTUnwrap(storage)
            XCTAssertEqual(CVPixelBufferLockBaseAddress(buffer, []), kCVReturnSuccess)
            let count = CVPixelBufferGetBytesPerRow(buffer) * 64 / 4
            let pixels = try XCTUnwrap(CVPixelBufferGetBaseAddress(buffer)).assumingMemoryBound(to: UInt32.self)
            pixels.initialize(repeating: color, count: count)
            CVPixelBufferUnlockBaseAddress(buffer, [])
            writer.queue.sync { writer.consume(buffer, at: CMTime(value: Int64(time), timescale: 1000)) }
        }
        try await writer.finish(at: recordingClock() + CMTime(value: 500, timescale: 1000))
        let existing = Data("previous file".utf8)
        try existing.write(to: destination)
        let export = Task {
            try await RecordingExport.save(video, to: destination, format: .gif) { fraction in
                if fraction > 0 { withUnsafeCurrentTask { $0?.cancel() } }
            }
        }
        do { try await export.value; XCTFail("A cancelled export must not replace the destination") }
        catch is CancellationError {}
        XCTAssertEqual(try Data(contentsOf: destination), existing)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: folder.path).sorted(), ["result.gif", "source.mp4"])
        try await RecordingExport.save(video, to: destination, format: .gif)
        let gif = try XCTUnwrap(CGImageSourceCreateWithURL(destination as CFURL, nil))
        let count = CGImageSourceGetCount(gif)
        XCTAssertGreaterThan(count, 1)
        func color(at index: Int) throws -> NSColor {
            let image = try XCTUnwrap(CGImageSourceCreateImageAtIndex(gif, index, nil))
            return try XCTUnwrap(NSBitmapImageRep(cgImage: image).colorAt(x: 50, y: 30)?.usingColorSpace(.sRGB))
        }
        XCTAssertGreaterThan(try color(at: 0).redComponent, 0.9)
        XCTAssertGreaterThan(try color(at: count - 1).blueComponent, 0.9)
        var total = 0.0
        for index in 0..<count {
            let properties = try XCTUnwrap(CGImageSourceCopyPropertiesAtIndex(gif, index, nil) as? [CFString: Any])
            let metadata = try XCTUnwrap(properties[kCGImagePropertyGIFDictionary] as? [CFString: Any])
            total += try XCTUnwrap(metadata[kCGImagePropertyGIFUnclampedDelayTime] as? Double)
        }
        let duration = try await AVURLAsset(url: video).load(.duration)
        XCTAssertEqual(total, duration.seconds, accuracy: 0.011)
    }
}
