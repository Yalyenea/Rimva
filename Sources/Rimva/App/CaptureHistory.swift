import Combine
import CoreGraphics
import CryptoKit
import Foundation
import RimvaCore

/// Original captures are kept on disk; only images awaiting a successful write stay in memory.
@MainActor final class CaptureHistory: ObservableObject {
    struct Entry: Identifiable, Equatable, Sendable {
        let id: UUID
        let createdAt: Date
        let fileURL: URL
        let savedFileURL: URL?
        let windowBounds: CGRect?
        let isArchive: Bool

        init(id: UUID, createdAt: Date, fileURL: URL, savedFileURL: URL? = nil, windowBounds: CGRect? = nil,
             isArchive: Bool = true) {
            self.id = id
            self.createdAt = createdAt
            self.fileURL = fileURL
            self.savedFileURL = savedFileURL
            self.windowBounds = windowBounds
            self.isArchive = isArchive
        }

        var name: String? { isArchive ? savedFileURL?.lastPathComponent : fileURL.lastPathComponent }
        var date: String {
            createdAt.formatted(Date.FormatStyle(date: .numeric, time: .shortened).locale(L10n.locale))
        }

        func matches(_ query: String) -> Bool {
            if name?.localizedStandardContains(query) == true || date.localizedStandardContains(query) { return true }
            let localDay = createdAt.formatted(Date.ISO8601FormatStyle(timeZone: .current).year().month().day())
            return localDay.contains(query)
        }
    }

    private struct Metadata: Codable {
        let savedFileURL: URL?
        let windowBounds: CGRect?
    }

    @Published private(set) var entries: [Entry] = []
    @Published private(set) var isLoading = false
    @Published private(set) var refreshID = UUID()
    @Published private(set) var failedWrites: Set<UUID> = []
    var onError: ((Error) -> Void)?
    var hasFailedWrites: Bool { !failedWrites.isEmpty }

    private let directory: URL
    private var pendingImages: [UUID: CGImage] = [:]
    private var pendingWrites: [UUID: Task<Void, Never>] = [:]
    private var loadingCount = 0
    private var loadGeneration = 0
    nonisolated private static let filenamePrefix = "rimva-capture-"

    init(directory: URL = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("Rimva/Captures", isDirectory: true)) {
        self.directory = directory
    }

    func load(savedDirectory: URL? = nil) async throws {
        loadGeneration += 1
        let generation = loadGeneration
        loadingCount += 1
        isLoading = true
        defer {
            loadingCount -= 1
            isLoading = loadingCount > 0
        }
        let directory = directory
        let persisted = Set(entries.compactMap { pendingImages[$0.id] == nil ? $0.id : nil })
        let scan = Task.detached(priority: .utility) {
            let archived = try Self.readArchivedEntries(in: directory)
            let saved = try savedDirectory.map { try Self.readSavedEntries(in: $0) } ?? []
            return (archived, saved)
        }
        let loaded = try await withTaskCancellationHandler { try await scan.value } onCancel: { scan.cancel() }
        try Task.checkCancellation()
        // Folder changes can finish out of order; only the latest request controls the visible list.
        guard generation == loadGeneration else { return }
        // Keep pending and newly arrived captures, without resurrecting files
        // that were removed in Finder before this refresh.
        var archived = Dictionary(loaded.0.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        for entry in entries where !persisted.contains(entry.id) { archived[entry.id] = entry }
        let representedPaths = Set(archived.values.flatMap { entry in
            [entry.fileURL, entry.savedFileURL].compactMap { $0?.standardizedFileURL.path }
        })
        entries = Self.sorted(Array(archived.values) + loaded.1.filter {
            !representedPaths.contains($0.fileURL.standardizedFileURL.path)
        })
        refreshID = UUID()
    }

    @discardableResult func record(_ image: CGImage, savedFile: URL? = nil, windowBounds: CGRect? = nil) -> Entry {
        let id = UUID()
        let entry = Entry(id: id, createdAt: Date(),
                          fileURL: directory.appendingPathComponent("\(Self.filenamePrefix)\(id.uuidString).png"),
                          savedFileURL: savedFile?.standardizedFileURL, windowBounds: windowBounds)
        pendingImages[id] = image
        entries = Self.sorted(entries.filter {
            entry.savedFileURL == nil || $0.fileURL.standardizedFileURL != entry.savedFileURL
        } + [entry])
        write(image, for: entry)
        return entry
    }

    func retryFailedWrites() {
        for entry in entries where failedWrites.contains(entry.id) {
            guard let image = pendingImages[entry.id], pendingWrites[entry.id] == nil else { continue }
            failedWrites.remove(entry.id)
            write(image, for: entry)
        }
    }

    private func write(_ image: CGImage, for entry: Entry) {
        let directory = directory, id = entry.id
        pendingWrites[id] = Task { [weak self] in
            let result = await Task.detached(priority: .utility) { () -> Result<Void, Error> in
                Result {
                    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
                    try ImageExporter.save(image, to: entry.fileURL)
                    // Atomic writes create a new inode; set its date after the final replacement.
                    try FileManager.default.setAttributes([.creationDate: entry.createdAt], ofItemAtPath: entry.fileURL.path)
                    if entry.savedFileURL != nil || entry.windowBounds != nil {
                        let association = Metadata(savedFileURL: entry.savedFileURL, windowBounds: entry.windowBounds)
                        try JSONEncoder().encode(association).write(to: Self.associationURL(for: entry.fileURL), options: .atomic)
                    }
                }
            }.value
            guard let self else { return }
            self.pendingWrites[id] = nil
            switch result {
            case .success:
                self.pendingImages[id] = nil
            case let .failure(error):
                // Retain an unsaved original so a disk error cannot discard the capture.
                self.failedWrites.insert(id)
                self.onError?(error)
            }
        }
    }

    func flush() async {
        while !pendingWrites.isEmpty {
            let writes = Array(pendingWrites.values)
            for write in writes { await write.value }
        }
    }

    func originalFileURL(for entry: Entry) async -> URL? {
        await pendingWrites[entry.id]?.value
        return pendingImages[entry.id] == nil ? entry.fileURL : nil
    }

    func image(for entry: Entry) async throws -> CGImage {
        try Task.checkCancellation()
        if let image = pendingImages[entry.id] { return image }
        let decode = Task.detached(priority: .userInitiated) {
            try ImageExporter.read(entry.fileURL)
        }
        return try await withTaskCancellationHandler { try await decode.value } onCancel: { decode.cancel() }
    }

    func preview(for entry: Entry) async throws -> (image: CGImage, size: CGSize) {
        let pendingImage = pendingImages[entry.id]
        let decode = Task.detached(priority: .utility) {
            try Task.checkCancellation()
            if let pendingImage {
                // Pending captures already have pixels; scale directly instead of encoding a second full PNG.
                let scale = min(1, 360 / CGFloat(max(pendingImage.width, pendingImage.height)))
                let width = max(1, Int((CGFloat(pendingImage.width) * scale).rounded()))
                let height = max(1, Int((CGFloat(pendingImage.height) * scale).rounded()))
                guard let colorSpace = CGColorSpace(name: CGColorSpace.sRGB),
                      let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8,
                                              bytesPerRow: 0, space: colorSpace,
                                              bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else {
                    throw ExportError.undecodable
                }
                context.interpolationQuality = .high
                context.draw(pendingImage, in: CGRect(x: 0, y: 0, width: width, height: height))
                guard let thumbnail = context.makeImage() else { throw ExportError.undecodable }
                return (image: thumbnail, size: CGSize(width: pendingImage.width, height: pendingImage.height))
            }
            return try ImageExporter.readFile(entry.fileURL, maximum: 360)
        }
        return try await withTaskCancellationHandler { try await decode.value } onCancel: { decode.cancel() }
    }

    nonisolated private static func files(in directory: URL) throws -> [URL] {
        let keys: Set<URLResourceKey> = [.creationDateKey, .isRegularFileKey]
        do {
            return try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: Array(keys))
        } catch let error as NSError where error.domain == NSCocoaErrorDomain
            && [NSFileNoSuchFileError, NSFileReadNoSuchFileError].contains(error.code) {
            return []
        }
    }

    nonisolated private static func readArchivedEntries(in directory: URL) throws -> [Entry] {
        try files(in: directory).compactMap { url in
            try Task.checkCancellation()
            let name = url.deletingPathExtension().lastPathComponent
            guard url.pathExtension == "png", name.hasPrefix(filenamePrefix),
                  let id = UUID(uuidString: String(name.dropFirst(filenamePrefix.count))) else { return nil }
            let values = try url.resourceValues(forKeys: [.creationDateKey, .isRegularFileKey])
            guard values.isRegularFile == true else { return nil }
            guard let createdAt = values.creationDate else {
                throw CocoaError(.fileReadUnknown, userInfo: [NSURLErrorKey: url])
            }
            let association: Metadata?
            do {
                association = try JSONDecoder().decode(Metadata.self,
                                                      from: Data(contentsOf: associationURL(for: url)))
            } catch let error as NSError where error.domain == NSCocoaErrorDomain
                && [NSFileNoSuchFileError, NSFileReadNoSuchFileError].contains(error.code) {
                association = nil
            }
            return Entry(id: id, createdAt: createdAt, fileURL: url, savedFileURL: association?.savedFileURL,
                         windowBounds: association?.windowBounds)
        }
    }

    nonisolated private static func readSavedEntries(in directory: URL) throws -> [Entry] {
        try files(in: directory).compactMap { url in
            try Task.checkCancellation()
            guard ["png", "jpg", "jpeg"].contains(url.pathExtension.lowercased()) else { return nil }
            let values = try url.resourceValues(forKeys: [.creationDateKey, .isRegularFileKey])
            guard values.isRegularFile == true else { return nil }
            guard let createdAt = values.creationDate else {
                throw CocoaError(.fileReadUnknown, userInfo: [NSURLErrorKey: url])
            }
            let url = url.standardizedFileURL
            return Entry(id: stableID(for: url), createdAt: createdAt, fileURL: url, isArchive: false)
        }
    }

    nonisolated private static func associationURL(for original: URL) -> URL {
        original.deletingPathExtension().appendingPathExtension("json")
    }

    nonisolated private static func stableID(for url: URL) -> UUID {
        // Path-based IDs survive refreshes and restarts without writing into the user's folder.
        let bytes = Array(SHA256.hash(data: Data(url.path.utf8)).prefix(16))
        return UUID(uuid: (bytes[0], bytes[1], bytes[2], bytes[3], bytes[4], bytes[5], bytes[6], bytes[7],
                           bytes[8], bytes[9], bytes[10], bytes[11], bytes[12], bytes[13], bytes[14], bytes[15]))
    }

    nonisolated private static func sorted(_ entries: [Entry]) -> [Entry] {
        entries.sorted {
            if $0.createdAt != $1.createdAt { return $0.createdAt > $1.createdAt }
            return $0.id.uuidString > $1.id.uuidString
        }
    }
}
