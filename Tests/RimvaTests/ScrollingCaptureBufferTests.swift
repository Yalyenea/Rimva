import CoreGraphics
import CoreVideo
import Foundation
import XCTest
@testable import Rimva

final class ScrollingCaptureBufferTests: XCTestCase {
    func testInitialFramesReplaceTheReferenceUntilScrollingStarts() async throws {
        let buffer = ScrollCaptureBuffer(onUpdate: { update in
            XCTAssertNotEqual(update.result, .noOverlap)
        }, onError: { error in XCTFail("\(error)") })
        let first = try frame(offset: 0)
        let latest = try frame(offset: 300)
        buffer.queue.sync {
            buffer.consume(first)
            buffer.consume(latest)
        }

        let image = try await buffer.finish()
        XCTAssertEqual(image.height, 96)
        try assertDocument(image, offset: 300)
    }

    func testVisualScrollBeforeInputCallbackKeepsTheFirstScreen() async throws {
        let buffer = ScrollCaptureBuffer(onUpdate: { _ in }, onError: { error in XCTFail("\(error)") })
        let first = try frame(offset: 0)
        let scrolled = try frame(offset: 24)
        let unrelated = try frame(offset: 800)
        buffer.queue.sync {
            buffer.consume(first)
            buffer.consume(scrolled)
            buffer.consume(unrelated)
        }
        let image = try await buffer.finish()
        XCTAssertEqual(image.height, 120)
        try assertDocument(image, offset: 0)
    }

    func testFirstScrollFailureDoesNotReplaceTheFirstScreen() async throws {
        let buffer = ScrollCaptureBuffer(onUpdate: { _ in }, onError: { error in XCTFail("\(error)") })
        let first = try frame(offset: 0)
        let unrelated = try frame(offset: 800)
        buffer.queue.sync { buffer.consume(first) }
        buffer.beginScrolling()
        buffer.queue.sync { buffer.consume(unrelated) }
        let image = try await buffer.finish()
        XCTAssertEqual(image.height, 96)
        try assertDocument(image, offset: 0)
    }

    func testScrollingAppendsAndUnrelatedFramesDoNotReplaceReference() async throws {
        let buffer = ScrollCaptureBuffer(onUpdate: { _ in }, onError: { _ in })
        let first = try frame(offset: 0)
        let latest = try frame(offset: 300)
        let next = try frame(offset: 324)
        let unrelated = try frame(offset: 800)
        let resumed = try frame(offset: 350)
        buffer.queue.sync {
            buffer.consume(first)
            buffer.consume(latest)
        }
        // beginScrolling is enqueued on the same serial queue as stream frames.
        buffer.beginScrolling()
        buffer.queue.sync {
            buffer.consume(next)
            buffer.consume(unrelated)
            buffer.consume(resumed)
        }

        let image = try await buffer.finish()
        XCTAssertEqual(image.height, 146)
        try assertDocument(image, offset: 300)
    }

    private func frame(offset: Int) throws -> CVPixelBuffer {
        var result: CVPixelBuffer?
        XCTAssertEqual(CVPixelBufferCreate(kCFAllocatorDefault, 64, 96, kCVPixelFormatType_32BGRA,
                                           nil, &result), kCVReturnSuccess)
        let buffer = try XCTUnwrap(result)
        XCTAssertEqual(CVPixelBufferLockBaseAddress(buffer, []), kCVReturnSuccess)
        defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
        let base = try XCTUnwrap(CVPixelBufferGetBaseAddress(buffer)).assumingMemoryBound(to: UInt8.self)
        let stride = CVPixelBufferGetBytesPerRow(buffer)
        for y in 0..<96 {
            for x in 0..<64 {
                let pixel = documentPixel(x, y + offset)
                let index = y * stride + x * 4
                base[index] = pixel[2]
                base[index + 1] = pixel[1]
                base[index + 2] = pixel[0]
                base[index + 3] = 255
            }
        }
        return buffer
    }

    private func documentPixel(_ x: Int, _ y: Int) -> [UInt8] {
        // Stable, distinctive rows make unrelated frames and valid seams unambiguous.
        var value = UInt32(x) &* 0x9E37_79B1 &+ UInt32(y) &* 0x85EB_CA77 &+ 17
        value = (value ^ (value >> 16)) &* 0x7FEB_352D
        value = (value ^ (value >> 15)) &* 0x846C_A68B
        value ^= value >> 16
        return [UInt8(truncatingIfNeeded: value), UInt8(truncatingIfNeeded: value >> 8),
                UInt8(truncatingIfNeeded: value >> 16), 255]
    }

    private func assertDocument(_ image: CGImage, offset: Int, file: StaticString = #filePath,
                                line: UInt = #line) throws {
        let data = try XCTUnwrap(image.dataProvider?.data) as Data
        for y in 0..<image.height {
            for x in 0..<image.width {
                let index = y * image.bytesPerRow + x * 4
                XCTAssertEqual(Array(data[index..<(index + 4)]), documentPixel(x, offset + y),
                               "Unexpected pixel at \(x), \(y)", file: file, line: line)
            }
        }
    }
}
