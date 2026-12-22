import AppKit
import ImageIO
import RimvaCore
import UniformTypeIdentifiers

enum CopyQuality: String, CaseIterable {
    case high, balanced, small

    var title: String {
        switch self {
        case .high: L("高清")
        case .balanced: L("均衡")
        case .small: L("小巧")
        }
    }

    var maximumEdge: Int {
        switch self {
        case .high: 2560
        case .balanced: 1920
        case .small: 1280
        }
    }

    var jpegQuality: Double {
        switch self {
        case .high: 0.90
        case .balanced: 0.82
        case .small: 0.70
        }
    }
}

struct ClipboardImage {
    static let jpeg = NSPasteboard.PasteboardType(UTType.jpeg.identifier)
    // Keep image pastes as PNG/JPEG. A public.file-url representation would turn them into file pastes.
    static let fileURLType = NSPasteboard.PasteboardType("app.rimva.image-file-url")
    let data: Data
    let type: NSPasteboard.PasteboardType
    let width: Int
    let height: Int
    let compressed: Bool

    private init(_ data: Data, type: NSPasteboard.PasteboardType, image: CGImage, compressed: Bool) {
        self.data = data
        self.type = type
        width = image.width
        height = image.height
        self.compressed = compressed
    }

    func message(includeDimensions: Bool = true) -> String {
        let size = ByteCountFormatter.string(fromByteCount: Int64(data.count), countStyle: .file)
        let detail = includeDimensions ? "\(width) × \(height) · \(size)" : size
        return compressed ? L("已压缩复制 · %@", detail) : L("已复制原图 · %@", detail)
    }

    static func make(_ image: CGImage, quality: CopyQuality?, originalPNG: Data? = nil) throws -> ClipboardImage {
        let original = try ClipboardImage(originalPNG ?? ImageExporter.png(image), type: .png, image: image, compressed: false)
        guard let quality else { return original }
        let resized = try downsample(image, maximumEdge: quality.maximumEdge)
        let candidate = resized ?? image
        // Resampling sharp edges can increase PNG size, especially on transparent captures.
        var best = original
        if let resized {
            let png = try ImageExporter.png(resized)
            if png.count < best.data.count {
                best = ClipboardImage(png, type: .png, image: resized, compressed: true)
            }
        }
        guard best.data.count >= 200_000, try isOpaque(candidate) else { return best }
        let jpeg = try ImageExporter.encode(candidate, as: .jpeg, properties: [
            kCGImageDestinationLossyCompressionQuality: quality.jpegQuality
        ])
        // Keep sharp text unless JPEG saves at least 15% over the smaller PNG.
        guard jpeg.count * 100 <= best.data.count * 85 else { return best }
        return ClipboardImage(jpeg, type: Self.jpeg, image: candidate, compressed: true)
    }

    private static func downsample(_ image: CGImage, maximumEdge: Int) throws -> CGImage? {
        // Constrain tall captures by width so adding rows never shrinks their text.
        let edge = image.height >= image.width * 2 ? image.width : max(image.width, image.height)
        guard edge > maximumEdge else { return nil }
        let scale = CGFloat(maximumEdge) / CGFloat(edge)
        let width = max(1, Int((CGFloat(image.width) * scale).rounded()))
        let height = max(1, Int((CGFloat(image.height) * scale).rounded()))
        guard let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8,
                                      bytesPerRow: 0, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else {
            throw ImageRenderingError.allocationFailed
        }
        context.interpolationQuality = .high
        context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        guard let output = context.makeImage() else { throw ImageRenderingError.allocationFailed }
        return output
    }

    private static func isOpaque(_ image: CGImage) throws -> Bool {
        // Inspect actual alpha, independent of channel order or bit depth in imported images.
        guard let mask = CGContext(data: nil, width: image.width, height: image.height, bitsPerComponent: 8,
                                   bytesPerRow: image.width, space: CGColorSpaceCreateDeviceGray(),
                                   bitmapInfo: CGImageAlphaInfo.alphaOnly.rawValue),
              let bytes = mask.data else { throw ImageRenderingError.allocationFailed }
        mask.setBlendMode(.copy)
        mask.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
        let alpha = UnsafeRawBufferPointer(start: bytes, count: image.width * image.height)
        return withExtendedLifetime(mask) { alpha.allSatisfy { $0 == 255 } }
    }
}
