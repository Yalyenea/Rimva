import Accelerate
import CoreGraphics
import CoreVideo
import Foundation

public enum ScrollingAppendResult: Equatable {
    case appended(pixels: Int)
    case unchanged
    case noOverlap
    case limitReached
}

public enum ScrollingStitchingError: LocalizedError {
    case invalidDimensions
    case mismatchedDimensions
    case imageTooLarge
    case allocationFailed
    case invalidPixelBuffer

    public var errorDescription: String? {
        switch self {
        case .invalidDimensions: L("长截图的选区尺寸无效。")
        case .mismatchedDimensions: L("截图尺寸发生变化，请重新开始长截图。")
        case .imageTooLarge: L("长截图已达到尺寸上限，请缩小选区。")
        case .allocationFailed: L("无法生成长截图，内存可能不足。")
        case .invalidPixelBuffer: L("无法读取画面，请重新开始长截图。")
        }
    }
}

/// Joins complete frames from a manually scrolled, fixed-size capture region.
public struct ScrollingStitcher {
    public let width: Int
    public private(set) var height: Int
    public private(set) var frameCount: Int = 1
    /// First accepted row in the latest frame, excluding any stationary footer.
    public private(set) var lastAppendStart: Int?

    private static let maximumWidth = 16_000
    private static let maximumHeight = 30_000
    private static let maximumPixels = 80_000_000
    private var previous: Raster
    private var strips: [Strip]

    public init(first: CGImage) throws {
        try Self.validate(first)
        self.init(raster: try Raster(first))
    }

    /// The capture stream must provide sRGB, premultiplied 32BGRA pixels.
    public init(firstPixelBuffer: CVPixelBuffer) throws {
        self.init(raster: try Raster(firstPixelBuffer))
    }

    private init(raster: Raster) {
        width = raster.width
        height = raster.height
        previous = raster
        strips = [Strip(bytes: raster.bytes, height: raster.height)]
    }

    public mutating func append(_ frame: CGImage) throws -> ScrollingAppendResult {
        guard frame.width == width, frame.height == previous.height else {
            throw ScrollingStitchingError.mismatchedDimensions
        }
        return try append(raster: Raster(frame))
    }

    /// Copies the locked stream buffer once; no image rendering participates.
    public mutating func append(pixelBuffer: CVPixelBuffer) throws -> ScrollingAppendResult {
        guard CVPixelBufferGetWidth(pixelBuffer) == width,
              CVPixelBufferGetHeight(pixelBuffer) == previous.height else {
            throw ScrollingStitchingError.mismatchedDimensions
        }
        return try append(raster: Raster(pixelBuffer))
    }

    private mutating func append(raster: Raster) throws -> ScrollingAppendResult {
        var next = raster
        if Self.equivalent(previous, next) { return .unchanged }
        guard height < Self.maximumHeight, height < Self.maximumPixels / width else { return .limitReached }
        // Static frames need no search summaries. Build them only for overlap
        // detection, then retain the accepted frame's summary.
        previous.prepareSamples()
        next.prepareSamples()
        guard let match = Self.overlap(previous, next), match.offset > 0 else { return .noOverlap }
        guard match.offset <= Self.maximumHeight - height,
              match.offset <= Self.maximumPixels / width - height else { return .limitReached }

        // Replace the stationary footer so it appears only at the final bottom edge.
        // All allocations finish before the accepted image or reference frame changes.
        let start = next.height - match.footer - match.offset
        let addition = try Self.copyRows(next.bytes, start: start, count: match.offset, width: width)
        let footer = match.footer > 0
            ? try Self.copyRows(next.bytes, start: next.height - match.footer, count: match.footer, width: width) : nil
        var firstRemoved = strips.count
        var kept: Strip?
        var remaining = match.footer
        while remaining > 0, firstRemoved > 0 {
            firstRemoved -= 1
            let last = strips[firstRemoved]
            if last.height > remaining {
                let rows = last.height - remaining
                kept = Strip(bytes: try Self.copyRows(last.bytes, start: 0, count: rows, width: width), height: rows)
                remaining = 0
            } else {
                remaining -= last.height
            }
        }
        strips.removeSubrange(firstRemoved..<strips.count)
        if let kept { strips.append(kept) }
        // Keep the footer separate so the next append removes it without
        // copying the preceding body or retaining a full frame per new strip.
        strips.append(Strip(bytes: addition, height: match.offset))
        if let footer { strips.append(Strip(bytes: footer, height: match.footer)) }
        previous = next
        height += match.offset
        frameCount += 1
        lastAppendStart = start
        return .appended(pixels: match.offset)
    }

    public func image() throws -> CGImage {
        let count = width * height * 4
        guard let memory = malloc(count) else { throw ScrollingStitchingError.allocationFailed }
        var offset = 0
        for strip in strips {
            strip.bytes.withUnsafeBytes { bytes in
                _ = memcpy(memory.advanced(by: offset), bytes.baseAddress!, bytes.count)
            }
            offset += strip.bytes.count
        }
        let data = Data(bytesNoCopy: memory, count: count, deallocator: .free)
        guard let provider = CGDataProvider(data: data as CFData),
              let result = CGImage(
                width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: width * 4,
                space: Self.colorSpace, bitmapInfo: Self.bitmapInfo,
                provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent
              ) else { throw ScrollingStitchingError.allocationFailed }
        return result
    }

    /// Render the whole capture without assembling its full-resolution strips.
    public func preview(maximumWidth: Int = 220, maximumHeight: Int = 2_400) throws -> CGImage {
        let scale = min(1, Double(max(1, min(maximumWidth, 1_024))) / Double(width),
                        Double(max(1, min(maximumHeight, 2_400))) / Double(height))
        let previewWidth = max(1, Int(Double(width) * scale))
        let previewHeight = max(1, Int(Double(height) * scale))
        // Sample across strip boundaries before filtering. A single nearest pixel
        // per cell makes thin text disappear and shimmer as the aspect ratio changes.
        let sampleWidth = min(width, previewWidth * 2)
        let sampleHeight = min(height, previewHeight * 2)
        var data = Data(count: sampleWidth * sampleHeight * 4)
        let columns = (0..<sampleWidth).map { ($0 * 2 + 1) * width / (sampleWidth * 2) * 4 }
        data.withUnsafeMutableBytes { output in
            let target = output.bindMemory(to: UInt8.self).baseAddress!
            var firstRow = 0
            var targetRow = 0
            for strip in strips {
                strip.bytes.withUnsafeBytes { input in
                    let source = input.bindMemory(to: UInt8.self).baseAddress!
                    while targetRow < sampleHeight {
                        let sourceRow = (targetRow * 2 + 1) * height / (sampleHeight * 2)
                        guard sourceRow < firstRow + strip.height else { break }
                        let sourceStart = (sourceRow - firstRow) * width * 4
                        for x in 0..<sampleWidth {
                            let destination = (targetRow * sampleWidth + x) * 4
                            let origin = sourceStart + columns[x]
                            for channel in 0..<4 { target[destination + channel] = source[origin + channel] }
                        }
                        targetRow += 1
                    }
                }
                firstRow += strip.height
            }
        }
        if sampleWidth != previewWidth || sampleHeight != previewHeight {
            var filtered = Data(count: previewWidth * previewHeight * 4)
            let result = data.withUnsafeMutableBytes { input in
                filtered.withUnsafeMutableBytes { output in
                    var source = vImage_Buffer(data: input.baseAddress, height: vImagePixelCount(sampleHeight),
                                               width: vImagePixelCount(sampleWidth), rowBytes: sampleWidth * 4)
                    var target = vImage_Buffer(data: output.baseAddress, height: vImagePixelCount(previewHeight),
                                               width: vImagePixelCount(previewWidth), rowBytes: previewWidth * 4)
                    return vImageScale_ARGB8888(&source, &target, nil, vImage_Flags(kvImageDoNotTile))
                }
            }
            guard result == kvImageNoError else { throw ScrollingStitchingError.allocationFailed }
            data = filtered
        }
        guard let provider = CGDataProvider(data: data as CFData),
              let result = CGImage(
                width: previewWidth, height: previewHeight, bitsPerComponent: 8, bitsPerPixel: 32,
                bytesPerRow: previewWidth * 4, space: Self.colorSpace, bitmapInfo: Self.bitmapInfo,
                provider: provider, decode: nil, shouldInterpolate: true, intent: .defaultIntent
              ) else { throw ScrollingStitchingError.allocationFailed }
        return result
    }

    /// Visible changes must reach overlap detection: a small text change and a
    /// cursor have no reliable distinction in captured pixels alone.
    public static func framesMatch(_ a: CGImage, _ b: CGImage) -> Bool {
        guard a.width == b.width, a.height == b.height,
              (try? validate(a)) != nil,
              let first = try? Raster(a), let second = try? Raster(b) else { return false }
        return equivalent(first, second)
    }

    private struct Strip {
        var bytes: Data
        var height: Int
    }

    private struct Raster {
        let width: Int
        let height: Int
        let bytes: Data
        let sampleWidth: Int
        var samples: [UInt8] = []
        var rowDetail: [Int] = []
        var rowFeatures: [UInt64] = []
        var edges: [UInt8] = []

        init(_ buffer: CVPixelBuffer) throws {
            width = CVPixelBufferGetWidth(buffer)
            height = CVPixelBufferGetHeight(buffer)
            try ScrollingStitcher.validate(width: width, height: height)
            guard CVPixelBufferGetPixelFormatType(buffer) == kCVPixelFormatType_32BGRA,
                  !CVPixelBufferIsPlanar(buffer),
                  CVPixelBufferLockBaseAddress(buffer, .readOnly) == kCVReturnSuccess else {
                throw ScrollingStitchingError.invalidPixelBuffer
            }
            defer { _ = CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
            guard let base = CVPixelBufferGetBaseAddress(buffer),
                  CVPixelBufferGetBytesPerRow(buffer) >= width * 4 else {
                throw ScrollingStitchingError.invalidPixelBuffer
            }
            let byteCount = width * height * 4
            guard let memory = malloc(byteCount) else { throw ScrollingStitchingError.allocationFailed }
            // ScreenCaptureKit owns and reuses its IOSurface. Retain only this
            // compact copy. vImage permutes packed bytes without changing their
            // premultiplication, color values, or top-left origin, while honoring
            // the source row stride.
            var source = vImage_Buffer(data: base, height: vImagePixelCount(height),
                                       width: vImagePixelCount(width), rowBytes: CVPixelBufferGetBytesPerRow(buffer))
            var target = vImage_Buffer(data: memory, height: vImagePixelCount(height),
                                       width: vImagePixelCount(width), rowBytes: width * 4)
            let channels: [UInt8] = [2, 1, 0, 3]
            let result = channels.withUnsafeBufferPointer {
                vImagePermuteChannels_ARGB8888(&source, &target, $0.baseAddress!, vImage_Flags(kvImageDoNotTile))
            }
            guard result == kvImageNoError else { free(memory); throw ScrollingStitchingError.invalidPixelBuffer }
            bytes = Data(bytesNoCopy: memory, count: byteCount, deallocator: .free)
            sampleWidth = min(width, 64)
        }

        init(_ image: CGImage) throws {
            width = image.width
            height = image.height
            let byteCount = width * height * 4
            guard let memory = malloc(byteCount) else { throw ScrollingStitchingError.allocationFailed }
            guard let context = CGContext(
                data: memory, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
                space: ScrollingStitcher.colorSpace, bitmapInfo: ScrollingStitcher.bitmapInfo.rawValue
            ) else {
                free(memory)
                throw ScrollingStitchingError.allocationFailed
            }
            context.setBlendMode(.copy)
            context.interpolationQuality = .none
            // CGImage rows and this untransformed bitmap context both start at the
            // image's top edge. No AppKit coordinate transform participates here.
            context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
            context.flush()
            bytes = Data(bytesNoCopy: memory, count: byteCount, deallocator: .free)
            sampleWidth = min(width, 64)
        }

        mutating func prepareSamples() {
            guard samples.isEmpty else { return }
            let rowBytes = width * 4
            var sampled = [UInt8](repeating: 0, count: sampleWidth * height * 12)
            var nativeEdges = [UInt8](repeating: 0, count: width * height)
            var detail = [Int](repeating: 0, count: height)
            var features = [UInt64](repeating: 0, count: height)
            bytes.withUnsafeBytes { raw in
                let source = raw.bindMemory(to: UInt8.self).baseAddress!
                sampled.withUnsafeMutableBufferPointer { samples in
                    nativeEdges.withUnsafeMutableBufferPointer { edges in
                        let target = samples.baseAddress!
                        let edge = edges.baseAddress!
                        for y in 0..<height {
                            let row = y * width
                            for x in 0..<sampleWidth {
                                let start = x * width / sampleWidth
                                let end = (x + 1) * width / sampleWidth
                                var low = SIMD4<UInt8>(repeating: 255)
                                var high = SIMD4<UInt8>(repeating: 0)
                                var sum = SIMD4<UInt32>(repeating: 0)
                                // Accumulate all channels in one source traversal.
                                // Cache native directional edges in the same pass:
                                // every candidate can reuse them without repeating
                                // four neighbor comparisons per overlap pixel.
                                // Most document cells are flat background. Compare their bytes
                                // in bulk, then skip per-pixel color and edge calculations.
                                let first = (row + start) * 4
                                let flat = memcmp(source + first, source + first + 4, (end - start - 1) * 4) == 0
                                    && (y == 0 || memcmp(source + first, source + first - rowBytes, (end - start) * 4) == 0)
                                if flat {
                                    low = ScrollingStitcher.pixel(source, at: first)
                                    high = low
                                    sum = SIMD4<UInt32>(truncatingIfNeeded: low) &* UInt32(end - start)
                                    if start > 0, ScrollingStitcher.delta(source, first, source, first - 4) > 16 {
                                        edge[row + start] = 2
                                    }
                                }
                                for sourceX in start..<(flat ? start : end) {
                                    let index = (row + sourceX) * 4
                                    let pixel = ScrollingStitcher.pixel(source, at: index)
                                    low = pointwiseMin(low, pixel)
                                    high = pointwiseMax(high, pixel)
                                    sum &+= SIMD4<UInt32>(truncatingIfNeeded: pixel)
                                    var mask: UInt8 = 0
                                    if y > 0, ScrollingStitcher.delta(source, index, source, index - rowBytes) > 16 { mask |= 1 }
                                    if sourceX > 0, ScrollingStitcher.delta(source, index, source, index - 4) > 16 { mask |= 2 }
                                    edge[row + sourceX] = mask
                                }
                                let count = end - start
                                let meanR = Int(sum.x) / count, meanG = Int(sum.y) / count, meanB = Int(sum.z) / count
                                let index = (y * sampleWidth + x) * 12
                                target[index] = low.x
                                target[index + 1] = low.y
                                target[index + 2] = low.z
                                target[index + 4] = high.x
                                target[index + 5] = high.y
                                target[index + 6] = high.z
                                target[index + 8] = UInt8(meanR)
                                target[index + 9] = UInt8(meanG)
                                target[index + 10] = UInt8(meanB)
                                let center = (row + (start + end - 1) / 2) * 4
                                target[index + 3] = source[center]
                                target[index + 7] = source[center + 1]
                                target[index + 11] = source[center + 2]
                                let range = high &- low
                                let ranged = max(range.x, range.y, range.z) > 16
                                if ranged { features[y] |= UInt64(1) << x }
                                let above = y > 0 ? index - sampleWidth * 12 : index
                                let left = x > 0 ? index - 12 : index
                                if ranged
                                    || abs(meanR - Int(target[above + 8])) > 16
                                    || abs(meanG - Int(target[above + 9])) > 16
                                    || abs(meanB - Int(target[above + 10])) > 16
                                    || abs(meanR - Int(target[left + 8])) > 16
                                    || abs(meanG - Int(target[left + 9])) > 16
                                    || abs(meanB - Int(target[left + 10])) > 16 { detail[y] += 1 }
                            }
                        }
                    }
                }
            }
            samples = sampled
            rowDetail = detail
            rowFeatures = features
            edges = nativeEdges
        }
    }

    private struct Match {
        let offset: Int
        let footer: Int
    }

    private static let colorSpace = CGColorSpace(name: CGColorSpace.sRGB)!
    private static let bitmapInfo = CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue)

    private static func validate(_ image: CGImage) throws {
        try validate(width: image.width, height: image.height)
    }

    private static func validate(width: Int, height: Int) throws {
        guard width > 0, height > 0 else { throw ScrollingStitchingError.invalidDimensions }
        guard width <= maximumWidth, height <= maximumHeight,
              height <= maximumPixels / width else { throw ScrollingStitchingError.imageTooLarge }
    }

    private static func copyRows(_ data: Data, start: Int, count: Int, width: Int) throws -> Data {
        let byteCount = count * width * 4
        guard let memory = malloc(byteCount) else { throw ScrollingStitchingError.allocationFailed }
        data.withUnsafeBytes { bytes in
            _ = memcpy(memory, bytes.baseAddress!.advanced(by: start * width * 4), byteCount)
        }
        return Data(bytesNoCopy: memory, count: byteCount, deallocator: .free)
    }

    // Four lanes preserve the original per-channel thresholds, including alpha.
    // Image data is byte-addressed; individual pixels need not be SIMD-aligned.
    @inline(__always)
    private static func pixel(_ source: UnsafePointer<UInt8>, at index: Int) -> SIMD4<UInt8> {
        UnsafeRawPointer(source + index).loadUnaligned(as: SIMD4<UInt8>.self)
    }

    @inline(__always)
    private static func delta(_ lhs: SIMD4<UInt8>, _ rhs: SIMD4<UInt8>) -> Int {
        Int((pointwiseMax(lhs, rhs) &- pointwiseMin(lhs, rhs)).max())
    }

    @inline(__always)
    private static func delta(_ a: UnsafePointer<UInt8>, _ ai: Int, _ b: UnsafePointer<UInt8>, _ bi: Int) -> Int {
        delta(pixel(a, at: ai), pixel(b, at: bi))
    }

    private static func equivalent(_ a: Raster, _ b: Raster) -> Bool {
        if a.bytes == b.bytes { return true }
        let pixelCount = a.width * a.height
        return a.bytes.withUnsafeBytes { first in
            b.bytes.withUnsafeBytes { second in
                let p = first.bindMemory(to: UInt8.self).baseAddress!
                let q = second.bindMemory(to: UInt8.self).baseAddress!
                var bias = SIMD4<Int32>(repeating: 0)
                for index in stride(from: 0, to: first.count, by: 4) {
                    let lhs = pixel(p, at: index)
                    let rhs = pixel(q, at: index)
                    guard delta(lhs, rhs) <= 3 else { return false }
                    // At most 80 million pixels contribute at most three per channel.
                    bias &+= SIMD4<Int32>(truncatingIfNeeded: lhs) &- SIMD4<Int32>(truncatingIfNeeded: rhs)
                }
                // A global color change is a different frame, even on a blank page.
                return bias.indices.allSatisfy { abs(Int(bias[$0])) * 2 <= pixelCount }
            }
        }
    }

    private static func overlap(_ a: Raster, _ b: Raster) -> Match? {
        // Keep pointer scopes around the entire search, rather than entering
        // four Array buffer closures for every pair of candidate rows.
        a.samples.withUnsafeBufferPointer { first in
            b.samples.withUnsafeBufferPointer { second in
                a.edges.withUnsafeBufferPointer { firstEdges in
                    b.edges.withUnsafeBufferPointer { secondEdges in
                        overlap(a, b, samplesA: first.baseAddress!, samplesB: second.baseAddress!,
                                edgesA: firstEdges.baseAddress!, edgesB: secondEdges.baseAddress!)
                    }
                }
            }
        }
    }

    private static func overlap(
        _ a: Raster, _ b: Raster, samplesA: UnsafePointer<UInt8>, samplesB: UnsafePointer<UInt8>,
        edgesA: UnsafePointer<UInt8>, edgesB: UnsafePointer<UInt8>
    ) -> Match? {
        guard a.height >= 8 else { return nil }
        return a.bytes.withUnsafeBytes { first in
            b.bytes.withUnsafeBytes { second in
                let p = first.bindMemory(to: UInt8.self).baseAddress!
                let q = second.bindMemory(to: UInt8.self).baseAddress!
                func stationary(_ y: Int) -> Bool {
                    for x in 0..<a.width {
                        let index = (y * a.width + x) * 4
                        // Unlike candidate matching, edge removal must account for
                        // every column so narrow moving content cannot be trimmed.
                        if delta(p, index, q, index) > 3 { return false }
                    }
                    return true
                }
                var header = 0
                var footer = 0
                while header < a.height / 3, stationary(header) { header += 1 }
                while footer < a.height / 3, stationary(a.height - 1 - footer) { footer += 1 }
                let end = a.height - footer
                let bodyHeight = end - header
                let minimumOverlap = max(8, min(48, bodyHeight / 10))
                guard bodyHeight > minimumOverlap else { return nil }

                // A detailed fixed sidebar cannot be represented by vertical
                // strips. Refuse it rather than repeating its controls below.
                var leftEnd = a.width
                var rightStart = 0
                var edgeDetail = [Bool](repeating: false, count: a.width)
                for y in header..<end {
                    let row = y * a.width
                    // Shrink the possible fixed margins as soon as any row
                    // moves. Row-order traversal keeps wide blank margins
                    // contiguous in memory instead of striding by a full frame.
                    for x in 0..<leftEnd {
                        let index = (row + x) * 4
                        if delta(p, index, q, index) > 8 { leftEnd = x; break }
                        if y > header, edgesA[row + x] & 1 != 0 { edgeDetail[x] = true }
                    }
                    if leftEnd == a.width { continue }
                    for x in stride(from: a.width - 1, through: max(rightStart, leftEnd), by: -1) {
                        let index = (row + x) * 4
                        if delta(p, index, q, index) > 8 { rightStart = x + 1; break }
                        if y > header, edgesA[row + x] & 1 != 0 { edgeDetail[x] = true }
                    }
                }
                if edgeDetail[..<leftEnd].contains(true) || edgeDetail[rightStart...].contains(true) { return nil }

                // Keep native row positions, but search with compact signatures.
                // One informative anchor per band avoids comparing every native
                // pixel at every possible scroll distance.
                var anchors: [Int] = []
                let bands = min(24, bodyHeight)
                for band in 0..<bands {
                    let lower = header + band * bodyHeight / bands
                    let upper = header + (band + 1) * bodyHeight / bands
                    if let row = (lower..<upper).max(by: { b.rowDetail[$0] < b.rowDetail[$1] }),
                       b.rowDetail[row] > 0 { anchors.append(row) }
                }
                // Dense anchors at both edges still find a short shared strip
                // after a fast scroll, including the reverse ambiguity check.
                for edge in [header, end - minimumOverlap] {
                    for band in 0..<4 {
                        let lower = edge + band * minimumOverlap / 4
                        let upper = edge + (band + 1) * minimumOverlap / 4
                        if let row = (lower..<upper).max(by: { b.rowDetail[$0] < b.rowDetail[$1] }),
                           b.rowDetail[row] > 0, !anchors.contains(row) { anchors.append(row) }
                    }
                }
                guard anchors.count >= 2 else { return nil }
                var votes = [Int](repeating: 0, count: bodyHeight * 2 - 1)
                for rowB in anchors {
                    for rowA in header..<end where a.rowDetail[rowA] > 0 {
                        let offset = rowA - rowB
                        guard offset != 0, bodyHeight - abs(offset) >= 4 else { continue }
                        if sampledRowsMatch(samplesA + rowA * a.sampleWidth * 12,
                                            samplesB + rowB * a.sampleWidth * 12, width: a.sampleWidth,
                                            features: a.rowFeatures[rowA] | b.rowFeatures[rowB]) {
                            votes[offset + bodyHeight - 1] += 1
                        }
                    }
                }
                let candidates = votes.indices.filter { votes[$0] >= 2 }.sorted {
                    if votes[$0] != votes[$1] { return votes[$0] > votes[$1] }
                    return abs($0 - bodyHeight + 1) < abs($1 - bodyHeight + 1)
                }
                guard !candidates.isEmpty else { return nil }

                // Bound expensive native comparisons, but still screen the rest
                // for plausible alternate seams rather than silently ignoring them.
                var matches: [(offset: Int, error: Double)] = []
                for (rank, candidate) in candidates.enumerated() {
                    let offset = candidate - bodyHeight + 1
                    let rows = bodyHeight - abs(offset)
                    let startA = header + max(0, offset)
                    let startB = header + max(0, -offset)
                    var checked = 0
                    var matching = 0
                    for row in stride(from: 0, to: rows, by: max(1, rows / 48)) {
                        checked += 1
                        if sampledRowsMatch(samplesA + (startA + row) * a.sampleWidth * 12,
                                            samplesB + (startB + row) * a.sampleWidth * 12, width: a.sampleWidth,
                                            features: a.rowFeatures[startA + row] | b.rowFeatures[startB + row]) { matching += 1 }
                    }
                    guard matching * 100 >= checked * 88 else { continue }
                    guard rank < 24 else { return nil }
                    if let error = nativeOverlapError(
                        a, b, p: p, q: q, edgesA: edgesA, edgesB: edgesB,
                        startA: startA, startB: startB, rows: rows
                    ) {
                        // Two essentially exact seams already establish
                        // repetition; avoid scanning the remaining candidates.
                        if error < 0.001, matches.contains(where: { $0.error < 0.001 }) { return nil }
                        matches.append((offset, error))
                    }
                }
                matches.sort { $0.error < $1.error }
                guard let best = matches.first, best.offset > 0,
                      bodyHeight - best.offset >= minimumOverlap else { return nil }
                // Exact repeated patterns in either direction are ambiguous.
                // Nearby subpixel-rendered alternatives also need a clear winner.
                if matches.dropFirst().contains(where: { $0.error <= best.error + 0.01 }) { return nil }
                return Match(offset: best.offset, footer: footer)
            }
        }
    }

    @inline(__always)
    private static func sampledRowsMatch(
        _ p: UnsafePointer<UInt8>, _ q: UnsafePointer<UInt8>, width: Int, features: UInt64
    ) -> Bool {
        var different = 0
        var changed: UInt64 = 0
        let allowed = max(1, width / 16)
        for x in 0..<width {
            let index = x * 12
            // The range-derived feature mask is invariant across comparisons;
            // only compute changed cells here, then intersect the two masks.
            if abs(Int(p[index]) - Int(q[index])) > 12
                || abs(Int(p[index + 1]) - Int(q[index + 1])) > 12
                || abs(Int(p[index + 2]) - Int(q[index + 2])) > 12
                || abs(Int(p[index + 4]) - Int(q[index + 4])) > 12
                || abs(Int(p[index + 5]) - Int(q[index + 5])) > 12
                || abs(Int(p[index + 6]) - Int(q[index + 6])) > 12
                || abs(Int(p[index + 8]) - Int(q[index + 8])) > 8
                || abs(Int(p[index + 9]) - Int(q[index + 9])) > 8
                || abs(Int(p[index + 10]) - Int(q[index + 10])) > 8
                || abs(Int(p[index + 3]) - Int(q[index + 3])) > 16
                || abs(Int(p[index + 7]) - Int(q[index + 7])) > 16
                || abs(Int(p[index + 11]) - Int(q[index + 11])) > 16 {
                different += 1
                if different > allowed { return false }
                changed |= UInt64(1) << x
            }
        }
        // Sparse ink must match even when most of the row is whitespace.
        return (changed & features).nonzeroBitCount <= features.nonzeroBitCount / 8
    }

    private static func nativeOverlapError(
        _ a: Raster, _ b: Raster, p: UnsafePointer<UInt8>, q: UnsafePointer<UInt8>,
        edgesA: UnsafePointer<UInt8>, edgesB: UnsafePointer<UInt8>,
        startA: Int, startB: Int, rows: Int
    ) -> Double? {
        let count = rows * a.width
        // Integer-position document scrolling often has byte-identical overlap.
        // Keep the same texture requirement while avoiding repeated color arithmetic.
        if memcmp(p + startA * a.width * 4, q + startB * a.width * 4, count * 4) == 0 {
            var features = 0
            var informativeRows = 0
            for y in 0..<rows {
                let rowA = (startA + y) * a.width
                let rowB = (startB + y) * a.width
                let verticalA = y + 1 < rows ? rowA + a.width : rowA
                let verticalB = y + 1 < rows ? rowB + a.width : rowB
                let before = features
                for x in 0..<a.width {
                    if (edgesA[rowA + x] | edgesB[rowB + x]) & 2 != 0
                        || (rows > 1 && (edgesA[verticalA + x] | edgesB[verticalB + x]) & 1 != 0) {
                        features += 1
                    }
                }
                if features > before { informativeRows += 1 }
                if features >= max(4, min(32, count / 100)), informativeRows >= min(4, rows) { return 0 }
            }
            return nil
        }
        let allowedDifferent = count * 3 / 100
        var different = 0
        var features = 0
        var differentFeatures = 0
        var informativeRows = 0
        var error: Int64 = 0
        var biasR: Int64 = 0, biasG: Int64 = 0, biasB: Int64 = 0
        for y in 0..<rows {
            var rowFeatures = 0
            // A row fits in Int32. Accumulate the full overlap in Int64 below.
            var rowBias = SIMD4<Int32>(repeating: 0)
            let rowA = (startA + y) * a.width
            let rowB = (startB + y) * a.width
            // Cached vertical edges refer to the pixel above. Match the original
            // forward-neighbor rule, with a backward neighbor at the overlap end.
            let verticalA = y + 1 < rows ? rowA + a.width : rowA
            let verticalB = y + 1 < rows ? rowB + a.width : rowB
            for x in 0..<a.width {
                let ai = (rowA + x) * 4
                let bi = (rowB + x) * 4
                let lhs = pixel(p, at: ai)
                let rhs = pixel(q, at: bi)
                let difference = delta(lhs, rhs)
                if difference > 12 {
                    different += 1
                    if different > allowedDifferent { return nil }
                }
                error += Int64(min(difference, 24))
                rowBias &+= SIMD4<Int32>(truncatingIfNeeded: lhs) &- SIMD4<Int32>(truncatingIfNeeded: rhs)
                let horizontal = (edgesA[rowA + x] | edgesB[rowB + x]) & 2 != 0
                let vertical = rows > 1 && (edgesA[verticalA + x] | edgesB[verticalB + x]) & 1 != 0
                if vertical || horizontal {
                    features += 1
                    rowFeatures += 1
                    if difference > 12 { differentFeatures += 1 }
                }
            }
            biasR += Int64(rowBias.x)
            biasG += Int64(rowBias.y)
            biasB += Int64(rowBias.z)
            if rowFeatures > 0 { informativeRows += 1 }
        }
        let allowedBias = Int64(count) * 2
        guard features >= max(4, min(32, count / 100)),
              // A short unique text line can establish a seam across whitespace.
              // Pixel agreement and competing offsets still reject repeated patterns.
              informativeRows >= min(4, rows),
              differentFeatures * 100 <= features * 10,
              abs(biasR) <= allowedBias, abs(biasG) <= allowedBias, abs(biasB) <= allowedBias else { return nil }
        return Double(error) / Double(count * 24)
            + Double(differentFeatures) / Double(max(1, features))
    }
}
