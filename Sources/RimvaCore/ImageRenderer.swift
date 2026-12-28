import AppKit
import CoreGraphics

public enum ImageRenderingError: LocalizedError {
    case invalidCrop
    case invalidStyle
    case invalidOpacity
    case invalidAnnotation
    case invalidColor(String)
    case imageTooLarge
    case allocationFailed
    case missingBackgroundImage
    case unreadableBackgroundImage(String)

    public var errorDescription: String? {
        switch self {
        case .invalidCrop: L("裁剪范围无效，请重新选择。")
        case .invalidStyle: L("留白或圆角数值无效。")
        case .invalidOpacity: L("截图不透明度须在 0–100% 之间。")
        case .invalidAnnotation: L("标注的位置或尺寸无效。")
        case .invalidColor(let value): L("无法识别颜色 %@，请重新选择。", value)
        case .imageTooLarge: L("图片尺寸过大，请缩小裁剪范围或留白。")
        case .allocationFailed: L("无法生成图片，内存可能不足。")
        case .missingBackgroundImage: L("请选择背景图片。")
        case .unreadableBackgroundImage(let name): L("无法读取背景图片：%@", name)
        }
    }
}

public enum ImageRenderer {
    package struct Layout {
        package let crop: CGRect
        package let content: CGRect
        package let size: CGSize
        let window: CGRect?
    }

    private struct Shadow {
        var blur: CGFloat
        var offset: CGFloat
        var opacity: CGFloat
    }

    /// Returns zero for an invalid layout. Rendering reports the specific error.
    public static func outputSize(image: CGImage, state: EditState, style: BackgroundStyle) -> CGSize {
        (try? layout(image: image, state: state, style: style).size) ?? .zero
    }

    /// The editor uses this same inset to map pointer positions back to source pixels.
    public static func contentRect(image: CGImage, state: EditState, style: BackgroundStyle) -> CGRect {
        (try? layout(image: image, state: state, style: style).content) ?? .zero
    }

    public static func sourceRect(image: CGImage, state: EditState, style: BackgroundStyle) -> CGRect {
        (try? layout(image: image, state: state, style: style).crop) ?? .zero
    }

    public static func annotationFont(size: Double) -> NSFont {
        NSFont.systemFont(ofSize: CGFloat(size), weight: .semibold)
    }

    public static func annotationTextAttributes(colorHex: String, fontSize: Double) throws -> [NSAttributedString.Key: Any] {
        guard let color = color(hex: colorHex) else { throw ImageRenderingError.invalidColor(colorHex) }
        let paragraph = NSMutableParagraphStyle()
        paragraph.lineBreakMode = .byWordWrapping
        return [
            .font: annotationFont(size: fontSize),
            .foregroundColor: color,
            .paragraphStyle: paragraph
        ]
    }

    /// Six-digit RGB keeps redaction colors opaque and avoids accidental alpha values.
    public static func color(hex: String) -> NSColor? {
        let digits = hex.hasPrefix("#") ? String(hex.dropFirst()) : hex
        guard digits.count == 6, let rgb = UInt32(digits, radix: 16) else { return nil }
        return NSColor(
            srgbRed: CGFloat((rgb >> 16) & 255) / 255,
            green: CGFloat((rgb >> 8) & 255) / 255,
            blue: CGFloat(rgb & 255) / 255,
            alpha: 1
        )
    }

    public static func render(image: CGImage, state: EditState, style: BackgroundStyle, appearance: RenderAppearance = .light) throws -> CGImage {
        let layout = try layout(image: image, state: state, style: style)
        let colorSpace = CGColorSpace(name: CGColorSpace.sRGB)!
        guard let context = CGContext(
            data: nil,
            width: Int(layout.size.width),
            height: Int(layout.size.height),
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else { throw ImageRenderingError.allocationFailed }

        // A single top-left coordinate system serves imported images and editor gestures.
        context.translateBy(x: 0, y: layout.size.height)
        context.scaleBy(x: 1, y: -1)
        // AppKit text drawing can otherwise keep the bitmap context alive through PNG encoding.
        try autoreleasepool {
            try draw(image: image, state: state, style: style, appearance: appearance, in: context)
        }

        guard let output = context.makeImage() else { throw ImageRenderingError.allocationFailed }
        return output
    }

    /// Draws into an existing top-left, Y-down context without allocating another full image.
    /// The caller may scale the context; the original pixel coordinate model stays unchanged.
    public static func draw(image: CGImage, state: EditState, style: BackgroundStyle, appearance: RenderAppearance = .light, in context: CGContext) throws {
        let layout = try layout(image: image, state: state, style: style)
        try validate(annotations: state.annotations)
        context.saveGState()
        defer { context.restoreGState() }
        context.clip(to: CGRect(origin: .zero, size: layout.size))
        context.interpolationQuality = .high

        if style.enabled {
            // Clip the complete composition so the outer corners stay transparent
            // for backgrounds, shadows and screenshot content alike.
            let radius = min(CGFloat(style.backgroundRadius), min(layout.size.width, layout.size.height) / 2)
            if radius > 0 {
                context.addPath(CGPath(roundedRect: CGRect(origin: .zero, size: layout.size),
                                       cornerWidth: radius, cornerHeight: radius, transform: nil))
                context.clip()
            }
            try drawBackground(style, appearance: appearance, size: layout.size, in: context)
        }

        // Rounding clips the image itself, including transparent exports without a background.
        let frame = layout.window ?? layout.content
        let radius = style.rounded
            ? min(CGFloat(style.radius), min(frame.width, frame.height) / 2)
            : 0
        let outline = CGPath(roundedRect: frame, cornerWidth: radius, cornerHeight: radius, transform: nil)
        if style.enabled, layout.window == nil, let shadow = shadow(for: style.shadow) {
            try drawShadow(shadow, of: image, layout: layout, outline: outline, radius: radius, in: context)
        }

        context.saveGState()
        let translucent = style.contentOpacity < 1
        if translucent {
            // Composite the screenshot and annotations once, so overlapping marks
            // share the same opacity and redactions cannot reveal source pixels.
            context.setAlpha(CGFloat(style.contentOpacity))
            context.beginTransparencyLayer(in: CGRect(origin: .zero, size: layout.size), auxiliaryInfo: nil)
        }
        defer {
            if translucent { context.endTransparencyLayer() }
            context.restoreGState()
        }
        let redactions = state.annotations.enumerated().compactMap { index, item -> (Int, CGRect)? in
            item.kind == .redact ? (index, item.rect.integral) : nil
        }
        if let window = layout.window {
            // Keep the original shadow in the padding, while rounding only the window itself.
            context.saveGState()
            context.addRect(CGRect(origin: .zero, size: layout.size))
            context.addRect(window)
            context.clip(using: .evenOdd)
            context.translateBy(x: layout.content.minX - layout.crop.minX, y: layout.content.minY - layout.crop.minY)
            let nativeBounds = CGRect(x: 0, y: 0, width: image.width, height: image.height)
            drawExcludingRedactions(redactions.map(\.1), crop: nativeBounds, in: context) {
                drawSource(image, in: context)
            }
            context.restoreGState()
        }
        context.saveGState()
        context.addPath(outline)
        context.clip()
        context.translateBy(x: layout.content.minX - layout.crop.minX, y: layout.content.minY - layout.crop.minY)
        // Excluding covered pixels before drawing prevents source colors surviving repeated
        // antialiasing at rounded edges, without allocating a full-size preview bitmap.
        drawExcludingRedactions(redactions.map(\.1), crop: layout.crop, in: context) {
            drawSource(image, in: context)
        }
        context.restoreGState()
        if let window = layout.window, !style.enabled {
            // With no background, the original transparent margins remain editable too.
            context.addRect(layout.content)
            context.addRect(window)
            context.addPath(outline)
            context.clip(using: .evenOdd)
        } else {
            context.addPath(outline)
            context.clip()
        }
        context.translateBy(x: layout.content.minX - layout.crop.minX, y: layout.content.minY - layout.crop.minY)
        for (index, annotation) in state.annotations.enumerated() {
            let laterRedactions = redactions.compactMap { $0.0 > index ? $0.1 : nil }
            try drawExcludingRedactions(laterRedactions, crop: layout.crop, in: context) {
                try draw(annotation, in: context)
            }
        }
    }

    package static func layout(image: CGImage, state: EditState, style: BackgroundStyle) throws -> Layout {
        guard style.contentOpacity.isFinite, (0...1).contains(style.contentOpacity) else {
            throw ImageRenderingError.invalidOpacity
        }
        let bounds = CGRect(x: 0, y: 0, width: image.width, height: image.height)
        var crop = bounds
        let window = state.crop == nil ? state.windowBounds : nil
        if let window {
            guard window.isFinite, window.width > 0, window.height > 0,
                  bounds.contains(window) else { throw ImageRenderingError.invalidCrop }
            if style.enabled { crop = window }
        }
        if let requested = state.crop {
            guard requested.isFinite, requested.width > 0, requested.height > 0 else {
                throw ImageRenderingError.invalidCrop
            }
            crop = requested.integral.intersection(bounds)
            guard !crop.isNull, !crop.isEmpty else { throw ImageRenderingError.invalidCrop }
        }
        var padding: CGFloat = 0
        if style.enabled || style.rounded {
            guard style.radius.isFinite, style.radius >= 0 else { throw ImageRenderingError.invalidStyle }
        }
        if style.enabled {
            guard style.padding.isFinite, style.padding >= 0 else { throw ImageRenderingError.invalidStyle }
            guard style.backgroundRadius.isFinite, style.backgroundRadius >= 0 else { throw ImageRenderingError.invalidStyle }
            padding = ceil(CGFloat(style.padding))
            // Padding is the requested inset. Shadows clip to that canvas rather
            // than imposing a hidden minimum on the slider and exported dimensions.
        }
        let size = CGSize(width: crop.width + padding * 2, height: crop.height + padding * 2)
        // Validate before integer conversion and allocation, including malicious imported values.
        guard size.width.isFinite, size.height.isFinite,
              size.width > 0, size.height > 0,
              size.width <= 32_768, size.height <= 32_768,
              size.width * size.height <= 100_000_000 else { throw ImageRenderingError.imageTooLarge }
        return Layout(crop: crop, content: CGRect(origin: CGPoint(x: padding, y: padding), size: crop.size),
                      size: size, window: window?.offsetBy(dx: padding - crop.minX, dy: padding - crop.minY))
    }

    private static func shadow(for style: ShadowStyle) -> Shadow? {
        switch style {
        case .off: nil
        case .light: Shadow(blur: 24, offset: 8, opacity: 0.12)
        case .standard: Shadow(blur: 40, offset: 12, opacity: 0.20)
        }
    }

    private static func drawBackground(
        _ style: BackgroundStyle, appearance: RenderAppearance, size: CGSize, in context: CGContext
    ) throws {
        let url: URL
        switch style.fill(for: appearance) {
        case .solid(let hex):
            guard let color = color(hex: hex) else { throw ImageRenderingError.invalidColor(hex) }
            context.setFillColor(color.cgColor)
            context.fill(CGRect(origin: .zero, size: size))
            return
        case .image(let path):
            guard let path else { throw ImageRenderingError.missingBackgroundImage }
            url = URL(fileURLWithPath: path)
        case .preset(let preset):
            url = preset.imageURL
        }
        // Gallery, preview, and export use the same asset and centered aspect fill.
        let image = try backgroundImage(url: url, size: size, in: context)
        let scale = max(size.width / CGFloat(image.width), size.height / CGFloat(image.height))
        let width = CGFloat(image.width) * scale
        let height = CGFloat(image.height) * scale
        context.saveGState()
        defer { context.restoreGState() }
        context.translateBy(x: (size.width - width) / 2, y: (size.height - height) / 2)
        context.scaleBy(x: scale, y: scale)
        drawSource(image, in: context)
    }

    static func backgroundImage(url: URL, size: CGSize, in context: CGContext) throws -> CGImage {
        let transform = context.ctm
        // Decode for the actual device pixels, including Retina backing and preview zoom.
        // The logical drawing size stays unchanged; export contexts keep their original resolution.
        let target = CGSize(width: size.width * hypot(transform.a, transform.b),
                            height: size.height * hypot(transform.c, transform.d))
        return try BackgroundImages.image(url: url, targetSize: target)
    }

    private static func drawShadow(_ shadow: Shadow, of image: CGImage, layout: Layout, outline: CGPath,
                                   radius: CGFloat, in context: CGContext) throws {
        let bounds = CGRect(origin: .zero, size: layout.size)
        let frame = layout.content
        let transform = context.ctm
        let scale = hypot(transform.a, transform.b)
        let border = ceil(frame.minX + radius)
        guard border > 0 else { return }

        // The shadow is only visible outside the rounded frame. Give each disjoint
        // output strip enough extra source pixels for the blur and its offset.
        let overlap = 2 * shadow.blur + abs(shadow.offset)
        let native = transform.a == 1 && transform.d == -1 && transform.b == 0 && transform.c == 0
            && transform.tx.rounded() == transform.tx && transform.ty.rounded() == transform.ty
        var clips = [bounds]
        if native && min(bounds.width, bounds.height) > 2 * (border + overlap) {
            var remaining = bounds
            clips = [CGRectEdge.minYEdge, .maxYEdge, .minXEdge, .maxXEdge].map { edge in
                let (strip, rest) = remaining.divided(atDistance: border, from: edge)
                remaining = rest
                return strip
            }
        }
        let shape = clips.count == 1 ? outline : shadowPath(outline, in: frame)
        for clip in clips where context.boundingBoxOfClipPath.intersects(clip) {
            let area = frame.intersection(clip.insetBy(dx: -overlap, dy: -overlap))
            let crop = area.offsetBy(dx: layout.crop.minX - frame.minX, dy: layout.crop.minY - frame.minY)
            let caster = try shadowImage(image, crop: crop, area: area, outline: radius > 0 ? shape : nil, scale: scale)
            context.saveGState()
            context.clip(to: clip)
            // Keep the source's own transparency and native shadow inside its canvas.
            context.addRect(bounds)
            context.addPath(outline)
            context.clip(using: .evenOdd)
            context.setShadow(
                offset: CGSize(width: transform.c * shadow.offset, height: transform.d * shadow.offset),
                blur: shadow.blur * scale,
                color: NSColor.black.withAlphaComponent(shadow.opacity).cgColor
            )
            drawSource(caster, in: context, rect: area)
            context.restoreGState()
        }
    }

    // Quartz rasterizes in single-precision device coordinates. Round the control
    // points once in the full bitmap's coordinates before moving them to each strip.
    private static func shadowPath(_ outline: CGPath, in frame: CGRect) -> CGPath {
        let path = CGMutablePath()
        outline.applyWithBlock { element in
            let part = element.pointee
            func point(_ index: Int) -> CGPoint {
                let p = part.points[index]
                return CGPoint(x: frame.minX + CGFloat(Float(p.x - frame.minX)),
                               y: frame.maxY - CGFloat(Float(frame.maxY - p.y)))
            }
            switch part.type {
            case .moveToPoint: path.move(to: point(0))
            case .addLineToPoint: path.addLine(to: point(0))
            case .addQuadCurveToPoint: path.addQuadCurve(to: point(1), control: point(0))
            case .addCurveToPoint: path.addCurve(to: point(2), control1: point(0), control2: point(1))
            case .closeSubpath: path.closeSubpath()
            @unknown default: preconditionFailure("Unexpected rounded rectangle element")
            }
        }
        return path
    }

    private static func shadowImage(_ image: CGImage, crop: CGRect, area: CGRect,
                                    outline: CGPath?, scale: CGFloat) throws -> CGImage {
        guard let cropped = image.cropping(to: crop) else { throw ImageRenderingError.invalidCrop }
        guard let outline else { return cropped }
        // Rasterize only the rounded caster, at preview resolution when zoomed out.
        // Its alpha must match the visible crop rather than an opaque bounding box.
        let width = max(1, Int(ceil(crop.width * min(1, scale))))
        let height = max(1, Int(ceil(crop.height * min(1, scale))))
        guard let context = CGContext(data: nil, width: width, height: height,
                                      bitsPerComponent: 8, bytesPerRow: 0,
                                      space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else {
            throw ImageRenderingError.allocationFailed
        }
        context.translateBy(x: 0, y: CGFloat(height))
        context.scaleBy(x: CGFloat(width) / crop.width, y: -CGFloat(height) / crop.height)
        context.translateBy(x: -area.minX, y: -area.minY)
        context.addPath(outline)
        context.clip()
        drawSource(cropped, in: context, rect: area)
        guard let result = context.makeImage() else { throw ImageRenderingError.allocationFailed }
        return result
    }

    private static func drawSource(_ image: CGImage, in context: CGContext, rect: CGRect? = nil) {
        let rect = rect ?? CGRect(x: 0, y: 0, width: image.width, height: image.height)
        context.saveGState()
        // CGImage drawing is bottom-up even inside a flipped user coordinate system.
        context.translateBy(x: rect.minX, y: rect.maxY)
        context.scaleBy(x: 1, y: -1)
        context.draw(image, in: CGRect(origin: .zero, size: rect.size))
        context.restoreGState()
    }

    private static func drawExcludingRedactions(
        _ rects: [CGRect], crop: CGRect, in context: CGContext, body: () throws -> Void
    ) rethrows {
        context.saveGState()
        defer { context.restoreGState() }
        for rect in rects where !rect.isEmpty {
            // Intersect separate inverse clips; a single even-odd path would expose overlaps.
            context.addRect(crop)
            context.addRect(rect)
            context.clip(using: .evenOdd)
        }
        try body()
    }

    private static func validate(annotations: [Annotation]) throws {
        for item in annotations {
            guard item.start.x.isFinite, item.start.y.isFinite, item.end.x.isFinite, item.end.y.isFinite,
                  abs(item.start.x) <= 1_000_000, abs(item.start.y) <= 1_000_000,
                  abs(item.end.x) <= 1_000_000, abs(item.end.y) <= 1_000_000,
                  item.lineWidth.isFinite, item.lineWidth > 0, item.lineWidth <= 4_096,
                  item.fontSize.isFinite, item.fontSize > 0, item.fontSize <= 4_096 else {
                throw ImageRenderingError.invalidAnnotation
            }
            guard color(hex: item.colorHex) != nil else { throw ImageRenderingError.invalidColor(item.colorHex) }
        }
    }

    private static func draw(_ item: Annotation, in context: CGContext) throws {
        guard let color = color(hex: item.colorHex) else { throw ImageRenderingError.invalidColor(item.colorHex) }
        context.saveGState()
        defer { context.restoreGState() }
        context.setFillColor(color.cgColor)
        context.setStrokeColor(color.cgColor)
        context.setLineWidth(CGFloat(item.lineWidth))
        context.setLineCap(.round)
        context.setLineJoin(.round)

        switch item.kind {
        case .redact:
            // Expand to whole pixels and disable edge blending so no source pixel leaks through.
            context.setShouldAntialias(false)
            context.fill(item.rect.integral)
        case .rectangle, .ellipse, .triangle, .arrow, .line:
            context.addPath(item.shapePath)
            context.strokePath()
        case .text:
            drawText(item.text, rect: item.rect, attributes: try annotationTextAttributes(colorHex: item.colorHex, fontSize: item.fontSize), in: context)
        case .number:
            let circle = item.numberBounds
            let diameter = circle.width
            guard diameter > 0 else { return }
            context.fillEllipse(in: circle)
            let paragraph = NSMutableParagraphStyle()
            paragraph.alignment = .center
            let label = String(item.number)
            let size = min(item.fontSize, diameter * 0.6)
            let width = (label as NSString).size(withAttributes: [.font: annotationFont(size: size)]).width
            let font = annotationFont(size: size * min(1, diameter * 0.76 / max(1, width)))
            let attributes: [NSAttributedString.Key: Any] = [
                .font: font, .foregroundColor: color.contrastingText, .paragraphStyle: paragraph
            ]
            let height = ceil((label as NSString).size(withAttributes: attributes).height)
            let textRect = CGRect(x: circle.minX, y: circle.midY - height / 2, width: diameter, height: height)
            drawText(label, rect: textRect, attributes: attributes, in: context)
        }
    }

    private static func drawText(
        _ text: String, rect: CGRect, attributes: [NSAttributedString.Key: Any], in context: CGContext
    ) {
        guard !text.isEmpty, rect.width > 0, rect.height > 0 else { return }
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(cgContext: context, flipped: true)
        (text as NSString).draw(with: rect, options: [.usesLineFragmentOrigin, .usesFontLeading], attributes: attributes)
        NSGraphicsContext.restoreGraphicsState()
    }
}

package extension NSColor {
    var relativeLuminance: CGFloat {
        let rgb = usingColorSpace(.sRGB)!
        func linear(_ value: CGFloat) -> CGFloat {
            value <= 0.04045 ? value / 12.92 : pow((value + 0.055) / 1.055, 2.4)
        }
        return 0.2126 * linear(rgb.redComponent) + 0.7152 * linear(rgb.greenComponent) + 0.0722 * linear(rgb.blueComponent)
    }

    // The two contrast ratios intersect at sqrt(0.05 × 1.05) − 0.05.
    var contrastingText: NSColor { relativeLuminance > 0.179 ? .black : .white }
}

private extension CGRect {
    var isFinite: Bool {
        origin.x.isFinite && origin.y.isFinite && width.isFinite && height.isFinite
    }
}
