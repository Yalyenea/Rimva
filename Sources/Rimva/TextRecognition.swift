import Foundation
import RimvaCore
import Vision

enum TextRecognition {
    /// Render the visible edits before recognition so cropping and redaction remain effective.
    static func imageForRecognition(_ image: CGImage, state: EditState, style: BackgroundStyle) throws -> CGImage {
        var contentState = state
        // Window captures expose a different source rect when their background is disabled.
        // Freeze the editor's visible source before removing decorative padding/background.
        if style.enabled {
            contentState.crop = ImageRenderer.sourceRect(image: image, state: state, style: style)
        }
        var contentStyle = style
        contentStyle.enabled = false
        return try ImageRenderer.render(image: image, state: contentState, style: contentStyle)
    }

    /// Vision runs locally, off the main actor. An empty image produces an empty string.
    static func recognize(_ image: CGImage) async throws -> String {
        try Task.checkCancellation()
        let cancellation = Cancellation()
        let worker = Task.detached(priority: .userInitiated) {
            try recognize(image, cancellation: cancellation)
        }
        return try await withTaskCancellationHandler {
            let result = try await worker.value
            try Task.checkCancellation()
            return result
        } onCancel: {
            cancellation.cancel()
            worker.cancel()
        }
    }

    private struct Fragment {
        let text: String
        let rect: CGRect
        let band: Int
        let confidence: Float
        let verticalMargin: CGFloat
    }

    private static func recognize(_ image: CGImage, cancellation: Cancellation) throws -> String {
        var fragments: [Fragment] = []
        let bandHeight = 1_536
        let overlap = 256
        let seamMargin = CGFloat(overlap / 2)
        var previousEdge: [Int] = []
        for start in stride(from: 0, to: image.height, by: bandHeight) {
            try Task.checkCancellation()
            let bandIndex = start / bandHeight
            let end = min(start + bandHeight, image.height)
            let top = max(0, start - overlap)
            let bottom = min(image.height, end + overlap)
            let bandFragments: [Fragment] = try autoreleasepool {
                // Keep original pixels: reducing a long capture to the model's input size
                // can erase small UI text. Overlap gives seam-crossing lines full context.
                guard let band = image.cropping(to: CGRect(x: 0, y: top, width: image.width, height: bottom - top)) else {
                    throw ImageRenderingError.invalidCrop
                }
                let request = VNRecognizeTextRequest()
                request.recognitionLevel = .accurate
                request.automaticallyDetectsLanguage = true
                request.minimumTextHeight = 0
                // Dictionary correction can silently rewrite identifiers in screenshots of code.
                request.usesLanguageCorrection = false
                try cancellation.install(request)
                defer { cancellation.clear() }
                do {
                    try VNImageRequestHandler(cgImage: band).perform([request])
                } catch {
                    try Task.checkCancellation()
                    throw error
                }
                try Task.checkCancellation()
                return (request.results ?? []).compactMap { observation in
                    guard let candidate = observation.topCandidates(1).first,
                          !candidate.string.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
                    let bounds = observation.boundingBox
                    let rect = CGRect(x: bounds.minX * CGFloat(band.width),
                                      y: CGFloat(top) + (1 - bounds.maxY) * CGFloat(band.height),
                                      width: bounds.width * CGFloat(band.width),
                                      height: bounds.height * CGFloat(band.height))
                    // Keep a narrow overlap so a shifted bounding box cannot fall
                    // outside both bands, but exclude text clipped by their edges.
                    guard rect.midY >= CGFloat(start) - seamMargin,
                          bottom == image.height || rect.midY < CGFloat(end) + seamMargin else { return nil }
                    let margin = min(rect.minY - CGFloat(top), CGFloat(bottom) - rect.maxY)
                    return Fragment(text: candidate.string, rect: rect, band: bandIndex,
                                    confidence: candidate.confidence, verticalMargin: margin)
                }
            }
            var nextEdge: [Int] = []
            for fragment in bandFragments {
                if fragment.rect.midY < CGFloat(start + overlap),
                   let index = previousEdge.first(where: { sameSeamLine(fragments[$0], fragment) }) {
                    // Prefer the recognition with higher confidence (or more surrounding band context)
                    // so a misread seam fragment never overrides or duplicates the cleaner pass.
                    if isBetterFragment(fragment, than: fragments[index]) {
                        fragments[index] = fragment
                    }
                } else {
                    if fragment.rect.midY >= CGFloat(end - overlap) { nextEdge.append(fragments.count) }
                    fragments.append(fragment)
                }
            }
            if bottom == image.height { break }
            previousEdge = nextEdge
        }
        try Task.checkCancellation()
        return lines(from: fragments)
    }

    /// Vision can shift a seam-crossing bounding box slightly between neighboring bands,
    /// placing the same line on both sides of the core boundary and sometimes producing
    /// different text. Deduplicate by spatial overlap across different bands only.
    private static func sameSeamLine(_ lhs: Fragment, _ rhs: Fragment) -> Bool {
        guard lhs.band != rhs.band else { return false }
        let intersection = lhs.rect.intersection(rhs.rect)
        guard !intersection.isNull else { return false }
        let minArea = min(lhs.rect.width * lhs.rect.height, rhs.rect.width * rhs.rect.height)
        return minArea > 0 && (intersection.width * intersection.height) / minArea > 0.5
    }

    private static func isBetterFragment(_ candidate: Fragment, than existing: Fragment) -> Bool {
        if candidate.confidence != existing.confidence {
            return candidate.confidence > existing.confidence
        }
        return candidate.verticalMargin > existing.verticalMargin
    }

    private static func lines(from fragments: [Fragment]) -> String {
        let ordered = fragments.sorted {
            if $0.rect.midY != $1.rect.midY { return $0.rect.midY < $1.rect.midY }
            return $0.rect.minX < $1.rect.minX
        }
        var rows: [[Fragment]] = []
        for fragment in ordered {
            if let previous = rows.last?.first,
               abs(previous.rect.midY - fragment.rect.midY) < min(previous.rect.height, fragment.rect.height) / 2 {
                rows[rows.count - 1].append(fragment)
            } else {
                rows.append([fragment])
            }
        }
        return rows.map { row in
            row.sorted { $0.rect.minX < $1.rect.minX }.map(\.text).joined(separator: " ")
        }.joined(separator: "\n")
    }

    /// Cancellation can arrive on another executor while Vision is processing a band.
    /// The lock protects only the active-request handoff, never the recognition itself.
    private final class Cancellation: @unchecked Sendable {
        private let lock = NSLock()
        private var cancelled = false
        private var request: VNRecognizeTextRequest?

        func install(_ request: VNRecognizeTextRequest) throws {
            lock.lock()
            defer { lock.unlock() }
            guard !cancelled else { throw CancellationError() }
            self.request = request
        }

        func clear() {
            lock.lock()
            request = nil
            lock.unlock()
        }

        func cancel() {
            lock.lock()
            cancelled = true
            let active = request
            lock.unlock()
            active?.cancel()
        }
    }
}
