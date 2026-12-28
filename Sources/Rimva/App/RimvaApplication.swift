#if !arch(arm64)
#error("Rimva requires Apple silicon (arm64).")
#endif

import AppKit

@main
enum RimvaApplication {
    @MainActor static func main() {
        let application = NSApplication.shared
        if CommandLine.arguments.dropFirst().first == "--cli" {
            application.setActivationPolicy(.prohibited)
            exit(RimvaCLI.run(Array(CommandLine.arguments.dropFirst(2))))
        }
        let controller = AppController()
        application.delegate = controller
        withExtendedLifetime(controller) { application.run() }
    }
}
