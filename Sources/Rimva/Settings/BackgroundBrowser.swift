import AppKit
import RimvaCore
import SwiftUI

// Settings and the editor share the same metrics and bindings for style controls.
struct BackgroundStyleControls: View {
    @Binding var style: RimvaCore.BackgroundStyle
    var compact = false
    var onEditingChanged: (Bool) -> Void = { _ in }
    @ObservedObject private var preferences = Preferences.shared

    var body: some View {
        VStack(spacing: 8) {
            HStack(spacing: 20) {
                toggleRow(compact ? L("默认背景") : L("背景"), isOn: $style.enabled)
                toggleRow(compact ? L("自动切换") : L("跟随外观"), isOn: $style.followsAppearance)
                    .disabled(!style.enabled).help(L("跟随外观"))
            }
            HStack(alignment: .top, spacing: 20) {
                VStack(spacing: 4) {
                    HStack {
                        Text(L("留白"))
                        Spacer(minLength: 4)
                        Text("\(Int(style.padding)) px").monospacedDigit()
                            .foregroundStyle(Color(nsColor: preferences.palette.secondary))
                    }.frame(height: 26)
                    ThemedSlider(title: L("留白"), value: $style.padding, range: 0...160,
                                 tickCount: RimvaCore.BackgroundStyle.paddingPresets.count, onEditingChanged: onEditingChanged)
                        .frame(height: 20)
                        .help(compact ? L("%@（%@）", L("留白"), "⇧↑ / ⇧↓") : L("留白"))
                }.frame(maxWidth: .infinity).disabled(!style.enabled)
                VStack(spacing: 4) {
                    HStack(spacing: 5) {
                        Text(compact ? L("圆角") : L("截图圆角")).lineLimit(1)
                        Spacer(minLength: 0)
                        Text("\(Int(style.radius)) px").monospacedDigit().foregroundStyle(Color(nsColor: preferences.palette.secondary))
                        Toggle(L("截图圆角"), isOn: $style.rounded).labelsHidden().toggleStyle(ThemedToggleStyle())
                    }.frame(height: 26)
                    ThemedSlider(title: L("截图圆角"), value: $style.radius, range: 0...40, onEditingChanged: onEditingChanged)
                        .frame(height: 20).disabled(!style.rounded)
                        .help(compact ? L("%@（%@）", "\(Int(style.radius)) px", "⇧+ / ⇧−") : "\(Int(style.radius)) px")
                }.frame(maxWidth: .infinity)
            }
            VStack(spacing: 4) {
                HStack {
                    Text(L("背景圆角"))
                    Spacer(minLength: 4)
                    Text("\(Int(style.backgroundRadius)) px").monospacedDigit()
                        .foregroundStyle(Color(nsColor: preferences.palette.secondary))
                }.frame(height: 26)
                ThemedSlider(title: L("背景圆角"), value: $style.backgroundRadius, range: 0...80,
                             onEditingChanged: onEditingChanged)
                    .frame(height: 20)
            }.disabled(!style.enabled)
            VStack(spacing: 4) {
                HStack {
                    Text(L("截图不透明度"))
                    Spacer(minLength: 4)
                    Text("\(Int((style.contentOpacity * 100).rounded()))%")
                        .monospacedDigit().foregroundStyle(Color(nsColor: preferences.palette.secondary))
                }.frame(height: 26)
                ThemedSlider(title: L("截图不透明度"), value: Binding(
                    get: { style.contentOpacity * 100 },
                    set: { style.contentOpacity = $0 / 100 }
                ), range: 0...100, onEditingChanged: onEditingChanged)
                    .frame(height: 20)
            }
            HStack {
                Text(L("阴影"))
                Spacer(minLength: 12)
                ThemedSegments(selection: $style.shadow, values: ShadowStyle.allCases, equalWidth: false) { Text($0.title) }
                    .fixedSize().accessibilityLabel(L("阴影"))
            }.disabled(!style.enabled)
        }.controlSize(.small)
    }

    private func toggleRow(_ title: String, isOn: Binding<Bool>) -> some View {
        HStack(spacing: 8) {
            Text(title).lineLimit(1)
            Spacer(minLength: 4)
            Toggle(title, isOn: isOn).labelsHidden().toggleStyle(ThemedToggleStyle())
        }.frame(maxWidth: .infinity, minHeight: 26)
    }
}

struct BackgroundBrowser: View {
    @Binding var style: RimvaCore.BackgroundStyle
    @Binding var previewAppearance: RenderAppearance
    var compact = false
    @ObservedObject private var preferences = Preferences.shared
    @ObservedObject private var library = BackgroundLibrary.shared
    @State private var source: BrowserSource = .presets
    @State private var selectedFolder: URL?

    private var palette: ThemePalette { preferences.palette }
    private var selectedFill: BackgroundFill { style.fill(for: previewAppearance) }
    private var selectedHex: String? {
        if case .solid(let hex) = selectedFill { return hex }
        return nil
    }
    private var columns: [GridItem] {
        [GridItem(.adaptive(minimum: compact ? 96 : 112, maximum: 144), spacing: 14, alignment: .top)]
    }

    var body: some View {
        VStack(alignment: .leading, spacing: compact ? 10 : 14) {
            if style.followsAppearance {
                HStack(spacing: 10) {
                    appearanceSlot(.light)
                    appearanceSlot(.dark)
                }
            }
            ThemedSegments(selection: $source, values: BrowserSource.allCases) { Text($0.title) }
                .accessibilityLabel(L("背景来源"))
            switch source {
            case .presets: presets
            case .images: images
            case .folders: folders
            case .macOS:
                libraryHeader { Text(L("系统壁纸")) }
                assets(library.wallpapers)
            }
            if let error = library.error {
                Text(error).font(.system(size: 12)).foregroundStyle(Color(nsColor: palette.error))
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .foregroundStyle(Color(nsColor: palette.text))
        .tint(Color(nsColor: palette.accentText))
        .onAppear {
            revealSource()
        }
        .onChange(of: selectedFill) { _, _ in revealSource() }
        .onChange(of: style.followsAppearance) { _, _ in previewAppearance = preferences.renderAppearance }
        .onChange(of: preferences.renderAppearance) { _, appearance in previewAppearance = appearance }
        .onChange(of: previewAppearance) { _, _ in revealSource() }
    }

    private func revealSource() {
        guard let path = selectedFill.imagePath else { source = .presets; return }
        if library.wallpapers.contains(where: { $0.url.path == path }) {
            source = .macOS
        } else if let folder = library.folders.first(where: { path.hasPrefix($0.path + "/") }) {
            selectedFolder = folder
            source = .folders
        } else { source = .images }
    }

    private func appearanceSlot(_ appearance: RenderAppearance) -> some View {
        let selected = previewAppearance == appearance
        let fill = style.fill(for: appearance)
        let title = appearance == .light ? L("日间背景") : L("夜间背景")
        let canReset = appearance == .dark && style.nightFill != nil
        let name: String
        if appearance == .dark && style.nightFill == nil {
            name = L("沿用日间背景")
        } else {
            switch fill {
            case .preset(let preset): name = compact ? preset.name : preset.title
            case .solid(let hex): name = hex
            case .image(let path): name = path.map { URL(fileURLWithPath: $0).lastPathComponent } ?? L("未选择")
            }
        }
        return Button { previewAppearance = appearance } label: {
            HStack(spacing: 10) {
                Image(systemName: appearance == .light ? "sun.max" : "moon")
                    .font(.system(size: 14)).frame(width: 18)
                    .foregroundStyle(Color(nsColor: selected ? palette.accentText : palette.secondary))
                VStack(alignment: .leading, spacing: 3) {
                    // The panel heading already supplies “background”; keep narrow cards readable.
                    Text(compact ? (appearance == .light ? L("日间") : L("夜间")) : title)
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(Color(nsColor: selected ? palette.accentText : palette.text))
                    Text(name).font(.system(size: 11))
                        .foregroundStyle(Color(nsColor: palette.secondary))
                }.lineLimit(1).truncationMode(.middle)
                Spacer(minLength: 0)
            }
            .padding(.leading, 10).padding(.trailing, canReset ? 28 : 10).padding(.vertical, 9)
            .frame(maxWidth: .infinity, minHeight: 52)
            .background(Color(nsColor: selected ? palette.selection : palette.canvas), in: RoundedRectangle(cornerRadius: 5))
            .overlay(RoundedRectangle(cornerRadius: 5).strokeBorder(Color(nsColor: selected ? palette.accent : palette.separator), lineWidth: selected ? 1 : 0.5))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain).help(fill.description)
        .accessibilityLabel(title).accessibilityValue(name)
        .accessibilityAddTraits(selected ? .isSelected : [])
        .overlay(alignment: .trailing) {
            if canReset {
                Button { style.useDayFillAtNight() } label: {
                    Image(systemName: "arrow.counterclockwise").frame(width: 26, height: 30)
                }
                .buttonStyle(.plain).help(L("沿用日间背景")).accessibilityLabel(L("沿用日间背景"))
            }
        }
    }

    private var presets: some View {
        VStack(alignment: .leading, spacing: compact ? 8 : 15) {
            LazyVGrid(columns: Array(repeating: GridItem(.flexible(minimum: 40), spacing: compact ? 6 : 10), count: 6),
                      alignment: .leading, spacing: compact ? 6 : 14) {
                ForEach(BackgroundPreset.allCases) { preset in
                    let selected = selectedFill == .preset(preset)
                    Button {
                        style.setFill(.preset(preset), for: previewAppearance)
                    } label: {
                        VStack(alignment: .leading, spacing: 7) {
                            BackgroundThumbnail(url: preset.imageURL, background: palette.elevated)
                                .aspectRatio(1.5, contentMode: .fit)
                                .clipShape(RoundedRectangle(cornerRadius: 5))
                                .overlay(selectionOutline(selected))
                            if !compact {
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(preset.name)
                                    Text(preset.variantTitle).foregroundStyle(Color(nsColor: palette.secondary))
                                }.font(.system(size: 11))
                                    .foregroundStyle(Color(nsColor: selected ? palette.accentText : palette.secondary))
                                    .lineLimit(1)
                            }
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .help(preset.title)
                    .accessibilityLabel(preset.title)
                    .accessibilityAddTraits(selected ? .isSelected : [])
                }
            }
            HStack(spacing: 10) {
                Text(L("纯色"))
                CompactColorWell(color: Binding(get: { NSColor(customColor.wrappedValue) },
                                               set: { customColor.wrappedValue = Color(nsColor: $0) }), title: L("背景颜色"))
                    .frame(width: 24, height: 26)
                if let hex = selectedHex {
                    Text(hex).font(.system(size: 11, design: .monospaced))
                        .foregroundStyle(Color(nsColor: palette.secondary))
                }
                Spacer(minLength: 0)
                if compact, case .preset(let preset) = selectedFill {
                    Text(preset.title).font(.system(size: 11)).foregroundStyle(Color(nsColor: palette.secondary))
                }
            }
        }
    }

    private var images: some View {
        VStack(alignment: .leading, spacing: 14) {
            libraryHeader { addButton(L("添加图片"), action: library.addImages) }
            ForEach(library.missingImages, id: \.self) { url in
                HStack {
                    Label(url.lastPathComponent, systemImage: "exclamationmark.triangle")
                        .lineLimit(1).truncationMode(.middle).help(url.path)
                        .foregroundStyle(Color(nsColor: palette.warning))
                    Spacer()
                    Button { library.removeImage(url) } label: { Image(systemName: "xmark.circle") }
                        .buttonStyle(.plain).accessibilityLabel(L("从图库移除")).help(L("从图库移除"))
                }
            }
            assets(library.images)
        }
    }

    private var folders: some View {
        VStack(alignment: .leading, spacing: 14) {
            libraryHeader { addButton(L("添加文件夹"), action: library.addFolder) }
            if !library.folders.isEmpty {
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 110, maximum: 200), spacing: 8)], alignment: .leading, spacing: 8) {
                    ForEach(library.folders, id: \.self) { folder in
                        Button { selectedFolder = folder } label: {
                            Label(folder.lastPathComponent, systemImage: "folder")
                                .font(.system(size: 12)).lineLimit(1).truncationMode(.middle)
                                .frame(maxWidth: .infinity, minHeight: 28)
                                .foregroundStyle(Color(nsColor: selectedFolder == folder ? palette.accentText : palette.text))
                                .background(Color(nsColor: selectedFolder == folder ? palette.selection : palette.elevated), in: RoundedRectangle(cornerRadius: 5))
                        }
                        .buttonStyle(.plain).help(folder.path)
                        .accessibilityAddTraits(selectedFolder == folder ? .isSelected : [])
                        .contextMenu {
                            Button(L("在访达中显示")) { NSWorkspace.shared.activateFileViewerSelecting([folder]) }
                            Button(L("从图库移除")) { library.removeFolder(folder) }
                        }
                    }
                }
            }
            assets((selectedFolder ?? library.folders.first).map(library.assets(in:)) ?? [])
        }
        .onAppear { if selectedFolder == nil { selectedFolder = library.folders.first } }
        .onChange(of: library.folders) { _, folders in
            if let selectedFolder, folders.contains(selectedFolder) { return }
            selectedFolder = folders.first
        }
    }

    private func libraryHeader<Content: View>(@ViewBuilder _ content: () -> Content) -> some View {
        HStack {
            content()
            Spacer()
            if library.isLoading { ProgressView().controlSize(.mini) }
            Button { library.refresh() } label: { Image(systemName: "arrow.clockwise").frame(width: 24, height: 24) }
                .buttonStyle(.plain).disabled(library.isLoading)
                .help(L("刷新")).accessibilityLabel(L("刷新"))
        }
    }

    @ViewBuilder private func assets(_ assets: [BackgroundAsset]) -> some View {
        if assets.isEmpty, !library.isLoading, library.error == nil {
            Text(L("没有可用的背景图片")).font(.system(size: 12)).foregroundStyle(Color(nsColor: palette.secondary))
                .frame(maxWidth: .infinity, minHeight: 52)
        }
        LazyVGrid(columns: columns, alignment: .leading, spacing: 14) {
            ForEach(assets) { asset in
                let selected = selectedFill.imagePath == asset.url.path
                Button {
                    style.setFill(.image(asset.url.path), for: previewAppearance)
                } label: {
                    VStack(alignment: .leading, spacing: 9) {
                        BackgroundThumbnail(url: asset.url, background: palette.elevated)
                            .id(library.revision)
                            .aspectRatio(1.5, contentMode: .fit)
                            .clipShape(RoundedRectangle(cornerRadius: 5))
                            .overlay(selectionOutline(selected))
                        Text(asset.name).font(.system(size: 11))
                            .foregroundStyle(Color(nsColor: selected ? palette.accentText : palette.secondary))
                            .lineLimit(1).truncationMode(.middle)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help(asset.url.path)
                .accessibilityLabel(asset.name)
                .accessibilityAddTraits(selected ? .isSelected : [])
                .contextMenu {
                    Button(L("在访达中显示")) { NSWorkspace.shared.activateFileViewerSelecting([asset.url]) }
                    if source == .images { Button(L("从图库移除")) { library.removeImage(asset.url) } }
                }
            }
        }
    }

    private func selectionOutline(_ selected: Bool) -> some View {
        RoundedRectangle(cornerRadius: 5)
            .strokeBorder(Color(nsColor: selected ? palette.accent : palette.separator), lineWidth: selected ? 2 : 0.5)
            .overlay(alignment: .bottomTrailing) {
                if selected {
                    Image(systemName: "checkmark").font(.system(size: 8, weight: .bold))
                        .foregroundStyle(Color(nsColor: palette.onAccent))
                        .frame(width: 14, height: 14).background(Color(nsColor: palette.accent), in: Circle())
                        .padding(4).accessibilityHidden(true)
                }
            }
    }

    private func addButton(_ title: String, action: @escaping () -> Void) -> some View {
        Button(action: action) { Label(title, systemImage: "plus") }
            .buttonStyle(.plain).foregroundStyle(Color(nsColor: palette.secondaryAccent))
            .fixedSize()
    }

    private var customColor: Binding<Color> {
        Binding(get: {
            Color(nsColor: RimvaCore.ImageRenderer.color(hex: selectedHex ?? "#FAF4ED") ?? .white)
        }, set: { value in
            guard let hex = NSColor(value).rgbHex else { return }
            style.setFill(.solid(hex), for: previewAppearance)
        })
    }
}

private enum BrowserSource: String, CaseIterable, Identifiable {
    case presets, images, folders, macOS
    var id: String { rawValue }
    var title: String {
        switch self {
        case .presets: L("预设")
        case .images: L("图片")
        case .folders: L("文件夹")
        case .macOS: "macOS"
        }
    }
}

private struct BackgroundThumbnail: View {
    var url: URL
    var background: NSColor
    @State private var image: CGImage?
    @State private var failed = false

    var body: some View {
        GeometryReader { geometry in
            ZStack {
                Color(nsColor: background)
                if let image {
                    Image(decorative: image, scale: 1)
                        .resizable().scaledToFill()
                        .frame(width: geometry.size.width, height: geometry.size.height)
                        .clipped()
                } else if failed {
                    Image(systemName: "exclamationmark.triangle").accessibilityLabel(L("无法读取背景图片：%@", url.lastPathComponent))
                }
            }
        }
        .task(id: url) {
            let targetURL = url
            // ImageIO decoding stays off the main thread while the grid is populated.
            let thumbnail = await Task.detached(priority: .utility) {
                BackgroundImages.thumbnail(url: targetURL, maxPixelSize: 256)
            }.value
            guard !Task.isCancelled else { return }
            image = thumbnail
            failed = thumbnail == nil
        }
    }
}

private extension BackgroundFill {
    var description: String {
        switch self {
        case .preset(let preset): preset.title
        case .solid(let hex): hex
        case .image(let path): path ?? L("未选择")
        }
    }
}
