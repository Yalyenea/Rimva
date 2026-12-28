import AppKit
import ImageIO
import RimvaCore
import UniformTypeIdentifiers
import XCTest
@testable import Rimva

final class ImageInputTests: XCTestCase {
    private func fixtureDirectory() throws -> URL {
        let directory = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().appendingPathComponent(".tmp/image-input-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return directory
    }

    private func encodedImage(type: UTType = .png, width: Int = 3, height: Int = 2,
                              orientation: Int = 1) throws -> Data {
        let context = try XCTUnwrap(CGContext(data: nil, width: width, height: height, bitsPerComponent: 8,
                                            bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                                            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        context.setFillColor(CGColor(red: 1, green: 0, blue: 0, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        let data = NSMutableData()
        let destination = try XCTUnwrap(CGImageDestinationCreateWithData(data, type.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(destination, try XCTUnwrap(context.makeImage()),
                                   [kCGImagePropertyOrientation: orientation] as CFDictionary)
        XCTAssertTrue(CGImageDestinationFinalize(destination))
        return data as Data
    }

    // Alter only IHDR and its checksum. The tiny payload must be rejected from metadata,
    // before ImageIO attempts to decode the newly declared, oversized image.
    private func pngDeclaring(width: UInt32, height: UInt32) throws -> Data {
        var data = try encodedImage(width: 1, height: 1)
        func write(_ value: UInt32, at offset: Int) {
            for index in 0..<4 { data[offset + index] = UInt8((value >> (24 - index * 8)) & 0xff) }
        }
        write(width, at: 16)
        write(height, at: 20)
        var checksum = UInt32.max
        for byte in data[12..<29] {
            checksum ^= UInt32(byte)
            for _ in 0..<8 { checksum = (checksum >> 1) ^ ((checksum & 1) == 1 ? 0xedb88320 : 0) }
        }
        write(checksum ^ UInt32.max, at: 29)
        return data
    }

    private func oversizedMonochromePNG() throws -> Data {
        let width = 10_001
        let height = 10_000
        let bytesPerRow = (width + 7) / 8
        // A valid 1-bit payload covers the pixel limit with 12.5 MB of fixture memory.
        // Merely changing a tiny PNG's dimensions can make ImageIO omit all metadata.
        let provider = try XCTUnwrap(CGDataProvider(data: Data(repeating: 0, count: bytesPerRow * height) as CFData))
        let image = try XCTUnwrap(CGImage(width: width, height: height, bitsPerComponent: 1, bitsPerPixel: 1,
                                         bytesPerRow: bytesPerRow, space: CGColorSpaceCreateDeviceGray(),
                                         bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.none.rawValue),
                                         provider: provider, decode: nil, shouldInterpolate: false,
                                         intent: .defaultIntent))
        let data = NSMutableData()
        let destination = try XCTUnwrap(CGImageDestinationCreateWithData(data, UTType.png.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(destination, image, nil)
        XCTAssertTrue(CGImageDestinationFinalize(destination))
        let source = try XCTUnwrap(CGImageSourceCreateWithData(data as CFData, [kCGImageSourceShouldCache: false] as CFDictionary))
        let properties = try XCTUnwrap(CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any])
        XCTAssertEqual((properties[kCGImagePropertyPixelWidth] as? NSNumber)?.intValue, width)
        XCTAssertEqual((properties[kCGImagePropertyPixelHeight] as? NSNumber)?.intValue, height)
        return data as Data
    }

    private func assertTooLarge(_ body: () throws -> CGImage, file: StaticString = #filePath,
                                line: UInt = #line) {
        XCTAssertThrowsError(try body(), file: file, line: line) { error in
            guard case ImageRenderingError.imageTooLarge = error else {
                return XCTFail("Expected a size error, received \(error)", file: file, line: line)
            }
        }
    }

    func testClipboardReadsPNGJPEGAndTIFF() throws {
        for type in [UTType.png, .jpeg, .tiff] {
            let image = try ImageExporter.read(data: encodedImage(type: type))
            XCTAssertEqual(image.width, 3)
            XCTAssertEqual(image.height, 2)
        }
    }

    @MainActor func testDragProvidersReadInlinePixelsAndFileURLs() async throws {
        let directory = try fixtureDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = directory.appendingPathComponent("带空格 sample.png")
        try encodedImage(width: 19).write(to: file)
        let provider = NSItemProvider(object: file as NSURL)
        let droppedFile = try await ImageInput.dropped(from: provider, type: .fileURL)
        XCTAssertEqual(try droppedFile.decode().width, 19)
        for type in [UTType.png, .jpeg, .tiff] {
            let data = try encodedImage(type: type, width: 21)
            let provider = NSItemProvider(item: data as NSData, typeIdentifier: type.identifier)
            let dropped = try await ImageInput.dropped(from: provider, type: type)
            XCTAssertEqual(try dropped.decode().width, 21)
        }
    }

    func testFileImportAcceptsPNGAndJPEGButRejectsTIFF() throws {
        let directory = try fixtureDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        for type in [UTType.png, .jpeg, .tiff] {
            let url = directory.appendingPathComponent("image.\(type.preferredFilenameExtension!)")
            try encodedImage(type: type).write(to: url)
            if type == .tiff {
                XCTAssertThrowsError(try ImageExporter.read(url))
            } else {
                let image = try ImageExporter.read(url)
                XCTAssertEqual(image.width, 3)
                XCTAssertEqual(image.height, 2)
            }
        }
    }

    func testJPEGOrientationKeepsAllOriginalPixels() throws {
        let directory = try fixtureDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("rotated.jpg")
        try encodedImage(type: .jpeg, orientation: 6).write(to: url)
        let image = try ImageExporter.read(url)
        XCTAssertEqual(image.width, 2)
        XCTAssertEqual(image.height, 3)
    }

    func testOversizedMetadataIsRejectedBeforeDecoding() throws {
        assertTooLarge { try ImageExporter.read(data: pngDeclaring(width: 32_769, height: 1)) }
        assertTooLarge { try ImageExporter.read(data: oversizedMonochromePNG()) }
        XCTAssertThrowsError(try ImageExporter.read(data: pngDeclaring(width: .max, height: .max)))
    }

    func testFileImportUsesTheSameMetadataLimit() throws {
        let directory = try fixtureDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("oversized.png")
        try pngDeclaring(width: 32_769, height: 1).write(to: url)
        assertTooLarge { try ImageExporter.read(url) }
    }

    func testAcceptsRendererMaximumEdgeAndScrollingCaptureHeight() throws {
        for height in [30_000, 32_768] {
            let image = try ImageExporter.read(data: encodedImage(width: 1, height: height))
            XCTAssertEqual(image.width, 1)
            XCTAssertEqual(image.height, height)
        }
    }

    func testInvalidClipboardDataIsRejected() {
        XCTAssertThrowsError(try ImageExporter.read(data: Data("not an image".utf8)))
    }

    func testExportPreservesAlphaAndTheOriginalOnFailedReplacement() throws {
        let directory = try fixtureDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let target = directory.appendingPathComponent("透明.png")
        let context = try XCTUnwrap(CGContext(data: nil, width: 13, height: 17, bitsPerComponent: 8,
                                             bytesPerRow: 0, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                             bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        context.setFillColor(CGColor(red: 1, green: 0, blue: 0, alpha: 0.5))
        context.fill(CGRect(x: 1, y: 2, width: 8, height: 9))
        let source = try XCTUnwrap(context.makeImage())
        try ImageExporter.save(source, to: target)
        let encoded = try Data(contentsOf: target)
        XCTAssertEqual(encoded, try ImageExporter.png(source))
        let imported = try ImageExporter.read(target)
        XCTAssertEqual(try ImageExporter.png(imported), encoded)

        // A folder can take the chosen name while a large image is being encoded.
        let conflict = directory.appendingPathComponent("taken.png", isDirectory: true)
        try FileManager.default.createDirectory(at: conflict, withIntermediateDirectories: false)
        let original = conflict.appendingPathComponent("original.png")
        try encoded.write(to: original)
        XCTAssertThrowsError(try ImageExporter.save(source, to: conflict))
        XCTAssertEqual(try Data(contentsOf: original), encoded)
        XCTAssertEqual(Set(try FileManager.default.contentsOfDirectory(atPath: directory.path)), ["透明.png", "taken.png"])
    }

    func testCancelledDecodeDoesNotStart() async throws {
        let data = try encodedImage()
        let task = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try ImageExporter.read(data: data)
        }
        do {
            _ = try await task.value
            XCTFail("Cancelled input should not decode")
        } catch is CancellationError {
        }
    }

    func testConcurrentAutomaticSavesPreserveEveryCapture() async throws {
        let directory = try fixtureDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let outputs = try await withThrowingTaskGroup(of: (URL, Data).self) { group in
            for index in 0..<24 {
                let data = Data("capture \(index)".utf8)
                group.addTask {
                    (try ImageExporter.saveAutomatically(png: data, in: directory), data)
                }
            }
            var outputs: [(URL, Data)] = []
            for try await output in group { outputs.append(output) }
            return outputs
        }
        XCTAssertEqual(Set(outputs.map(\.0)).count, 24)
        for (url, expected) in outputs { XCTAssertEqual(try Data(contentsOf: url), expected) }
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: directory.path).count, 24,
                       "Temporary exports should be removed after publication")
    }
}
