import AppKit
import Darwin
import ImageIO
import RimvaCore
import UniformTypeIdentifiers

enum ExportError: LocalizedError {
    case encoding, jpegEncoding, clipboard, unreadable, undecodable
    var errorDescription: String? {
        switch self {
        case .encoding: L("无法生成 PNG 图片。")
        case .jpegEncoding: L("无法生成 JPEG 图片。")
        case .clipboard: L("剪贴板暂时不可用，请重试。")
        case .unreadable: L("无法读取这张图片，请选择 PNG 或 JPEG。")
        case .undecodable: L("无法解码这张图片。")
        }
    }
}

enum ImageInput: Sendable {
    case file(URL), data(Data)

    static let dropTypes: [UTType] = [.fileURL, .png, .jpeg, .tiff]

    @MainActor static func dropped(from provider: NSItemProvider, type: UTType) async throws -> ImageInput {
        let data: Data = try await withCheckedThrowingContinuation { continuation in
            provider.loadDataRepresentation(forTypeIdentifier: type.identifier) { data, error in
                if let data { continuation.resume(returning: data) }
                else { continuation.resume(throwing: error ?? ExportError.unreadable) }
            }
        }
        guard type == .fileURL else { return .data(data) }
        guard let url = URL(dataRepresentation: data, relativeTo: nil), url.isFileURL else { throw ExportError.unreadable }
        return .file(url)
    }

    func decode() throws -> CGImage {
        switch self {
        case .file(let url): return try ImageExporter.read(url)
        case .data(let data): return try ImageExporter.read(data: data)
        }
    }
}

enum ImageExporter {
    static func png(_ image: CGImage) throws -> Data {
        try encode(image, as: .png)
    }

    static func encode(_ image: CGImage, as type: UTType, properties: [CFString: Any] = [:]) throws -> Data {
        let data = NSMutableData()
        let destination = CGImageDestinationCreateWithData(data, type.identifier as CFString, 1, nil)
        try write(image, to: destination, properties: properties, error: type == .jpeg ? .jpegEncoding : .encoding)
        return data as Data
    }

    private static func write(_ image: CGImage, to destination: CGImageDestination?,
                              properties: [CFString: Any] = [:], error: ExportError = .encoding) throws {
        guard let destination else { throw error }
        CGImageDestinationAddImage(destination, image, properties as CFDictionary)
        guard CGImageDestinationFinalize(destination) else { throw error }
    }

    @MainActor static func copy(_ image: CGImage) throws {
        try copy(ClipboardImage.make(image, quality: nil))
    }

    @MainActor @discardableResult
    static func copy(_ output: ClipboardImage, fileURL: URL? = nil, to board: NSPasteboard = .general,
                     ifUnchangedSince version: Int? = nil) throws -> Bool {
        let item = NSPasteboardItem()
        guard item.setData(output.data, forType: output.type) else { throw ExportError.clipboard }
        if let fileURL, fileURL.isFileURL {
            guard item.setString(fileURL.absoluteString, forType: ClipboardImage.fileURLType) else { throw ExportError.clipboard }
        }
        if let version, board.changeCount != version { return false }
        board.clearContents()
        guard board.writeObjects([item]) else { throw ExportError.clipboard }
        return true
    }

    // The saved snapshot can still be stale if another app replaced the image on disk.
    static func matchingFile(_ url: URL?, png: Data) -> URL? {
        guard let url, url.isFileURL,
              let values = try? url.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey]),
              values.isRegularFile == true, values.fileSize == png.count,
              let data = try? Data(contentsOf: url, options: .mappedIfSafe), data == png else { return nil }
        return url
    }

    @MainActor static func copy(text: String) throws {
        NSPasteboard.general.clearContents()
        guard NSPasteboard.general.setString(text, forType: .string) else { throw ExportError.clipboard }
    }

    static func suggestedName() -> String {
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd HH.mm.ss"
        return "Rimva \(formatter.string(from: Date())).png"
    }

    private enum Conflict { case replace, fail, addSuffix }

    static func save(_ image: CGImage, to url: URL, overwrite: Bool = true) throws {
        try savePNG(to: url, onConflict: overwrite ? .replace : .fail) { try writePNG(image, to: $0) }
    }

    // File-only exports can encode directly to disk. Publish only a finalized PNG.
    private static func writePNG(_ image: CGImage, to url: URL) throws {
        try write(image, to: CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil))
    }

    static func saveAutomatically(_ image: CGImage, in folder: URL) throws -> URL {
        try savePNG(to: folder.appendingPathComponent(suggestedName()), onConflict: .addSuffix) {
            try writePNG(image, to: $0)
        }
    }

    static func saveAutomatically(png data: Data, in folder: URL) throws -> URL {
        try savePNG(to: folder.appendingPathComponent(suggestedName()), onConflict: .addSuffix) {
            try data.write(to: $0, options: .withoutOverwriting)
        }
    }

    @discardableResult
    private static func savePNG(to destination: URL, onConflict: Conflict, write: (URL) throws -> Void) throws -> URL {
        let manager = FileManager.default
        let folder = destination.deletingLastPathComponent()
        if onConflict == .addSuffix {
            try manager.createDirectory(at: folder, withIntermediateDirectories: true)
        } else {
            _ = try folder.checkResourceIsReachable()
        }
        let temporary = folder.appendingPathComponent(".rimva-export-\(UUID().uuidString)")
        defer { try? manager.removeItem(at: temporary) }
        do {
            try write(temporary)
        } catch let error as CocoaError {
            let path = error.code == .fileNoSuchFile ? folder.path : destination.path
            throw CocoaError(error.code, userInfo: [NSFilePathErrorKey: path, NSUnderlyingErrorKey: error])
        }
        var directory: ObjCBool = false
        if onConflict == .replace, manager.fileExists(atPath: destination.path, isDirectory: &directory) {
            guard !directory.boolValue else { throw CocoaError(.fileWriteFileExists) }
            _ = try manager.replaceItemAt(destination, withItemAt: temporary)
            return destination
        }
        let name = destination.deletingPathExtension().lastPathComponent
        var url = destination
        var suffix = 2
        // Publish complete bytes atomically, refusing a concurrent capture's destination.
        // Foundation's atomic and withoutOverwriting options cannot be combined.
        while renamex_np(temporary.path, url.path, UInt32(RENAME_EXCL)) != 0 {
            let error = errno
            guard error == EEXIST else {
                throw NSError(domain: NSPOSIXErrorDomain, code: Int(error), userInfo: [NSFilePathErrorKey: url.path])
            }
            guard onConflict == .addSuffix else {
                throw CocoaError(.fileWriteFileExists, userInfo: [NSFilePathErrorKey: url.path])
            }
            url = folder.appendingPathComponent("\(name) \(suffix).png")
            suffix += 1
        }
        return url
    }

    static func read(_ url: URL) throws -> CGImage {
        try readFile(url, maximum: nil).image
    }

    static func read(data: Data) throws -> CGImage {
        try Task.checkCancellation()
        guard let source = CGImageSourceCreateWithData(data as CFData, [kCGImageSourceShouldCache: false] as CFDictionary) else {
            throw ExportError.unreadable
        }
        return try decode(source, allowedTypes: [.png, .jpeg, .tiff]).image
    }

    static func readFile(_ url: URL, maximum: Int?) throws -> (image: CGImage, size: CGSize) {
        try Task.checkCancellation()
        guard url.isFileURL,
              let source = CGImageSourceCreateWithURL(url as CFURL, [kCGImageSourceShouldCache: false] as CFDictionary) else {
            throw ExportError.unreadable
        }
        return try decode(source, allowedTypes: [.png, .jpeg], maximum: maximum)
    }

    private static func decode(_ source: CGImageSource, allowedTypes: [UTType], maximum: Int? = nil) throws
        -> (image: CGImage, size: CGSize) {
        try Task.checkCancellation()
        guard let type = CGImageSourceGetType(source),
              let contentType = UTType(type as String),
              allowedTypes.contains(where: { contentType.conforms(to: $0) }) else {
            throw ExportError.unreadable
        }
        guard let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = (properties[kCGImagePropertyPixelWidth] as? NSNumber)?.doubleValue,
              let height = (properties[kCGImagePropertyPixelHeight] as? NSNumber)?.doubleValue,
              let depth = (properties[kCGImagePropertyDepth] as? NSNumber)?.doubleValue,
              width.isFinite, height.isFinite, depth.isFinite,
              width > 0, height > 0, depth > 0,
              width.rounded(.down) == width, height.rounded(.down) == height,
              depth.rounded(.down) == depth else { throw ExportError.undecodable }
        // Match the renderer's limits before decoding, including our tallest scrolling captures.
        guard width <= 32_768, height <= 32_768, depth <= 32 else { throw ImageRenderingError.imageTooLarge }
        let (pixels, pixelOverflow) = Int(width).multipliedReportingOverflow(by: Int(height))
        // Budget for four channels, retaining support for full-size 16-bit PNG/TIFF inputs.
        let bytesPerPixel = max(1, Int(ceil(depth / 8))) * 4
        let (decodedBytes, byteOverflow) = pixels.multipliedReportingOverflow(by: bytesPerPixel)
        guard !pixelOverflow, !byteOverflow, pixels <= 100_000_000, decodedBytes <= 800_000_000 else {
            throw ImageRenderingError.imageTooLarge
        }
        try Task.checkCancellation()
        let fullSize = Int(max(width, height))
        let orientation = (properties[kCGImagePropertyOrientation] as? NSNumber)?.intValue ?? 1
        let size = (5...8).contains(orientation) ? CGSize(width: height, height: width) : CGSize(width: width, height: height)
        // A full-size thumbnail can allocate an extra image and leave the canvas
        // converting its pixel format on every draw. Decode upright RGB inputs once.
        if maximum == nil, orientation == 1, depth == 8,
           properties[kCGImagePropertyColorModel] as? String == kCGImagePropertyColorModelRGB as String {
            guard let original = CGImageSourceCreateImageAtIndex(source, 0, nil),
                  let space = original.colorSpace, space.model == .rgb else { throw ExportError.undecodable }
            guard let context = CGContext(data: nil, width: original.width, height: original.height,
                                          bitsPerComponent: 8, bytesPerRow: 0, space: space,
                                          bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else {
                throw ImageRenderingError.allocationFailed
            }
            context.setBlendMode(.copy)
            context.draw(original, in: CGRect(origin: .zero, size: size))
            try Task.checkCancellation()
            guard CGImageSourceGetStatusAtIndex(source, 0) == .statusComplete,
                  let image = context.makeImage() else { throw ExportError.undecodable }
            return (image, size)
        }
        let options: [CFString: Any] = [kCGImageSourceCreateThumbnailFromImageAlways: true,
                                       kCGImageSourceCreateThumbnailWithTransform: true,
                                       kCGImageSourceThumbnailMaxPixelSize: min(maximum ?? fullSize, fullSize),
                                       kCGImageSourceShouldCacheImmediately: true]
        guard let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else {
            throw ExportError.undecodable
        }
        try Task.checkCancellation()
        return (image, size)
    }
}
