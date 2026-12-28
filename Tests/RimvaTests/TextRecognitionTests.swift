import AppKit
import CoreText
import RimvaCore
import XCTest
@testable import Rimva

final class TextRecognitionTests: XCTestCase {
    /// Core Text draws directly into bitmap pixels, independent of display scale and AppKit focus.
    private func image(width: Int = 1_000, height: Int = 320,
                       lines: [(text: String, top: CGFloat)] = [], fontSize: CGFloat = 32) throws -> CGImage {
        let context = try XCTUnwrap(CGContext(data: nil, width: width, height: height, bitsPerComponent: 8,
                                            bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                                            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        context.setFillColor(CGColor(gray: 1, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        let font = CTFontCreateWithName("Menlo" as CFString, fontSize, nil)
        for line in lines {
            let attributes: [NSAttributedString.Key: Any] = [
                NSAttributedString.Key(kCTFontAttributeName as String): font,
                NSAttributedString.Key(kCTForegroundColorAttributeName as String): CGColor(gray: 0, alpha: 1)
            ]
            let text = CTLineCreateWithAttributedString(NSAttributedString(string: line.text, attributes: attributes))
            context.textPosition = CGPoint(x: 32, y: CGFloat(height) - line.top - fontSize)
            CTLineDraw(text, context)
        }
        return try XCTUnwrap(context.makeImage())
    }

    func testRecognizesEnglishChineseAndCodeOnSeparateLines() async throws {
        let input = try image(lines: [("Hello Rimva", 30), ("你好世界", 100), ("let count = 42", 170)])
        let result = try await TextRecognition.recognize(input)
        let lines = result.components(separatedBy: "\n")
        XCTAssertEqual(lines.count, 3, result)
        XCTAssertTrue(lines[0].contains("Hello Rimva"), result)
        XCTAssertEqual(lines[1].replacingOccurrences(of: " ", with: ""), "你好世界", result)
        XCTAssertTrue(lines[2].contains("count"), result)
        XCTAssertTrue(lines[2].contains("42"), result)
    }

    func testBlankImageReturnsEmptyText() async throws {
        let result = try await TextRecognition.recognize(image())
        XCTAssertEqual(result, "")
    }

    func testLongImagePreservesSmallTextAtBandSeamsAndRepeatedLines() async throws {
        // These small lines would be below Vision's default relative minimum height.
        // Place them across core boundaries, including an identical line in another band.
        let input = try image(width: 720, height: 4_700,
                              lines: [("First small screenshot line", 40),
                                      ("Repeated screenshot line", 1_525),
                                      ("Middle small screenshot line", 2_200),
                                      ("Repeated screenshot line", 3_065),
                                      ("Final small screenshot line", 4_620)], fontSize: 16)
        let result = try await TextRecognition.recognize(input)
        XCTAssertEqual(result.components(separatedBy: "\n"), [
            "First small screenshot line", "Repeated screenshot line", "Middle small screenshot line",
            "Repeated screenshot line", "Final small screenshot line"
        ])
    }

    func testBandSeamHandlesSplitAndWholeLinesInEitherOrder() {
        func fragment(_ text: String, _ x: Int, _ width: Int, band: Int, y: Int = 1525,
                      confidence: Float = 1) -> TextRecognition.Fragment {
            .init(text: text, rect: CGRect(x: x, y: y, width: width, height: 16), band: band,
                  confidence: confidence, verticalMargin: 240)
        }
        for first in [0, 1] {
            let pieces = [fragment("Repeated", 32, 76, band: first),
                          fragment("screenshot line", 118, 144, band: first)]
            let whole = fragment("Repeated screenshot line", 32, 230, band: 1 - first, y: 1526)
            let beside = fragment("screenshot line", 400, 144, band: first)
            let below = fragment("Repeated screenshot line", 32, 230, band: first, y: 1550)
            let candidates = first == 0 ? pieces + [whole] : [whole] + pieces
            let result = TextRecognition.mergedSeam(candidates + [beside, below])
            XCTAssertEqual(result.map(\.rect).sorted { $0.minY < $1.minY }, [beside.rect, whole.rect, below.rect])

            let misread = fragment("Repeated screenshot l1ne", 32, 230, band: 1 - first, confidence: 0.5)
            let split = TextRecognition.mergedSeam([misread] + pieces).sorted { $0.rect.minX < $1.rect.minX }
            XCTAssertEqual(split.map(\.text), ["Repeated", "screenshot line"])
        }
    }

    func testCancelledTaskDoesNotRecognize() async throws {
        let input = try image(lines: [("Cancelled text", 30)])
        let task = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try await TextRecognition.recognize(input)
        }
        do {
            _ = try await task.value
            XCTFail("A cancelled request must throw instead of producing clipboard content")
        } catch is CancellationError {
        }
    }

    func testCancellationDuringRecognitionThrows() async throws {
        let input = try image(width: 1_000, height: 12_000,
                              lines: stride(from: 30, to: 11_900, by: 60).map {
                                  ("Cancellation keeps the editor responsive", CGFloat($0))
                              })
        let task = Task { try await TextRecognition.recognize(input) }
        // A populated image gives Vision real work while the caller regains its executor.
        try await Task.sleep(for: .milliseconds(20))
        task.cancel()
        do {
            _ = try await task.value
            XCTFail("An active request must honor cancellation")
        } catch is CancellationError {
        }
    }

    func testRecognitionRenderingKeepsCropAndRedaction() async throws {
        let input = try image(lines: [("Outside crop", 30), ("Private secret", 100), ("Visible text", 170)])
        let state = EditState(crop: CGRect(x: 0, y: 80, width: 700, height: 180), annotations: [
            Annotation(kind: .redact, start: CGPoint(x: 0, y: 80), end: CGPoint(x: 600, y: 150), colorHex: "#000000")
        ])
        let style = BackgroundStyle(padding: 160, rounded: false)
        let rendered = try TextRecognition.imageForRecognition(input, state: state, style: style)
        XCTAssertEqual(rendered.width, 700)
        XCTAssertEqual(rendered.height, 180)
        let result = try await TextRecognition.recognize(rendered)
        XCTAssertEqual(result, "Visible text")
    }

    func testWindowRecognitionFreezesVisibleSourceAndOpacity() throws {
        let input = try image()
        let state = EditState(windowBounds: CGRect(x: 100, y: 50, width: 600, height: 200))
        let style = BackgroundStyle(padding: 80, rounded: true, radius: 24, contentOpacity: 0.5)
        let rendered = try TextRecognition.imageForRecognition(input, state: state, style: style)
        XCTAssertEqual(rendered.width, 600)
        XCTAssertEqual(rendered.height, 200)
        let bitmap = NSBitmapImageRep(cgImage: rendered)
        XCTAssertEqual(try XCTUnwrap(bitmap.colorAt(x: 300, y: 100)).alphaComponent, 0.5, accuracy: 1.0 / 255)
        XCTAssertEqual(try XCTUnwrap(bitmap.colorAt(x: 0, y: 0)).alphaComponent, 0)
    }

    func testWindowWithoutBackgroundKeepsItsBodyCornerClipping() throws {
        let input = try image()
        let state = EditState(windowBounds: CGRect(x: 100, y: 50, width: 600, height: 200))
        let style = BackgroundStyle(enabled: false, rounded: true, radius: 60)
        let rendered = try TextRecognition.imageForRecognition(input, state: state, style: style)
        XCTAssertEqual(rendered.width, input.width)
        XCTAssertEqual(rendered.height, input.height)
        let bitmap = NSBitmapImageRep(cgImage: rendered)
        // Native shadow margins remain in the canvas, while hidden window corners stay hidden.
        XCTAssertEqual(try XCTUnwrap(bitmap.colorAt(x: 101, y: 51)).alphaComponent, 0)
        XCTAssertEqual(try XCTUnwrap(bitmap.colorAt(x: 400, y: 150)).alphaComponent, 1)
        XCTAssertEqual(try XCTUnwrap(bitmap.colorAt(x: 20, y: 20)).alphaComponent, 1)
    }
}
