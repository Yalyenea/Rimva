import AppKit
import AVFoundation
import CoreMedia
import Darwin
import ImageIO
import RimvaCore
import ScreenCaptureKit
import UniformTypeIdentifiers

@MainActor
final class ScreenRecordingSession: NSObject {
    var onEnd: ((Result<URL?, Error>) -> Void)?
    var isActive: Bool { task != nil }

    private enum Ending {
        case save(CMTime), discard, failure(Error)
    }

    private var task: Task<Void, Never>?
    private var firstFrameTimeout: Task<Void, Never>?
    private var exportTask: Task<Void, Error>?
    private var ending: Ending?
    private var endWaiter: CheckedContinuation<Ending, Never>?
    private var controls: ScreenRecordingControls?
    private var savePanel: NSSavePanel?

    func start(screen: NSScreen, region: CGRect, includesCursor: Bool) {
        guard !isActive else { return }
        task = Task { [self] in
            let result: Result<URL?, Error>
            do {
                result = .success(try await record(screen: screen, region: region, includesCursor: includesCursor))
            } catch is CancellationError {
                result = .success(nil)
            } catch {
                result = Task.isCancelled ? .success(nil) : .failure(error)
            }
            firstFrameTimeout?.cancel()
            firstFrameTimeout = nil
            exportTask = nil
            ending = nil
            controls?.close()
            controls = nil
            savePanel = nil
            task = nil
            onEnd?(result)
        }
    }

    func cancel() {
        guard isActive else { return }
        if let exportTask {
            exportTask.cancel()
            return
        }
        requestEnd(.discard)
        task?.cancel()
        controls?.close()
        savePanel?.cancel(nil)
    }

    func stop() {
        guard controls?.hasStarted == true else { return }
        requestEnd(.save(recordingClock()))
    }

    private func record(screen: NSScreen, region: CGRect, includesCursor: Bool) async throws -> URL? {
        try Task.checkCancellation()
        let selection = try RecordingGeometry.selection(region, in: screen.frame.size)
        let controls = ScreenRecordingControls(screen: screen, selection: selection,
                                               stop: { [weak self] in self?.stop() },
                                               cancel: { [weak self] in self?.cancel() })
        self.controls = controls
        controls.show()

        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("Rimva-Recording-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: folder) }
        let video = folder.appendingPathComponent("capture.mp4")
        let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: false)
        try Task.checkCancellation()
        guard let number = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber,
              let display = content.displays.first(where: { $0.displayID == number.uint32Value }) else {
            throw ScreenRecordingError.displayUnavailable
        }
        // Enumerate after creating the controls so our panels are part of the excluded application.
        let ownApps = content.applications.filter { $0.processID == ProcessInfo.processInfo.processIdentifier }
        let filter = SCContentFilter(display: display, excludingApplications: ownApps, exceptingWindows: [])
        let geometry = try RecordingGeometry(selection: selection, screenSize: screen.frame.size,
                                             pointPixelScale: CGFloat(filter.pointPixelScale))
        let config = SCStreamConfiguration()
        config.sourceRect = geometry.sourceRect
        config.width = geometry.width
        config.height = geometry.height
        config.preservesAspectRatio = false // H.264 uses even pixel dimensions.
        config.showsCursor = includesCursor
        config.capturesAudio = false
        config.captureResolution = .best
        config.minimumFrameInterval = ScreenRecordingWriter.frameInterval
        config.queueDepth = 5
        config.pixelFormat = kCVPixelFormatType_32BGRA
        config.colorSpaceName = CGColorSpace.itur_709

        let buffer = try ScreenRecordingWriter(url: video, width: geometry.width, height: geometry.height,
                                               onFirstFrame: { [weak self] in
            Task { @MainActor [weak self] in self?.firstFrame() }
        }, onError: { [weak self] error in
            Task { @MainActor [weak self] in self?.requestEnd(.failure(error)) }
        })
        let stream = SCStream(filter: filter, configuration: config, delegate: buffer)

        do {
            try stream.addStreamOutput(buffer, type: .screen, sampleHandlerQueue: buffer.queue)
            try await stream.startCapture()
            if !controls.hasStarted, ending == nil {
                firstFrameTimeout = Task { [weak self] in
                    do { try await Task.sleep(for: .seconds(5)) } catch { return }
                    self?.requestEnd(.failure(ScreenRecordingError.noFrames))
                }
            }

            // A cancel during startup still waits for the stream to start before stopping it.
            let action = await waitForEnd()
            let stopResult: Result<Void, Error>
            do { stopResult = .success(try await stream.stopCapture()) }
            catch { stopResult = .failure(error) }
            try Task.checkCancellation()
            switch action {
            case .discard:
                await buffer.cancel()
                return nil
            case .failure(let error):
                throw error
            case .save(let stopTime):
                try stopResult.get()
                try await buffer.finish(at: stopTime)
            }
        } catch {
            await buffer.cancel()
            throw error
        }

        // Retain the original MP4 while the user chooses where and how to save it.
        var previous: (url: URL, format: RecordingExport.Format, reason: Error?)?
        while true {
            try Task.checkCancellation()
            controls.hide()
            guard let (destination, format) = await chooseDestination(after: previous) else { return nil }
            try Task.checkCancellation()
            controls.showExport(format, progress: 0)
            let export = Task {
                try await RecordingExport.save(video, to: destination, format: format) { fraction in
                    controls.showExport(format, progress: fraction)
                }
            }
            exportTask = export
            defer { exportTask = nil }
            do {
                try await export.value
                return destination
            } catch is CancellationError {
                // Cancelling a slow export returns to Save with the original MP4 intact.
                previous = (destination, format, nil)
            } catch {
                previous = (destination, format, error)
            }
        }
    }

    private func firstFrame() {
        guard isActive, ending == nil else { return }
        firstFrameTimeout?.cancel()
        controls?.startClock()
    }

    private func requestEnd(_ requested: Ending) {
        guard isActive, ending == nil else { return }
        ending = requested
        firstFrameTimeout?.cancel()
        if case .save = requested { controls?.showProgress() }
        endWaiter?.resume(returning: requested)
        endWaiter = nil
    }

    private func waitForEnd() async -> Ending {
        if let ending { return ending }
        return await withCheckedContinuation { endWaiter = $0 }
    }

    private func chooseDestination(after previous: (url: URL, format: RecordingExport.Format, reason: Error?)?)
        async -> (URL, RecordingExport.Format)? {
        let format = previous?.format ?? .mp4
        let panel = NSSavePanel()
        panel.title = L("保存录屏")
        panel.prompt = L("保存")
        panel.allowedContentTypes = [format.type]
        panel.directoryURL = previous?.url.deletingLastPathComponent() ?? Preferences.shared.saveFolder
        panel.canCreateDirectories = true
        let name = (ImageExporter.suggestedName() as NSString).deletingPathExtension
        panel.nameFieldStringValue = previous?.url.lastPathComponent ?? "\(name).\(format.fileExtension)"

        let popup = NSPopUpButton(frame: .zero, pullsDown: false)
        popup.addItems(withTitles: RecordingExport.Format.allCases.map(\.rawValue))
        popup.selectItem(withTitle: format.rawValue)
        popup.target = self
        popup.action = #selector(changeFormat(_:))
        popup.setAccessibilityLabel(L("格式"))
        let label = NSTextField(labelWithString: L("格式"))
        let formats = NSStackView(views: [label, popup])
        formats.orientation = .horizontal
        formats.spacing = 8
        formats.alignment = .centerY
        let accessory = NSStackView(views: [formats])
        accessory.orientation = .vertical
        accessory.spacing = 8
        accessory.alignment = .leading
        accessory.edgeInsets = NSEdgeInsets(top: 6, left: 12, bottom: 6, right: 12)
        if let reason = previous?.reason {
            let error = NSTextField(wrappingLabelWithString: L("保存录屏失败：%@", reason.localizedDescription))
            error.preferredMaxLayoutWidth = 384
            error.textColor = Preferences.shared.palette.error
            accessory.addArrangedSubview(error)
        }
        accessory.setFrameSize(accessory.fittingSize)
        panel.accessoryView = accessory

        savePanel = panel
        defer { savePanel = nil }
        NSApp.activate()
        while !Task.isCancelled {
            let response = await withCheckedContinuation { continuation in
                panel.begin { continuation.resume(returning: $0) }
            }
            if response == .OK, let url = panel.url {
                return (url, RecordingExport.Format.allCases[popup.indexOfSelectedItem])
            }
            guard !Task.isCancelled else { return nil }
            let alert = NSAlert()
            alert.messageText = L("录屏尚未保存")
            alert.informativeText = L("丢弃后将无法恢复这段录屏。")
            alert.addButton(withTitle: L("返回保存"))
            alert.addButton(withTitle: L("丢弃录屏")).hasDestructiveAction = true
            if alert.runModal() == .alertSecondButtonReturn { return nil }
        }
        return nil
    }

    @objc private func changeFormat(_ popup: NSPopUpButton) {
        guard let panel = savePanel else { return }
        let format = RecordingExport.Format.allCases[popup.indexOfSelectedItem]
        let name = panel.nameFieldStringValue as NSString
        panel.allowedContentTypes = [format.type]
        if ["gif", "mp4"].contains(name.pathExtension.lowercased()) {
            panel.nameFieldStringValue = "\(name.deletingPathExtension).\(format.fileExtension)"
        }
    }
}

struct RecordingGeometry {
    let sourceRect: CGRect
    let width: Int
    let height: Int

    static func selection(_ region: CGRect, in screenSize: CGSize) throws -> CGRect {
        guard [region.origin.x, region.origin.y, region.size.width, region.size.height,
               screenSize.width, screenSize.height].allSatisfy(\.isFinite),
              region.size.width > 0, region.size.height > 0, screenSize.width > 0, screenSize.height > 0 else {
            throw ScreenRecordingError.invalidRegion
        }
        let selection = region.intersection(CGRect(origin: .zero, size: screenSize))
        guard !selection.isEmpty else { throw ScreenRecordingError.invalidRegion }
        return selection
    }

    init(selection: CGRect, screenSize: CGSize, pointPixelScale: CGFloat) throws {
        let selection = try Self.selection(selection, in: screenSize)
        guard pointPixelScale.isFinite, pointPixelScale > 0 else { throw ScreenRecordingError.invalidRegion }
        // ScreenCaptureKit uses the selected display's local top-left origin, even on a secondary display.
        sourceRect = CGRect(x: selection.minX, y: screenSize.height - selection.maxY,
                            width: selection.width, height: selection.height)
        let longestSide = max(selection.width, selection.height)
        // Keep large Retina screens within an H.264 encoder's 4K frame dimensions.
        let scale = min(pointPixelScale, 4096 / longestSide)
        width = max(2, Int((selection.width * scale / 2).rounded()) * 2)
        height = max(2, Int((selection.height * scale / 2).rounded()) * 2)
    }
}

/// The capture queue owns the encoder and retains at most one source frame.
final class ScreenRecordingWriter: NSObject, SCStreamOutput, SCStreamDelegate, @unchecked Sendable {
    static let frameInterval = CMTime(value: 1, timescale: 30)
    let queue = DispatchQueue(label: "Rimva.ScreenRecording", qos: .userInitiated)
    private let writer: AVAssetWriter
    private let input: AVAssetWriterInput
    private let adaptor: AVAssetWriterInputPixelBufferAdaptor
    private let onFirstFrame: @Sendable () -> Void
    private let onError: @Sendable (Error) -> Void
    private var accepting = true
    private var failure: Error?
    private var firstFrame: (source: CMTime, host: CMTime)?
    private var latestTime = CMTime.invalid
    private var latestPixels: CVPixelBuffer?

    init(url: URL, width: Int, height: Int, onFirstFrame: @escaping @Sendable () -> Void,
         onError: @escaping @Sendable (Error) -> Void) throws {
        self.onFirstFrame = onFirstFrame
        self.onError = onError
        writer = try AVAssetWriter(outputURL: url, fileType: .mp4)
        input = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.h264, AVVideoWidthKey: width, AVVideoHeightKey: height,
            AVVideoColorPropertiesKey: [AVVideoColorPrimariesKey: AVVideoColorPrimaries_ITU_R_709_2,
                                        AVVideoTransferFunctionKey: AVVideoTransferFunction_ITU_R_709_2,
                                        AVVideoYCbCrMatrixKey: AVVideoYCbCrMatrix_ITU_R_709_2]
        ])
        input.expectsMediaDataInRealTime = true
        adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input)
        guard writer.canAdd(input) else { throw ScreenRecordingError.videoEncoding }
        writer.add(input)
    }

    func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer, of type: SCStreamOutputType) {
        guard accepting, type == .screen, sampleBuffer.isValid,
              let attachments = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: false) as? [[SCStreamFrameInfo: Any]],
              attachments.first?[.status] as? Int == SCFrameStatus.complete.rawValue,
              let pixels = sampleBuffer.imageBuffer else { return }
        consume(pixels, at: sampleBuffer.presentationTimeStamp)
    }

    func stream(_ stream: SCStream, didStopWithError error: Error) {
        queue.async { [self] in fail(error) }
    }

    /// Called on the capture queue with complete frames, including synthetic frames in tests.
    func consume(_ pixels: CVPixelBuffer, at sourceTime: CMTime) {
        guard accepting, sourceTime.isNumeric else { return }
        let startsRecording = firstFrame == nil
        if startsRecording {
            guard writer.startWriting() else { fail(writer.error ?? ScreenRecordingError.videoEncoding); return }
            writer.startSession(atSourceTime: .zero)
            firstFrame = (sourceTime, recordingClock())
        }
        guard let firstFrame else { return }
        let time = sourceTime - firstFrame.source
        guard !latestTime.isValid || time > latestTime else { return }
        guard input.isReadyForMoreMediaData else {
            if writer.status == .failed { fail(writer.error ?? ScreenRecordingError.videoEncoding) }
            return
        }
        guard adaptor.append(pixels, withPresentationTime: time) else {
            fail(writer.error ?? ScreenRecordingError.videoEncoding)
            return
        }
        let wasEmpty = latestPixels == nil
        latestTime = time
        latestPixels = pixels
        if wasEmpty { onFirstFrame() }
    }

    func finish(at hostTime: CMTime) async throws {
        let deadline = ContinuousClock.now + .seconds(2)
        while true {
            try Task.checkCancellation()
            let completed: Bool = try await withCheckedThrowingContinuation { continuation in
                queue.async { [self] in
                    accepting = false
                    if let failure { continuation.resume(throwing: failure); return }
                    if writer.status == .failed {
                        continuation.resume(throwing: writer.error ?? ScreenRecordingError.videoEncoding)
                        return
                    }
                    guard let firstFrame, let pixels = latestPixels else {
                        continuation.resume(throwing: ScreenRecordingError.noFrames)
                        return
                    }
                    guard input.isReadyForMoreMediaData else { continuation.resume(returning: false); return }
                    // ScreenCaptureKit can skip every unchanged frame. Hold the last frame through Stop.
                    let endTime = max(latestTime + Self.frameInterval, hostTime - firstFrame.host)
                    guard adaptor.append(pixels, withPresentationTime: endTime) else {
                        continuation.resume(throwing: writer.error ?? ScreenRecordingError.videoEncoding)
                        return
                    }
                    latestPixels = nil
                    writer.endSession(atSourceTime: endTime)
                    input.markAsFinished()
                    writer.finishWriting { [self] in
                        if writer.status == .completed { continuation.resume(returning: true) }
                        else { continuation.resume(throwing: writer.error ?? ScreenRecordingError.videoEncoding) }
                    }
                }
            }
            if completed { return }
            guard ContinuousClock.now < deadline else { throw ScreenRecordingError.videoEncoding }
            try await Task.sleep(for: .milliseconds(10))
        }
    }

    func cancel() async {
        await withCheckedContinuation { continuation in
            queue.async { [self] in
                accepting = false
                latestPixels = nil
                if writer.status == .writing { writer.cancelWriting() }
                continuation.resume()
            }
        }
    }

    private func fail(_ error: Error) {
        guard accepting else { return }
        accepting = false
        failure = error
        onError(error)
    }
}

func recordingClock() -> CMTime { CMClockGetTime(CMClockGetHostTimeClock()) }

enum RecordingExport {
    enum Format: String, CaseIterable {
        case mp4 = "MP4", gif = "GIF"
        var type: UTType { self == .mp4 ? .mpeg4Movie : .gif }
        var fileExtension: String { rawValue.lowercased() }
    }

    static func save(_ video: URL, to destination: URL, format: Format,
                     progress: @MainActor @Sendable (Double) -> Void = { _ in }) async throws {
        try Task.checkCancellation()
        let files = FileManager.default
        let overwrite = files.fileExists(atPath: destination.path)
        // ImageIO may leave its own temporary sibling when a GIF is cancelled.
        // Isolate all of them on the destination volume for atomic publication.
        let staging = destination.deletingLastPathComponent().appendingPathComponent(".rimva-\(UUID())", isDirectory: true)
        try files.createDirectory(at: staging, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? files.removeItem(at: staging) }
        let staged = staging.appendingPathComponent("capture.\(format.fileExtension)")
        switch format {
        case .mp4: try files.copyItem(at: video, to: staged)
        case .gif: try await writeGIF(from: video, to: staged, progress: progress)
        }
        try Task.checkCancellation()
        // Publish only a completed file. Keep a file that appeared after Save intact.
        let renamed = overwrite ? rename(staged.path, destination.path)
            : renamex_np(staged.path, destination.path, UInt32(RENAME_EXCL))
        guard renamed == 0 else {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno), userInfo: [NSFilePathErrorKey: destination.path])
        }
    }

    private static func writeGIF(from video: URL, to output: URL,
                                 progress: @MainActor @Sendable (Double) -> Void) async throws {
        let asset = AVURLAsset(url: video)
        let duration = try await asset.load(.duration).seconds
        guard duration.isFinite, duration > 0 else { throw ScreenRecordingError.gifEncoding }
        // Keep export work bounded. Longer clips keep their duration and use fewer frames per second.
        let frameCount = Int(min(300, max(duration >= 0.04 ? 2 : 1, (duration * 10).rounded())))
        let frameDuration = duration / Double(frameCount)
        let generator = AVAssetImageGenerator(asset: asset)
        generator.appliesPreferredTrackTransform = true
        generator.maximumSize = CGSize(width: 960, height: 960)
        generator.requestedTimeToleranceBefore = .zero
        generator.requestedTimeToleranceAfter = .zero
        guard let output = CGImageDestinationCreateWithURL(output as CFURL, UTType.gif.identifier as CFString,
                                                           frameCount, nil) else { throw ScreenRecordingError.gifEncoding }
        CGImageDestinationSetProperties(output, [kCGImagePropertyGIFDictionary: [kCGImagePropertyGIFLoopCount: 0]] as CFDictionary)
        for index in 0..<frameCount {
            try Task.checkCancellation()
            // Preserve a final change made between the last regular sample and Stop.
            let seconds = index > 0 && index == frameCount - 1 ? duration - 1.0 / 600 : Double(index) * frameDuration
            let time = CMTime(seconds: seconds, preferredTimescale: 600)
            let (frame, _) = try await generator.image(at: time)
            let delay = max(0.02, (((Double(index) + 1) * frameDuration * 100).rounded()
                                   - (Double(index) * frameDuration * 100).rounded()) / 100)
            let metadata = [kCGImagePropertyGIFDictionary: [kCGImagePropertyGIFDelayTime: delay]]
            autoreleasepool { CGImageDestinationAddImage(output, frame, metadata as CFDictionary) }
            await progress(Double(index + 1) / Double(frameCount))
        }
        try Task.checkCancellation()
        guard CGImageDestinationFinalize(output) else { throw ScreenRecordingError.gifEncoding }
    }
}

private enum ScreenRecordingError: LocalizedError {
    case invalidRegion, displayUnavailable, noFrames, videoEncoding, gifEncoding

    var errorDescription: String? {
        switch self {
        case .invalidRegion: L("录屏区域无效，请重新选择。")
        case .displayUnavailable: L("找不到所选显示器，请重新开始录屏。")
        case .noFrames: L("未收到录屏画面，请重试。")
        case .videoEncoding: L("无法生成 MP4。")
        case .gifEncoding: L("无法导出 GIF。")
        }
    }
}
