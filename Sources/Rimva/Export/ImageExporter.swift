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

enum ImageExporter {
    static func png(_ image: CGImage) throws -> Data {
        try encode(image, as: .png)
    }

    static func encode(_ image: CGImage, as type: UTType, properties: [CFString: Any] = [:]) throws -> Data {
        let data = NSMutableData()
        let error = type == .jpeg ? ExportError.jpegEncoding : .encoding
        guard let destination = CGImageDestinationCreateWithData(data, type.identifier as CFString, 1, nil) else { throw error }
        CGImageDestinationAddImage(destination, image, properties as CFDictionary)
        guard CGImageDestinationFinalize(destination) else { throw error }
        return data as Data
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

    static func save(_ image: CGImage, to url: URL) throws {
        try png(image).write(to: url, options: .atomic)
    }

    static func saveAutomatically(_ image: CGImage, in folder: URL) throws -> URL {
        try saveAutomatically(png: png(image), in: folder)
    }

    static func saveAutomatically(png data: Data, in folder: URL) throws -> URL {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        return try saveNewPNG(data, to: folder.appendingPathComponent(suggestedName()), addSuffixOnConflict: true)
    }

    @discardableResult
    static func saveNewPNG(_ data: Data, to destination: URL, addSuffixOnConflict: Bool = false) throws -> URL {
        let folder = destination.deletingLastPathComponent()
        let temporary = folder.appendingPathComponent(".rimva-export-\(UUID().uuidString)")
        do {
            try data.write(to: temporary, options: .withoutOverwriting)
        } catch let error as CocoaError {
            let path = error.code == .fileNoSuchFile ? folder.path : destination.path
            throw CocoaError(error.code, userInfo: [NSFilePathErrorKey: path, NSUnderlyingErrorKey: error])
        }
        defer { try? FileManager.default.removeItem(at: temporary) }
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
            guard addSuffixOnConflict else {
                throw CocoaError(.fileWriteFileExists, userInfo: [NSFilePathErrorKey: url.path])
            }
            url = folder.appendingPathComponent("\(name) \(suffix).png")
            suffix += 1
        }
        return url
    }

    static func read(_ url: URL) throws -> CGImage {
        try Task.checkCancellation()
        guard url.isFileURL,
              let source = CGImageSourceCreateWithURL(url as CFURL, [kCGImageSourceShouldCache: false] as CFDictionary) else {
            throw ExportError.unreadable
        }
        return try read(source, allowedTypes: [.png, .jpeg])
    }

    static func read(data: Data) throws -> CGImage {
        try Task.checkCancellation()
        guard let source = CGImageSourceCreateWithData(data as CFData, [kCGImageSourceShouldCache: false] as CFDictionary) else {
            throw ExportError.unreadable
        }
        return try read(source, allowedTypes: [.png, .jpeg, .tiff])
    }

    private static func read(_ source: CGImageSource, allowedTypes: [UTType]) throws -> CGImage {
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
        // Apply camera orientation without reducing the original pixel dimensions.
        let options: [CFString: Any] = [kCGImageSourceCreateThumbnailFromImageAlways: true,
                                       kCGImageSourceCreateThumbnailWithTransform: true,
                                       kCGImageSourceThumbnailMaxPixelSize: Int(max(width, height)),
                                       kCGImageSourceShouldCacheImmediately: true]
        guard let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else {
            throw ExportError.undecodable
        }
        try Task.checkCancellation()
        return image
    }
}
