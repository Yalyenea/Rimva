Highlights in Rimva v0.2.0:

### New features

- **Screen recording**: record a selected screen region (`⌃⌥S` → `7`) and save as MP4 or GIF (silent).
- **On-device OCR & Live Text**: copy recognized text from selections or edited images (`⇧⌘C`), or select text directly in the editor (`O`).
- **More annotation shapes**: added line (`L`), ellipse (`E`, hold Shift for a circle), and triangle (`G`) tools.
- **Compressed copying**: press `⌥⌘↵`, hold Option while capturing/copying, or right-click a copy button to copy a smaller PNG or JPEG while keeping originals for saving and history.
- **Customizable copy shortcuts**: configure, clear, or restore shortcuts for Copy image, Copy Compressed, and Copy text in Settings → Action shortcuts, with conflict detection.
- **Workflow improvements**: temporary background toggle beside the background button, capture-to-editor transition animation, global shortcuts shown in the menu bar menu, and tighter interface element/text bounds during selection.

### Fixes & performance

- Stabilized manual scrolling capture and reduced stitching overhead.
- Compacted capture completion feedback.
- Reduced idle memory footprint and guarded image import decoding and export writes.
- Converted bundled background presets to HEIC, cutting the release download from ~63 MB to a few MB with no visible quality loss.

### Install

Requires macOS 14 or later. Supports Apple silicon and Intel Macs.

1. Download `Rimva-0.2.0-universal.zip` and extract it.
2. Drag `Rimva.app` to Applications.
3. This release is not notarized by Apple. If macOS blocks the app, run this in Terminal:

   ```sh
   xattr -dr com.apple.quarantine /Applications/Rimva.app
   ```

4. Open Rimva and allow screen recording in System Settings → Privacy & Security → Screen Recording. You may need to grant access again after an update.

---

### 简体中文

Rimva v0.2.0 主要更新：

#### 新功能

- **录屏与 GIF**：支持框选区域录屏（`⌃⌥S` → `7`），导出为无声 MP4 或 GIF。
- **本机文字识别与图上选字**：支持从截图选区或编辑后的图片复制文字（`⇧⌘C`），或在编辑器中直接选取文字（`O`）。
- **新增标注形状**：线段（`L`）、椭圆（`E`，按住 Shift 画正圆）和三角形（`G`）。
- **压缩复制**：按 `⌥⌘↵`、截图或复制时按住 `⌥`，或右键复制按钮即可复制压缩后的图片；保存与截图记录保留原尺寸。
- **自定义复制快捷键**：可在“设置 → 操作快捷键”中修改、清除或恢复“复制成图”“压缩复制”“复制文字”的快捷键，支持冲突检测。
- **流程改进**：编辑器新增临时隐藏/恢复背景按钮、截图到编辑器的过渡动画、菜单栏显示当前全局快捷键，并优化了界面元素与文本选区的自动识别边界。

#### 修复与性能

- 提升手动长截屏稳定性并降低拼接开销。
- 精简截图完成提示条。
- 降低空闲内存占用，并完善图片导入解码与导出写入保护。
- 内置背景预设改为 HEIC 编码，在无明显画质损失的前提下将安装包从约 63 MB 缩小到几 MB。

#### 安装

需要 macOS 14 或更新版本，支持 Apple 芯片和 Intel Mac。

1. 下载 `Rimva-0.2.0-universal.zip` 并解压。
2. 将 `Rimva.app` 拖到“应用程序”文件夹。
3. 此版本未经过 Apple 公证。如果 macOS 阻止打开，在终端执行：

   ```sh
   xattr -dr com.apple.quarantine /Applications/Rimva.app
   ```

4. 打开 Rimva，在“系统设置 → 隐私与安全性 → 屏幕录制”中允许录屏。更新后可能需要重新授权。
