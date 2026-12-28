import AppKit
import SwiftUI
import RimvaCore

struct CaptureHistoryView: View {
    @ObservedObject var history: CaptureHistory
    var optionHeld: Bool
    var copying: EditorSession.CopyTarget?
    var canReturnToEditor: Bool
    var back: () -> Void
    var capture: () -> Void
    var open: (CaptureHistory.Entry) -> Void
    var copy: (CaptureHistory.Entry, Bool) -> Void
    var refresh: () -> Void
    @ObservedObject private var preferences = Preferences.shared
    @State private var query = ""
    @FocusState private var searching: Bool

    var body: some View {
        let term = query.trimmingCharacters(in: .whitespacesAndNewlines)
        let entries = term.isEmpty ? history.entries : history.entries.filter { $0.matches(term) }
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                Text(L("截图记录")).font(.system(size: 14, weight: .semibold))
                Text("\(entries.count)").font(.system(size: 11, design: .monospaced))
                    .foregroundStyle(Color(nsColor: preferences.palette.secondary))
                IconButton(title: L("刷新"), symbol: "arrow.clockwise", busy: history.isLoading, action: refresh)
                if history.hasFailedWrites {
                    Button(L("重试保存原图"), action: history.retryFailedWrites).buttonStyle(ThemedActionStyle())
                }
                Spacer()
                if !history.entries.isEmpty || !query.isEmpty { searchField }
                if canReturnToEditor {
                    Button(L("返回编辑"), action: back).buttonStyle(ThemedActionStyle()).help("Esc")
                }
            }
            .padding(.horizontal, 18).frame(height: 48)
            if entries.isEmpty {
                VStack(spacing: 14) {
                    if history.isLoading { ProgressView().controlSize(.small) }
                    else if !term.isEmpty {
                        Image(systemName: "magnifyingglass").font(.system(size: 26, weight: .light))
                        Text(L("没有匹配的截图")).font(.system(size: 13))
                        Button(L("清除搜索")) { query = "" }.buttonStyle(ThemedActionStyle())
                    } else {
                        Image(systemName: "photo.stack").font(.system(size: 30, weight: .ultraLight))
                        Text(L("还没有截图")).font(.system(size: 13))
                        Button(L("开始截图"), action: capture).buttonStyle(ThemedActionStyle(prominent: true))
                    }
                }
                .foregroundStyle(Color(nsColor: preferences.palette.secondary))
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView {
                    LazyVGrid(columns: [GridItem(.adaptive(minimum: 180, maximum: 280), spacing: 12)], spacing: 12) {
                        ForEach(entries) { entry in
                            CaptureHistoryCard(history: history, entry: entry, refreshID: history.refreshID,
                                               optionHeld: optionHeld, busy: copying == .history(entry.id),
                                               writeFailed: history.failedWrites.contains(entry.id),
                                               open: { open(entry) }, copy: { copy(entry, $0) })
                        }
                    }
                    .padding(.horizontal, 18).padding(.bottom, 18)
                }
            }
        }
        .background(Color.rimvaCanvas)
        .foregroundStyle(Color(nsColor: preferences.palette.text))
        .environment(\.locale, L10n.locale)
    }

    private var searchField: some View {
        HStack(spacing: 6) {
            Button { searching = true } label: { Image(systemName: "magnifyingglass") }
                .buttonStyle(.plain).keyboardShortcut("f").help("⌘F")
                .accessibilityLabel(L("搜索文件名或日期"))
            TextField(L("搜索文件名或日期"), text: $query)
                .textFieldStyle(.plain).focused($searching)
                .onExitCommand { query = ""; searching = false }
            if !query.isEmpty {
                Button { query = ""; searching = true } label: { Image(systemName: "xmark.circle.fill") }
                    .buttonStyle(.plain).accessibilityLabel(L("清除搜索"))
            }
        }
        .font(.system(size: 12)).padding(.horizontal, 8).frame(width: 202, height: 26)
        .background(Color.rimvaSurface, in: RoundedRectangle(cornerRadius: 5))
        .overlay(RoundedRectangle(cornerRadius: 5).strokeBorder(Color(nsColor: searching ? preferences.palette.accent
                                                                   : preferences.palette.separator), lineWidth: 0.8))
    }
}

private struct CaptureHistoryCard: View {
    let history: CaptureHistory
    let entry: CaptureHistory.Entry
    let refreshID: UUID
    var optionHeld: Bool
    var busy: Bool
    var writeFailed: Bool
    var open: () -> Void
    var copy: (Bool) -> Void
    @State private var thumbnail: NSImage?
    @State private var dimensions = ""
    @State private var error: String?
    @State private var hovered = false
    @ObservedObject private var preferences = Preferences.shared

    private var title: String { entry.name ?? entry.date }
    private var detail: String {
        if writeFailed { return L("原图尚未写入") }
        if error != nil { return L("无法读取图片") }
        return dimensions
    }

    var body: some View {
        VStack(spacing: 0) {
            Button(action: open) {
                ZStack {
                    Color(nsColor: preferences.palette.elevated)
                    if let thumbnail {
                        Image(nsImage: thumbnail).resizable().interpolation(.high).scaledToFit().padding(10)
                    } else if let error {
                        Image(systemName: "exclamationmark.triangle").help(error)
                    } else { ProgressView().controlSize(.small) }
                }
                .frame(height: 146)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help(error ?? [title, entry.name == nil ? nil : entry.date, L("在编辑器中打开")].compactMap { $0 }.joined(separator: "\n"))
            .accessibilityLabel(L("打开截图 %@", title))
            .accessibilityValue(detail)
            .contextMenu {
                Button(L("在编辑器中打开"), action: open)
                Button(L("复制原图")) { copy(false) }
                Button(L("压缩复制")) { copy(true) }
                Divider()
                if let saved = entry.savedFileURL, saved.isFileURL {
                    Button(L("显示已保存的成图")) { NSWorkspace.shared.activateFileViewerSelecting([saved]) }
                }
                Button(entry.isArchive ? L("显示原始截图") : L("在访达中显示")) {
                    NSWorkspace.shared.activateFileViewerSelecting([entry.fileURL])
                }
                .disabled(writeFailed)
            }
            HStack(spacing: 5) {
                VStack(alignment: .leading, spacing: 3) {
                    Text(title).font(.system(size: 11, weight: .medium)).truncationMode(.middle)
                    Text(detail).font(.system(size: 10).monospacedDigit())
                        .foregroundStyle(Color(nsColor: error != nil || writeFailed
                                               ? preferences.palette.error : preferences.palette.secondary))
                }
                .lineLimit(1).help(entry.date)
                Spacer(minLength: 0)
                CopyImageButton(optionHeld: optionHeld, busy: busy, copy: copy)
            }
            .padding(.leading, 10).padding(.trailing, 6).frame(height: 44)
            .background(Color.rimvaSurface)
        }
        .clipShape(RoundedRectangle(cornerRadius: 7))
        .overlay(RoundedRectangle(cornerRadius: 7)
            .strokeBorder(Color(nsColor: hovered ? preferences.palette.accent : preferences.palette.separator), lineWidth: hovered ? 1 : 0.5))
        .onHover { hovered = $0 }
        .task(id: refreshID) {
            do {
                let preview = try await history.preview(for: entry)
                try Task.checkCancellation()
                thumbnail = NSImage(cgImage: preview.image, size: .zero)
                dimensions = "\(Int(preview.size.width)) × \(Int(preview.size.height)) px"
                error = nil
            } catch is CancellationError {
                // Offscreen cards release their preview work.
            } catch {
                guard !Task.isCancelled else { return }
                thumbnail = nil
                self.error = error.localizedDescription
            }
        }
    }
}
