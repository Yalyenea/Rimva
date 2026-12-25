import Foundation
import RimvaCore

enum RimvaCLI {
    private static var help: String {
        """
        \(L("用法：rimva beautify <image> [-o <output.png>]"))

        \(L("将 Rimva 当前样式应用于 PNG 或 JPEG 图片。"))
        \(L("默认在原图旁生成 <name>-rimva.png，不覆盖已有文件。"))
        """
    }

    @MainActor static func run(_ arguments: [String]) -> Int32 {
        let preferences = Preferences.shared
        if arguments.isEmpty || [["-h"], ["--help"], ["beautify", "-h"], ["beautify", "--help"]].contains(arguments) {
            print(help)
            return 0
        }
        do {
            let command = try Beautify(arguments)
            try command.export(style: preferences.defaultStyle, appearance: preferences.renderAppearance)
            print(command.output.path)
            return 0
        } catch {
            FileHandle.standardError.write(Data("rimva: \(error.localizedDescription)\n".utf8))
            return error is UsageError ? 64 : 1
        }
    }

    private enum UsageError: LocalizedError {
        case arguments, outputFormat

        var errorDescription: String? {
            switch self {
            case .arguments: L("用法：rimva beautify <image> [-o <output.png>]")
            case .outputFormat: L("输出文件名须以 .png 结尾。")
            }
        }
    }

    struct Beautify {
        let input: URL
        let output: URL

        init(_ arguments: [String]) throws {
            guard arguments.first == "beautify" else { throw UsageError.arguments }
            var paths = arguments.dropFirst()
            var source: URL?
            var destination: URL?
            while let argument = paths.popFirst() {
                if argument == "-o" || argument == "--output" {
                    guard destination == nil, let path = paths.popFirst(), !path.isEmpty, !path.hasPrefix("-") else {
                        throw UsageError.arguments
                    }
                    destination = URL(fileURLWithPath: path)
                } else {
                    guard source == nil, !argument.isEmpty, !argument.hasPrefix("-") else { throw UsageError.arguments }
                    source = URL(fileURLWithPath: argument)
                }
            }
            guard let source else { throw UsageError.arguments }
            input = source
            output = destination ?? source.deletingLastPathComponent()
                .appendingPathComponent(source.deletingPathExtension().lastPathComponent + "-rimva.png")
            guard output.pathExtension.lowercased() == "png" else { throw UsageError.outputFormat }
        }

        func export(style: BackgroundStyle, appearance: RenderAppearance) throws {
            _ = try input.checkResourceIsReachable()
            let image = try ImageExporter.read(input)
            let rendered = try ImageRenderer.render(image: image, state: EditState(), style: style, appearance: appearance)
            try ImageExporter.saveNewPNG(ImageExporter.png(rendered), to: output)
        }
    }
}
