import AppKit
import Combine
import RimvaCore
import Sparkle

@MainActor
final class AppUpdates: NSObject, ObservableObject, SPUUpdaterDelegate, @MainActor SPUStandardUserDriverDelegate {
    enum Mode: CaseIterable {
        case manual, notify, automatic

        var title: String {
            switch self {
            case .manual: L("手动")
            case .notify: L("提醒")
            case .automatic: L("自动安装")
            }
        }
    }

    private lazy var controller = SPUStandardUpdaterController(
        startingUpdater: false, updaterDelegate: self, userDriverDelegate: self
    )
    private var isCapturing: () -> Bool = { false }
    @Published private(set) var canCheck = false
    @Published private(set) var mode: Mode = .notify
    @Published private var pendingVersion: String?
    let version: String?
    let modes: [Mode]

    init(info: [String: Any]? = Bundle.main.infoDictionary) {
        version = info?["CFBundleShortVersionString"] as? String
        modes = info?["SUAllowsAutomaticUpdates"] as? Bool == false ? [.manual, .notify] : Mode.allCases
    }

    var checkTitle: String {
        if let pendingVersion { return L("更新至 %@…", pendingVersion) }
        return L("检查更新…")
    }

    // Only the GUI starts an update cycle. The CLI and previews never contact the feed.
    func start(isCapturing: @escaping () -> Bool) {
        self.isCapturing = isCapturing
        let updater = controller.updater
        updater.publisher(for: \.canCheckForUpdates).assign(to: &$canCheck)
        updater.publisher(for: \.automaticallyChecksForUpdates)
            .combineLatest(updater.publisher(for: \.automaticallyDownloadsUpdates))
            .map { checks, downloads in checks ? (downloads ? Mode.automatic : .notify) : .manual }
            .removeDuplicates()
            .assign(to: &$mode)
        controller.startUpdater()
    }

    func setMode(_ selection: Mode) {
        guard selection != mode, modes.contains(selection) else { return }
        let updater = controller.updater
        // Sparkle won't change the download preference while automatic checks are disabled.
        if selection == .manual {
            updater.automaticallyDownloadsUpdates = false
            updater.automaticallyChecksForUpdates = false
        } else {
            updater.automaticallyChecksForUpdates = true
            updater.automaticallyDownloadsUpdates = selection == .automatic
        }
    }

    func checkForUpdates() {
        guard canCheck else { return }
        controller.checkForUpdates(nil)
    }

    var supportsGentleScheduledUpdateReminders: Bool { true }

    func standardUserDriverShouldHandleShowingScheduledUpdate(_ update: SUAppcastItem,
                                                             andInImmediateFocus immediateFocus: Bool) -> Bool {
        // A background login or an active capture must not bring the update alert to the front.
        !isCapturing() && NSApp.modalWindow == nil && (!immediateFocus || NSApp.isActive)
    }

    func standardUserDriverWillHandleShowingUpdate(_ handled: Bool, forUpdate update: SUAppcastItem,
                                                   state: SPUUserUpdateState) {
        if !state.userInitiated { pendingVersion = update.displayVersionString }
    }

    func standardUserDriverWillFinishUpdateSession() {
        pendingVersion = nil
    }

    func updaterShouldRelaunchApplication(_ updater: SPUUpdater) -> Bool {
        !isCapturing()
    }
}
