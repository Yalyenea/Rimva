import Foundation
import CoreGraphics

public enum BackgroundPreset: String, CaseIterable, Codable, Identifiable {
    case dawn = "晨曦"
    case rose = "玫瑰"
    case iris = "鸢尾"
    case foam = "泡沫"
    case pine = "松林"
    case moon = "月夜"
    case dawnAbstract = "晨曦·抽象"
    case roseAbstract = "玫瑰·抽象"
    case irisAbstract = "鸢尾·抽象"
    case foamAbstract = "泡沫·抽象"
    case pineAbstract = "松林·抽象"
    case moonAbstract = "月夜·抽象"

    public var id: String { rawValue }
    public var name: String { L(String(rawValue.split(separator: "·")[0])) }
    public var variantTitle: String { L(isAbstract ? "抽象" : "渐变") }
    public var title: String { L("%@ · %@", name, variantTitle) }
    private var isAbstract: Bool { rawValue.contains("·") }

    private var resourceName: String {
        let color: String
        switch self {
        case .dawn, .dawnAbstract: color = "dawn"
        case .rose, .roseAbstract: color = "rose"
        case .iris, .irisAbstract: color = "iris"
        case .foam, .foamAbstract: color = "foam"
        case .pine, .pineAbstract: color = "pine"
        case .moon, .moonAbstract: color = "moon"
        }
        return "\(color)-\(isAbstract ? "abstract" : "gradient")"
    }

    public var imageURL: URL {
        // Presets are required package assets, independent of the user's image library.
        guard let url = Bundle.rimvaCore.url(forResource: resourceName, withExtension: "heic") else {
            preconditionFailure("Missing bundled preset: \(resourceName).heic")
        }
        return url
    }
}

public enum ShadowStyle: String, CaseIterable, Codable {
    case off, light, standard

    public var title: String {
        switch self {
        case .off: L("关")
        case .light: L("轻")
        case .standard: L("标准")
        }
    }
}

public enum RenderAppearance: String, Codable {
    case light, dark
}

public enum BackgroundSource: String, Codable, CaseIterable {
    case preset, image
}

public enum BackgroundFill: Codable, Equatable {
    case preset(BackgroundPreset)
    case solid(String)
    case image(String?)

    public var imagePath: String? {
        if case .image(let path) = self { return path }
        return nil
    }
}

public struct BackgroundStyle: Equatable, Codable {
    public static let paddingPresets: [Double] = [0, 32, 64, 96, 128, 160]

    public var enabled: Bool
    public var preset: BackgroundPreset
    public var customHex: String?
    public var padding: Double
    public var rounded: Bool
    public var radius: Double
    public var backgroundRadius: Double
    public var shadow: ShadowStyle
    public var contentOpacity: Double
    public var source: BackgroundSource
    public var lightImagePath: String?
    public var nightFill: BackgroundFill?
    public var darkImagePath: String? {
        get { nightFill?.imagePath }
        set { nightFill = newValue.map { .image($0) } }
    }
    public var followsAppearance: Bool

    public init(
        enabled: Bool = true,
        preset: BackgroundPreset = .iris,
        customHex: String? = nil,
        padding: Double = 48,
        rounded: Bool = true,
        radius: Double = 16,
        backgroundRadius: Double = 0,
        shadow: ShadowStyle = .light,
        contentOpacity: Double = 1,
        source: BackgroundSource = .preset,
        lightImagePath: String? = nil,
        darkImagePath: String? = nil,
        followsAppearance: Bool = true
    ) {
        self.enabled = enabled
        self.preset = preset
        self.customHex = customHex
        self.padding = padding
        self.rounded = rounded
        self.radius = radius
        self.backgroundRadius = backgroundRadius
        self.shadow = shadow
        self.contentOpacity = contentOpacity
        self.source = source
        self.lightImagePath = lightImagePath
        self.nightFill = darkImagePath.map { .image($0) }
        self.followsAppearance = followsAppearance
    }

    private enum CodingKeys: String, CodingKey {
        case enabled, preset, customHex, padding, rounded, radius, backgroundRadius, shadow, contentOpacity
        case source, lightImagePath, nightFill, followsAppearance
    }
    private enum ImageKeys: String, CodingKey { case darkImagePath }

    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        enabled = try values.decode(Bool.self, forKey: .enabled)
        preset = try values.decode(BackgroundPreset.self, forKey: .preset)
        customHex = try values.decodeIfPresent(String.self, forKey: .customHex)
        padding = try values.decode(Double.self, forKey: .padding)
        rounded = try values.decode(Bool.self, forKey: .rounded)
        radius = try values.decode(Double.self, forKey: .radius)
        // Existing styles keep their square outer frame until the user rounds it.
        backgroundRadius = try values.decodeIfPresent(Double.self, forKey: .backgroundRadius) ?? 0
        shadow = try values.decode(ShadowStyle.self, forKey: .shadow)
        // Saved styles from before opacity controls must retain their original appearance.
        contentOpacity = try values.decodeIfPresent(Double.self, forKey: .contentOpacity) ?? 1
        // Existing preferences predate image backgrounds and retain their preset appearance.
        source = try values.decodeIfPresent(BackgroundSource.self, forKey: .source) ?? .preset
        lightImagePath = try values.decodeIfPresent(String.self, forKey: .lightImagePath)
        nightFill = try values.decodeIfPresent(BackgroundFill.self, forKey: .nightFill)
        if nightFill == nil, source == .image {
            // Only image mode used the old night path. A preset could have a stale path.
            let images = try decoder.container(keyedBy: ImageKeys.self)
            if let path = try images.decodeIfPresent(String.self, forKey: .darkImagePath) { nightFill = .image(path) }
        }
        followsAppearance = try values.decodeIfPresent(Bool.self, forKey: .followsAppearance) ?? true
    }

    public func fill(for appearance: RenderAppearance) -> BackgroundFill {
        if followsAppearance, appearance == .dark, let nightFill { return nightFill }
        if source == .image { return .image(lightImagePath ?? darkImagePath) }
        if let customHex { return .solid(customHex) }
        return .preset(preset)
    }

    public mutating func setFill(_ fill: BackgroundFill, for appearance: RenderAppearance) {
        if followsAppearance, appearance == .dark {
            if source == .image, lightImagePath == nil { lightImagePath = darkImagePath }
            nightFill = fill
            return
        }
        switch fill {
        case .preset(let value):
            source = .preset; preset = value; customHex = nil
        case .solid(let hex):
            source = .preset; customHex = hex
        case .image(let path):
            source = .image; lightImagePath = path
        }
    }

    public mutating func useDayFillAtNight() {
        if source == .image, lightImagePath == nil { lightImagePath = darkImagePath }
        nightFill = nil
    }
}

public enum AnnotationKind: String, Codable, CaseIterable {
    case arrow, rectangle, text, number, redact, line, ellipse, triangle

    package var usesEndpoints: Bool { self == .arrow || self == .line }

    package var supportsLineWidth: Bool {
        switch self {
        case .arrow, .line, .rectangle, .ellipse, .triangle: true
        case .text, .number, .redact: false
        }
    }
}

public struct Annotation: Identifiable, Equatable {
    public var id: UUID
    public var kind: AnnotationKind
    public var start: CGPoint
    public var end: CGPoint
    public var text: String
    public var colorHex: String
    public var lineWidth: Double
    public var fontSize: Double
    public var number: Int

    public init(
        kind: AnnotationKind,
        start: CGPoint,
        end: CGPoint,
        id: UUID = UUID(),
        text: String = "",
        colorHex: String = "#EB6F92",
        lineWidth: Double = 4,
        fontSize: Double = 24,
        number: Int = 1
    ) {
        self.id = id
        self.kind = kind
        self.start = start
        self.end = end
        self.text = text
        self.colorHex = colorHex
        self.lineWidth = lineWidth
        self.fontSize = fontSize
        self.number = number
    }

    /// Coordinates always remain in the original image, including after a crop.
    public var rect: CGRect {
        CGRect(
            x: min(start.x, end.x),
            y: min(start.y, end.y),
            width: abs(end.x - start.x),
            height: abs(end.y - start.y)
        )
    }

    package var numberBounds: CGRect {
        let diameter = min(rect.width, rect.height)
        return CGRect(x: rect.midX - diameter / 2, y: rect.midY - diameter / 2, width: diameter, height: diameter)
    }

    package var arrowheadLength: CGFloat {
        min(max(CGFloat(lineWidth) * 3.5, 12), hypot(end.x - start.x, end.y - start.y) * 0.6)
    }

    /// Both drawing and selection use these paths in original image coordinates.
    package var shapePath: CGPath {
        let path = CGMutablePath()
        switch kind {
        case .rectangle, .text: path.addRect(rect)
        case .redact: path.addRect(rect.integral)
        case .ellipse: path.addEllipse(in: rect)
        case .number: path.addEllipse(in: numberBounds)
        case .triangle:
            // Image coordinates run downward, so the apex stays at minY in every drag direction.
            path.move(to: CGPoint(x: rect.midX, y: rect.minY))
            path.addLine(to: CGPoint(x: rect.maxX, y: rect.maxY))
            path.addLine(to: CGPoint(x: rect.minX, y: rect.maxY))
            path.closeSubpath()
        case .arrow, .line:
            let dx = end.x - start.x, dy = end.y - start.y
            guard start != end else { return path }
            path.move(to: start)
            path.addLine(to: end)
            guard kind == .arrow else { return path }
            let head = arrowheadLength
            let angle = atan2(dy, dx)
            for delta in [-CGFloat.pi / 6, CGFloat.pi / 6] {
                path.move(to: end)
                path.addLine(to: CGPoint(x: end.x - cos(angle + delta) * head,
                                         y: end.y - sin(angle + delta) * head))
            }
        }
        return path
    }

    public func moved(by offset: CGSize) -> Self {
        var result = self
        result.start.x += offset.width
        result.start.y += offset.height
        result.end.x += offset.width
        result.end.y += offset.height
        return result
    }
}

public struct EditState: Equatable {
    public var crop: CGRect?
    public var annotations: [Annotation]
    public var windowBounds: CGRect?

    public init(crop: CGRect? = nil, annotations: [Annotation] = [], windowBounds: CGRect? = nil) {
        self.crop = crop
        self.annotations = annotations
        self.windowBounds = windowBounds
    }
}
