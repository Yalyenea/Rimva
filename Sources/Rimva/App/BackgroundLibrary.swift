import AppKit
import Combine
import ImageIO
import RimvaCore
import UniformTypeIdentifiers

struct BackgroundAsset: Identifiable, Hashable {
    let url: URL
    let name: String
    var id: String { url.path }

    init(url: URL, name: String? = nil) {
        self.url = url.standardizedFileURL
        self.name = name ?? url.deletingPathExtension().lastPathComponent
    }
}

@MainActor
final class BackgroundLibrary: ObservableObject {
    struct ScanResult {
        let images: [BackgroundAsset]
        let folders: [String: [BackgroundAsset]]
        let wallpapers: [BackgroundAsset]
        let unreadableFolder: String?
    }
    typealias Scanner = @Sendable ([URL], [URL]) throws -> ScanResult

    static let shared = BackgroundLibrary()
    @Published private(set) var images: [BackgroundAsset] = []
    @Published private(set) var folders: [URL] = []
    @Published private(set) var wallpapers: [BackgroundAsset] = []
    @Published private(set) var missingImages: [URL] = []
    @Published private(set) var isLoading = false
    @Published private(set) var revision = 0
    private var unreadableFolder: String?
    var error: String? { unreadableFolder.map { L("无法读取图片文件夹：%@", $0) } }

    private let storage: UserDefaults
    private let scanner: Scanner
    private var imageURLs: [URL] = []
    private var folderAssets: [String: [BackgroundAsset]] = [:]
    private var refreshTask: Task<Void, Error>?
    private var generation = 0

    init(storage: UserDefaults = .standard, scanner: @escaping Scanner = { try BackgroundLibrary.scanAssets($0, $1) }) {
        self.storage = storage
        self.scanner = scanner
        imageURLs = (storage.stringArray(forKey: "backgroundImagePaths") ?? []).map { URL(fileURLWithPath: $0) }
        folders = (storage.stringArray(forKey: "backgroundFolderPaths") ?? []).map { URL(fileURLWithPath: $0, isDirectory: true) }
        refresh()
    }

    deinit { refreshTask?.cancel() }

    func addImages() {
        let panel = NSOpenPanel()
        panel.title = L("添加背景图片")
        panel.prompt = L("添加")
        panel.allowedContentTypes = Self.supportedTypes
        panel.allowsMultipleSelection = true
        panel.canChooseDirectories = false
        guard panel.runModal() == .OK else { return }
        imageURLs = Self.unique(imageURLs + panel.urls)
        storage.set(imageURLs.map(\.path), forKey: "backgroundImagePaths")
        refresh()
    }

    func addFolder() {
        let panel = NSOpenPanel()
        panel.title = L("添加图片文件夹")
        panel.prompt = L("添加")
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = true
        guard panel.runModal() == .OK else { return }
        folders = Self.unique(folders + panel.urls)
        storage.set(folders.map(\.path), forKey: "backgroundFolderPaths")
        refresh()
    }

    func removeImage(_ url: URL) {
        imageURLs.removeAll { $0.standardizedFileURL == url.standardizedFileURL }
        storage.set(imageURLs.map(\.path), forKey: "backgroundImagePaths")
        refresh()
    }

    func removeFolder(_ url: URL) {
        folders.removeAll { $0.standardizedFileURL == url.standardizedFileURL }
        storage.set(folders.map(\.path), forKey: "backgroundFolderPaths")
        refresh()
    }

    func assets(in folder: URL) -> [BackgroundAsset] {
        folderAssets[folder.standardizedFileURL.path] ?? []
    }

    @discardableResult
    func refresh() -> Task<Void, Error> {
        cancelRefresh()
        isLoading = true
        let currentGeneration = generation
        let imageURLs = imageURLs
        let folders = folders
        let scanner = scanner
        // File trees can contain thousands of originals; enumerate without blocking the editor.
        let task = Task { [weak self] in
            defer { if self?.generation == currentGeneration { self?.isLoading = false } }
            try Task.checkCancellation()
            let scan = Task.detached(priority: .utility) { try scanner(imageURLs, folders) }
            // Detached work does not inherit cancellation from the task awaiting its value.
            let result = try await withTaskCancellationHandler {
                try await scan.value
            } onCancel: {
                scan.cancel()
            }
            try Task.checkCancellation()
            guard let self, self.generation == currentGeneration else { return }
            self.images = result.images
            let found = Set(result.images.map(\.id))
            self.missingImages = imageURLs.filter { !found.contains($0.standardizedFileURL.path) }
            self.folderAssets = result.folders
            self.wallpapers = result.wallpapers
            self.unreadableFolder = result.unreadableFolder
            self.revision += 1
            NotificationCenter.default.post(name: .rimvaBackgroundLibraryChanged, object: self)
        }
        refreshTask = task
        return task
    }

    func cancelRefresh() {
        generation += 1
        refreshTask?.cancel()
        refreshTask = nil
        isLoading = false
    }

    nonisolated static func scanAssets(_ imageURLs: [URL], _ folders: [URL]) throws -> ScanResult {
        let images = try sortedAssets(imageURLs.filter {
            try Task.checkCancellation()
            return isImage($0)
        })
        var contents: [String: [BackgroundAsset]] = [:]
        var unreadableFolder: String?
        for folder in folders {
            try Task.checkCancellation()
            let scan = try scan(folder, system: false)
            contents[folder.standardizedFileURL.path] = scan.assets
            if scan.failed { unreadableFolder = folder.lastPathComponent }
        }
        var wallpaperURLs: [URL] = []
        for root in wallpaperRoots {
            try Task.checkCancellation()
            wallpaperURLs.append(contentsOf: try scan(root, system: true).assets.map(\.url))
        }
        return ScanResult(images: images, folders: contents, wallpapers: try sortedAssets(wallpaperURLs),
                          unreadableFolder: unreadableFolder)
    }

    nonisolated private static var wallpaperRoots: [URL] {
        [
            "/System/Library/Desktop Pictures",
            "/Library/Desktop Pictures",
            NSHomeDirectory() + "/Library/Desktop Pictures",
            "/System/Library/AssetsV2/com_apple_MobileAsset_DesktopPicture",
            "/System/Library/AssetsV2/PreinstalledAssetsV2/com_apple_MobileAsset_DesktopPicture"
        ].map { URL(fileURLWithPath: $0, isDirectory: true) }
    }

    nonisolated private static func scan(_ folder: URL, system: Bool) throws -> (assets: [BackgroundAsset], failed: Bool) {
        try Task.checkCancellation()
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: folder.path, isDirectory: &isDirectory), isDirectory.boolValue else {
            return ([], !system)
        }
        var failed = false
        guard let iterator = FileManager.default.enumerator(
            at: folder, includingPropertiesForKeys: [.isRegularFileKey, .isDirectoryKey],
            options: [], errorHandler: { _, _ in failed = true; return !Task.isCancelled }
        ) else { return ([], !system) }
        var urls: [URL] = []
        for case let url as URL in iterator {
            try Task.checkCancellation()
            let name = url.lastPathComponent.lowercased()
            if system, name == ".thumbnails" || name.contains("thumbnail") {
                iterator.skipDescendants()
                continue
            }
            if isImage(url) { urls.append(url) }
        }
        return (try sortedAssets(urls), failed)
    }

    nonisolated private static func isImage(_ url: URL) -> Bool {
        guard let type = UTType(filenameExtension: url.pathExtension),
              supportedTypes.contains(where: { type.conforms(to: $0) }) else { return false }
        return (try? url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true
    }

    nonisolated private static let supportedTypes = (CGImageSourceCopyTypeIdentifiers() as! [String]).compactMap { UTType($0) }

    nonisolated private static func unique(_ urls: [URL]) -> [URL] {
        var seen = Set<String>()
        return urls.map(\.standardizedFileURL).filter { seen.insert($0.path).inserted }
    }

    nonisolated private static func sortedAssets(_ urls: [URL]) throws -> [BackgroundAsset] {
        var seen = Set<String>()
        var assets: [BackgroundAsset] = []
        for url in urls {
            try Task.checkCancellation()
            let asset = BackgroundAsset(url: url)
            if seen.insert(asset.id).inserted { assets.append(asset) }
        }
        try Task.checkCancellation()
        return try assets.sorted {
            try Task.checkCancellation()
            let order = $0.name.localizedStandardCompare($1.name)
            return order == .orderedSame ? $0.id < $1.id : order == .orderedAscending
        }
    }
}

extension Notification.Name {
    static let rimvaBackgroundLibraryChanged = Notification.Name("rimvaBackgroundLibraryChanged")
}
