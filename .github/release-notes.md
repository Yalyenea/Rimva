Rimva 0.3.0 adds automatic scrolling, faster long-image editing, and a command-line tool for applying your saved style.

**Requires a Mac with Apple silicon and macOS 14 or later.** This release is ad hoc signed and has not been notarized by Apple.

### Capture and edit

- **Auto-scroll** a long page with `⌃⌥S` → `2`. Select the content, click **Start** and **Auto-scroll**, then move the pointer inside the selection. Move it outside to pause. Automatic scrolling requires Accessibility access.
- **Edit precisely** with `⌘1` for actual pixels, `⌘0` to fit the window, and `⌘D` to duplicate an annotation. Use the arrow keys to nudge an annotation or crop. Hold Option for 10-pixel steps.
- **Find a capture** by filename or date with `⌘F` in capture history. Locate the original or saved image in Finder and retry failed writes.
- Fixed a case where copying text from a long screenshot repeated words at the boundary between recognition regions. Identical lines in different positions are preserved.
- Choose a separate night background, cancel a GIF export to return to the save dialog, and use the updated app and menu bar icons.

### Files and performance

- Enable **Settings → General → Command-line tool** to run `rimva beautify screenshot.png`. The command writes `screenshot-rimva.png` alongside the original and refuses to overwrite existing files.
- When a matching image file exists, Rimva can put its URL on the clipboard alongside the image. ClipMint can use the path to access the full-resolution file. Other apps with clipboard access can also read this path.
- Long images use less memory during import, preview, and PNG export. Saving keeps the original resolution. If you copy something else while an image is processing, Rimva keeps the newer clipboard contents.

Download `Rimva-0.3.0-arm64.zip`, extract it, and move `Rimva.app` to Applications. See the [installation guide](https://github.com/Yalyenea/Rimva/blob/v0.3.0/README.md#install) for first launch and permissions.

---

### 简体中文

Rimva 0.3.0 新增自动滚动长截屏、截图记录搜索和可选的命令行工具，降低了长图导入、预览和保存时的内存占用。

**仅支持搭载 Apple 芯片且运行 macOS 14 或更新版本的 Mac。** 此版本采用临时签名，未经 Apple 公证。

#### 截图与编辑

- **自动滚动长截屏**。按 `⌃⌥S` → `2` 框选正文，依次点“开始”和“自动滚动”。将指针移入选区开始，移出暂停。自动滚动需要辅助功能权限。
- **精细调整**。按 `⌘1` 查看原始像素，`⌘0` 适应窗口，`⌘D` 创建标注副本。方向键移动标注或裁剪框，按住 `⌥` 每次移动 10 像素。
- **截图记录搜索**。按 `⌘F` 搜索文件名或日期，支持在访达中定位原图和成图。原图写入失败时可重试。
- 修复长截图识字时接缝处可能重复几个词的问题。不同位置出现的相同文字会分别保留。
- 可以单独设置夜间背景。取消 GIF 导出后可返回保存面板。应用和菜单栏图标已更新。

#### 文件与性能

- 在“设置 → 通用”启用命令行工具后，运行 `rimva beautify screenshot.png` 即可按当前样式在原图旁生成 `screenshot-rimva.png`。已有同名文件时会停止。
- 复制图片时，若有匹配的本地文件，剪贴板会附带文件 URL，方便 ClipMint 等应用访问原尺寸图片。其他能读取剪贴板的应用也能看到该路径。
- 长图导出保留原始分辨率。处理图片期间若复制了其他内容，Rimva 会保留较新的剪贴板内容。

下载并解压 `Rimva-0.3.0-arm64.zip`，将 `Rimva.app` 拖入“应用程序”文件夹。首次启动和授权步骤见[安装说明](https://github.com/Yalyenea/Rimva/blob/v0.3.0/README.zh-CN.md#安装)。
