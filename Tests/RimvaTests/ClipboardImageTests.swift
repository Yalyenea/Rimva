import AppKit
import RimvaCore
import XCTest
@testable import Rimva

final class ClipboardImageTests: XCTestCase {
    @MainActor func testSavedCopyPublishesOneItemWithoutReplacingNewerClipboardContents() throws {
        let board = NSPasteboard(name: .init("Rimva.ClipboardImageTests.\(UUID())"))
        defer { board.releaseGlobally() }
        let folder = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().appendingPathComponent(".tmp/Rimva 截图 #\(UUID())")
        defer { try? FileManager.default.removeItem(at: folder) }
        let image = try XCTUnwrap(SampleImage.make())
        let png = try ImageExporter.png(image)
        let url = try ImageExporter.saveAutomatically(png: png, in: folder)
        XCTAssertEqual(ImageExporter.matchingFile(url, png: try ImageExporter.png(image)), url)
        let output = try ClipboardImage.make(image, quality: .small, originalPNG: png)
        XCTAssertTrue(try ImageExporter.copy(output, fileURL: url, to: board, ifUnchangedSince: board.changeCount))
        XCTAssertEqual(board.pasteboardItems?.count, 1)
        let item = try XCTUnwrap(board.pasteboardItems?.first)
        XCTAssertEqual(item.data(forType: output.type), output.data)
        XCTAssertEqual(item.string(forType: .init("app.rimva.image-file-url")), url.absoluteString)
        XCTAssertFalse(item.types.contains(.fileURL))

        let version = board.changeCount
        board.clearContents()
        board.setString("newer", forType: .string)
        XCTAssertFalse(try ImageExporter.copy(output, fileURL: url, to: board, ifUnchangedSince: version))
        XCTAssertEqual(board.string(forType: .string), "newer")

        try Data(repeating: 0, count: png.count).write(to: url)
        let source = ImageExporter.matchingFile(url, png: png)
        XCTAssertNil(source)
        try ImageExporter.copy(output, fileURL: source, to: board)
        XCTAssertNil(board.string(forType: ClipboardImage.fileURLType))
        XCTAssertEqual(board.data(forType: output.type), output.data)
    }

    func testLongCapturePreservesWidthAndSmallCapturesStayLossless() throws {
        let context = try XCTUnwrap(CGContext(data: nil, width: 1440, height: 3600, bitsPerComponent: 8,
                                            bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                                            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        context.setFillColor(CGColor.white)
        context.fill(CGRect(x: 0, y: 0, width: 1440, height: 3600))
        let source = try XCTUnwrap(context.makeImage())
        let small = try ClipboardImage.make(source, quality: .small)
        XCTAssertEqual(small.width, 1280)
        XCTAssertEqual(small.height, 3200)
        let balanced = try ClipboardImage.make(source, quality: .balanced)
        XCTAssertEqual(balanced.width, 1440)
        XCTAssertEqual(balanced.height, 3600)
        XCTAssertEqual(balanced.type, .png)
    }

    func testResamplingHighContrastEdgesNeverIncreasesClipboardSize() throws {
        let context = try XCTUnwrap(CGContext(data: nil, width: 1976, height: 700, bitsPerComponent: 8,
                                            bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                                            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        context.setFillColor(CGColor.black)
        for x in stride(from: 0, to: 1976, by: 4) {
            context.fill(CGRect(x: x, y: 0, width: 2, height: 700))
        }
        let image = try XCTUnwrap(context.makeImage())
        let original = try ImageExporter.png(image)
        let output = try ClipboardImage.make(image, quality: .balanced)
        XCTAssertLessThanOrEqual(output.data.count, original.count)
        XCTAssertEqual(output.compressed, output.data.count < original.count)
        XCTAssertEqual(output.type, .png)
    }

    func testOpaqueImageCanUseJPEGButTransparentCornersSurvive() throws {
        let source = try XCTUnwrap(SampleImage.make())
        var style = BackgroundStyle(preset: .irisAbstract, padding: 64)
        let opaque = try ClipboardImage.make(ImageRenderer.render(image: source, state: EditState(), style: style), quality: .high)
        XCTAssertEqual(opaque.type, ClipboardImage.jpeg)
        XCTAssertEqual(try ImageExporter.read(data: opaque.data).width, source.width + 128)
        style.backgroundRadius = 24
        let rounded = try ClipboardImage.make(ImageRenderer.render(image: source, state: EditState(), style: style), quality: .small)
        XCTAssertEqual(rounded.type, .png)
        let bitmap = try XCTUnwrap(NSBitmapImageRep(data: rounded.data))
        XCTAssertEqual(bitmap.pixelsWide, 1280)
        XCTAssertEqual(bitmap.colorAt(x: 0, y: 0)?.alphaComponent, 0)
        XCTAssertEqual(bitmap.colorAt(x: 640, y: 400)?.alphaComponent, 1)
    }
}
