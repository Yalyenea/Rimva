import RimvaCore
import XCTest
@testable import Rimva

final class CLITests: XCTestCase {
    private let folder = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        .deletingLastPathComponent().appendingPathComponent(".tmp/cli-tests-\(UUID().uuidString)")

    func testInstallAndUninstallLeaveOtherCommandsAlone() throws {
        let files = FileManager.default
        let link = folder.appendingPathComponent("bin/rimva")
        let installation = CLIInstallation(launcher: URL(fileURLWithPath: "/bin/zsh"), link: link)
        defer { try? files.removeItem(at: folder) }
        XCTAssertFalse(installation.isInstalled)
        try installation.setInstalled(true)
        XCTAssertTrue(installation.isInstalled)
        XCTAssertEqual(try files.destinationOfSymbolicLink(atPath: link.path), installation.launcher.path)
        try installation.setInstalled(false)
        XCTAssertFalse(files.fileExists(atPath: link.path))

        let other = folder.appendingPathComponent("missing")
        try files.createSymbolicLink(at: link, withDestinationURL: other)
        XCTAssertThrowsError(try installation.setInstalled(true))
        try installation.setInstalled(false)
        XCTAssertEqual(try files.destinationOfSymbolicLink(atPath: link.path), other.path)
        try files.removeItem(at: link)
        try Data("other".utf8).write(to: link)
        XCTAssertThrowsError(try installation.setInstalled(true))
        try installation.setInstalled(false)
        XCTAssertEqual(try String(contentsOf: link, encoding: .utf8), "other")
    }

    func testBeautifyAppliesStyleAndProtectsExistingImages() throws {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let input = folder.appendingPathComponent("样图 1.jpg")
        let sample = try XCTUnwrap(SampleImage.make()?.cropping(to: CGRect(x: 0, y: 0, width: 80, height: 60)))
        try ImageExporter.encode(sample, as: .jpeg).write(to: input)
        let command = try RimvaCLI.Beautify(["beautify", input.path])
        XCTAssertEqual(command.output.lastPathComponent, "样图 1-rimva.png")
        let style = BackgroundStyle(padding: 17, radius: 5, backgroundRadius: 8, contentOpacity: 0.6)
        try command.export(style: style, appearance: .dark)
        let result = try ImageExporter.read(command.output)
        XCTAssertEqual(result.width, 114)
        XCTAssertEqual(result.height, 94)

        let bytes = try Data(contentsOf: command.output)
        let overwrite = try RimvaCLI.Beautify(["beautify", command.output.path, "-o", command.output.path])
        XCTAssertThrowsError(try overwrite.export(style: style, appearance: .dark)) { error in
            XCTAssertEqual((error as? CocoaError)?.code, .fileWriteFileExists)
        }
        XCTAssertEqual(try Data(contentsOf: command.output), bytes)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: folder.path).count, 2)
    }

    func testBeautifyRejectsAmbiguousArgumentsAndNonPNGOutput() {
        for arguments in [[], ["one.png", "two.png"], ["one.png", "-o"], ["-o", "two.png"],
                          ["one.png", "-o", "two.jpg"], ["one.png", "--unknown"],
                          ["one.png", "-o", "a.png", "--output", "b.png"]] {
            XCTAssertThrowsError(try RimvaCLI.Beautify(["beautify"] + arguments), "\(arguments)")
        }
    }
}
