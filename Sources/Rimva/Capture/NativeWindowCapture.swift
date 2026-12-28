import Foundation
import CoreGraphics
import ScreenCaptureKit
import RimvaCore

@MainActor
enum NativeWindowCapture {
    static func capture(of windowID: CGWindowID, includesCursor: Bool) async throws -> (image: CGImage, windowBounds: CGRect?) {
        // Resolve the ID again at confirmation: live windows may have moved or resized.
        let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: false)
        guard !content.displays.isEmpty else { throw Failure.noDisplay }
        guard let window = content.windows.first(where: { $0.windowID == windowID }) else { throw Failure.unavailable }
        return try await capture(window, includesCursor: includesCursor)
    }

    static func capture(_ window: SCWindow, includesCursor: Bool) async throws -> (image: CGImage, windowBounds: CGRect?) {
        let filter = SCContentFilter(desktopIndependentWindow: window)
        let configuration = SCStreamConfiguration()
        let scale = CGFloat(filter.pointPixelScale)
        // The native shadow lies outside contentRect. Room on the transparent canvas
        // prevents ScreenCaptureKit from shrinking the window to fit its own shadow.
        let width = ((filter.contentRect.width + 256) * scale).rounded(.up)
        let height = ((filter.contentRect.height + 256) * scale).rounded(.up)
        guard width.isFinite, height.isFinite, width > 0, height > 0,
              width <= 32_768, height <= 32_768, width * height <= 100_000_000 else {
            throw ImageRenderingError.imageTooLarge
        }
        configuration.width = Int(width)
        configuration.height = Int(height)
        configuration.scalesToFit = false
        // Keep the window at pointPixelScale so its reported frame maps to source pixels.
        configuration.captureResolution = .nominal
        configuration.ignoreShadowsSingleWindow = false
        configuration.shouldBeOpaque = false
        configuration.ignoreGlobalClipSingleWindow = true
        configuration.showsCursor = includesCursor
        if #available(macOS 14.2, *) { configuration.includeChildWindows = false }
        let image = try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: configuration)
        let windowSize = CGSize(width: (window.frame.width * scale).rounded(),
                                height: (window.frame.height * scale).rounded())
        return try await Task.detached(priority: .userInitiated) {
            try trimTransparentBorder(image, windowSize: windowSize)
        }.value
    }

    nonisolated static func trimTransparentBorder(
        _ image: CGImage, windowSize: CGSize? = nil
    ) throws -> (image: CGImage, windowBounds: CGRect?) {
        let width = image.width, height = image.height
        guard width > 0, height > 0, width <= 32_768, height <= 32_768,
              width * height <= 100_000_000 else { throw ImageRenderingError.imageTooLarge }
        // The original image supplies the output colors. Only alpha is needed to
        // measure the transparent border and the native shadow.
        var mask = [UInt8](repeating: 0, count: width * height)
        let result = try mask.withUnsafeMutableBytes { bytes -> (CGRect, CGRect?) in
            guard let context = CGContext(data: bytes.baseAddress, width: width, height: height,
                                          bitsPerComponent: 8, bytesPerRow: width,
                                          space: CGColorSpaceCreateDeviceGray(),
                                          bitmapInfo: CGImageAlphaInfo.alphaOnly.rawValue) else {
                throw ImageRenderingError.allocationFailed
            }
            context.setBlendMode(.copy)
            context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
            let pixels = bytes.bindMemory(to: UInt8.self)
            var minX = width, minY = height, maxX = -1, maxY = -1
            var columns = [Int](repeating: 0, count: windowSize == nil ? 0 : width)
            var rows = [Int](repeating: 0, count: windowSize == nil ? 0 : height)
            for y in 0..<height {
                for x in 0..<width where pixels[y * width + x] != 0 {
                    if windowSize != nil {
                        let alpha = Int(pixels[y * width + x])
                        columns[x] += alpha; rows[y] += alpha
                    }
                    minX = min(minX, x); maxX = max(maxX, x)
                    minY = min(minY, y); maxY = max(maxY, y)
                }
            }
            guard maxX >= minX, maxY >= minY else { throw Failure.unavailable }
            var bounds = CGRect(x: minX, y: minY, width: maxX - minX + 1, height: maxY - minY + 1)
            var window: CGRect?
            if let size = windowSize {
                guard size.width.isFinite, size.height.isFinite,
                      size.width >= 1, size.height >= 1,
                      size.width.rounded() == size.width, size.height.rounded() == size.height,
                      size.width <= CGFloat(width), size.height <= CGFloat(height) else { throw Failure.unavailable }
                // Fit the system-reported frame to paired alpha edges. No opacity threshold
                // is used: translucent window surfaces and the faintest shadow pixels survive.
                let x = edgeOrigin(columns, length: Int(size.width))
                let y = edgeOrigin(rows, length: Int(size.height))
                let frame = CGRect(origin: CGPoint(x: x, y: y), size: size)
                window = frame
                bounds = bounds.union(frame)
            }
            return (bounds, window)
        }
        // Crop the original pixels, including every nonzero-alpha native shadow pixel.
        guard let cropped = image.cropping(to: result.0) else { throw Failure.unavailable }
        return (cropped, result.1?.offsetBy(dx: -result.0.minX, dy: -result.0.minY))
    }

    nonisolated private static func edgeOrigin(_ sums: [Int], length: Int) -> Int {
        var prefix = [Int](repeating: 0, count: sums.count + 1)
        for index in sums.indices { prefix[index + 1] = prefix[index] + sums[index] }
        return (0...(sums.count - length)).max { left, right in
            func score(_ start: Int) -> (Int, Int) {
                let end = start + length - 1
                // Both edges must agree; a single opaque control inside a translucent
                // window must not outweigh the weaker edge on the opposite side.
                let edge = min(sums[start] - (start > 0 ? sums[start - 1] : 0),
                               sums[end] - (end + 1 < sums.count ? sums[end + 1] : 0))
                return (edge, prefix[end + 1] - prefix[start])
            }
            return score(left) < score(right)
        }!
    }

    private enum Failure: LocalizedError {
        case unavailable, noDisplay
        var errorDescription: String? {
            switch self {
            case .unavailable: L("目标窗口已关闭或无法共享，请重新选择。")
            case .noDisplay: L("无法找到可截图的显示器。请检查显示器连接后重试。")
            }
        }
    }
}
