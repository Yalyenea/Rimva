import Foundation

struct CLIInstallation {
    static let current = CLIInstallation(
        launcher: Bundle.main.bundleURL.appendingPathComponent("Contents/Resources/rimva"),
        link: FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".local/bin/rimva")
    )

    let launcher: URL
    let link: URL

    var isInstalled: Bool {
        (try? FileManager.default.destinationOfSymbolicLink(atPath: link.path)) == launcher.path
    }

    func setInstalled(_ enabled: Bool) throws {
        let files = FileManager.default
        guard enabled != isInstalled else { return }
        if enabled {
            guard files.isExecutableFile(atPath: launcher.path) else {
                throw CocoaError(.fileReadNoSuchFile, userInfo: [NSFilePathErrorKey: launcher.path])
            }
            try files.createDirectory(at: link.deletingLastPathComponent(), withIntermediateDirectories: true)
            try files.createSymbolicLink(at: link, withDestinationURL: launcher)
        } else {
            try files.removeItem(at: link)
        }
    }
}
