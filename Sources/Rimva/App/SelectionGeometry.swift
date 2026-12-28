import CoreGraphics

extension CGRect {
    // Ordered around the rectangle from (minX, minY), four slots per opposite pair.
    var resizeHandles: [CGPoint] {
        [CGPoint(x: minX, y: minY), CGPoint(x: midX, y: minY), CGPoint(x: maxX, y: minY),
         CGPoint(x: maxX, y: midY), CGPoint(x: maxX, y: maxY), CGPoint(x: midX, y: maxY),
         CGPoint(x: minX, y: maxY), CGPoint(x: minX, y: midY)]
    }

    func resizing(handle: Int, to point: CGPoint) -> CGRect {
        var low = origin
        var high = CGPoint(x: maxX, y: maxY)
        if [0, 6, 7].contains(handle) { low.x = point.x }
        if [2, 3, 4].contains(handle) { high.x = point.x }
        if [0, 1, 2].contains(handle) { low.y = point.y }
        if [4, 5, 6].contains(handle) { high.y = point.y }
        return CGRect(x: low.x, y: low.y, width: high.x - low.x, height: high.y - low.y).standardized
    }

    func clampedTranslation(_ delta: CGSize, inside limit: CGRect) -> CGSize {
        // A crop may already cut through a mark. Allow it to move back in
        // without jumping its hidden edge to the crop boundary on first drag.
        CGSize(width: min(max(0, limit.maxX - maxX), max(min(0, limit.minX - minX), delta.width)),
               height: min(max(0, limit.maxY - maxY), max(min(0, limit.minY - minY), delta.height)))
    }
}

extension Array where Element == CGPoint {
    func nearestHandle(to point: CGPoint, radius: CGFloat = 9) -> Int? {
        let distances = map { hypot($0.x - point.x, $0.y - point.y) }
        guard let nearest = indices.min(by: { distances[$0] < distances[$1] }), distances[nearest] <= radius else { return nil }
        return nearest
    }
}
