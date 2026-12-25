<p>
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset=".github/assets/icon-dark.png">
    <img src=".github/assets/icon-light.png" alt="Rimva icon" width="88" height="88">
  </picture>
</p>

# Rimva

English | [简体中文](README.zh-CN.md)

A lightweight native macOS app for screenshots, backgrounds, annotations, copying, and saving.

## Install

Requires macOS 14 or later. Supports Apple silicon and Intel Macs.

1. Download the universal ZIP from [Releases](https://github.com/Yalyenea/Rimva/releases) and extract it.
2. Drag `Rimva.app` to Applications.
3. Release builds are not notarized by Apple. If macOS blocks the app, run this in Terminal:

   ```sh
   xattr -dr com.apple.quarantine /Applications/Rimva.app
   ```

4. Open Rimva and allow screen recording in System Settings → Privacy & Security → Screen Recording. You may need to grant access again after an update.

## Features

- Region, window, full-screen, and scrolling capture.
- Screen recording with MP4 and GIF export.
- Arrows, lines, rectangles, ellipses, triangles, text, numbered steps, solid redactions, cropping, undo, and redo.
- 12 Rosé Pine background presets: six color palettes, each with gradient and abstract variants. Custom images, image folders, and macOS wallpapers are also supported.
- Padding, separate screenshot and background corner radii, screenshot opacity, shadows, and light and dark backgrounds. Screenshot corners can remain transparent with the background disabled.
- Canvas zooming, scrolling, and panning for editing long screenshots.
- On-device text recognition, copying text from captures and images, and Live Text selection.
- English and Simplified Chinese, system language and appearance, and Rosé Pine and Standard themes.
- Configurable global and copy shortcuts, automatic copying and saving, and PNG export.
- Quiet launch at login and an optional menu bar icon.
- An optional [command-line tool](#command-line-tool) for applying the current style to an image.

The editor's background button opens a floating panel. It shares styles with Settings, so changes stay in sync. The eye button beside it hides or restores the background for the current image. Padding sets the image margins directly.

The padding slider marks 0, 32, 64, 96, 128, and 160 px, while dragging accepts every integer value. In the editor, `⇧↑` / `⇧↓` moves between padding marks; `⇧+` / `⇧−` adjusts screenshot corners by 1 px.

## Capture

Press `⌃⌥S` to open the capture launcher, then choose a mode:

| Key | Action |
| --- | --- |
| `1` | Region capture |
| `2` | Scrolling capture |
| `3` | Window capture |
| `4` | Full-screen capture |
| `5` | Open editor |
| `6` | Open settings |
| `7` | Record a screen region |

You can also click the launcher controls. The launcher stays above other windows; the editor and settings buttons are stacked at the right. The Rimva menu bar menu shows the current global shortcuts beside their actions.

Press the capture shortcut again to cancel the selection. Switching to another app cancels region or window selection.

Window capture highlights the window under the pointer, including system menu bar popovers. Click or press Return to capture its native corners, transparency, and shadow. The launcher and window selector preserve the current window's focus so system popovers can stay open. Press Space to switch between region and window modes.

Region and full-screen capture show a confirmation bar. Choose Capture to apply automatic output actions, or Edit to open the editor. Press Escape to cancel or Return to capture. Hold Option to change **Capture** to **Compress** in place, then click to copy a compressed image once. The bar avoids the notch, menu bar, and Dock, moving inside the selection when needed.

When a capture opens the editor directly, the captured image moves into the canvas unless Reduce Motion is enabled in macOS.

Choose Copy text (`⇧⌘C`) in the region or full-screen confirmation bar to recognize the selection, copy plain text, and return to the previous app. If no text is found, the selection stays available for adjustment and another attempt.

Region capture keeps dimensions, aspect ratio, and action buttons on one row, in the order Copy text → Edit → Cancel → Capture. Enter a width and height in pixels, or choose Free, 1:1, 4:3, or 16:9. Escape cancels even when a dimension field or ratio panel has focus.

To select interface elements in region capture, grant Accessibility access under Settings → Capture → Detect interface elements. Hover to highlight an element, click to select it, or drag to draw an area.
Automatic selection follows the text bounds of paragraphs and groups of paragraphs, including quotes and inline links. It keeps up to 8 points of space on each side within the window and display edges.

To record, press `⌃⌥S` → `7`, drag to select an area, then choose Record. Choose Stop on the floating toolbar, then pick MP4 or GIF in the save dialog. Screen recordings are silent.

Open Editor After Capture is off by default. After copying or saving, Rimva returns to the previous app and shows a compact confirmation with an Edit button styled to match the capture controls. It stays visible for four seconds. Hover to keep it visible. Choose Edit to continue working on that capture.

After the confirmation disappears, `⌃⌥S` → `5` restores the latest original if the editor is empty. Existing edits are preserved. If automatic output is disabled or fails, Rimva opens the editor to retain the image.

For scrolling capture, select the scrolling content, excluding fixed sidebars and scrollbars. Scroll down manually in sections; Rimva captures intermediate frames and stitches overlapping content. Before scrolling begins, the first screen stays live so caret and hover changes do not trigger a matching warning. Choose Done to apply automatic output actions, or Open in Editor to continue editing. If matching is unreliable, you can roll back, select a new region, or keep the portion already stitched.

The first capture requires screen recording access in System Settings.

## Edit and save

Hover over a tool to see its name and shortcut. Typing in a text field does not trigger tool shortcuts.

| Shortcut | Tool | Shortcut | Tool |
| --- | --- | --- | --- |
| `V` | Select | `A` | Arrow |
| `L` | Line | `R` | Rectangle |
| `E` | Ellipse | `G` | Triangle |
| `T` | Text | `N` | Number |
| `M` | Redact | `C` | Crop |
| `B` | Background panel | `O` | Select text |
| `⇧⌘C` | Copy text | | |

Hold Shift while dragging with the Ellipse tool to draw a circle.

Copying keeps the editor open. Use `⌘S` to save or `⇧⌘S` to save as. Closing or replacing an unsaved image prompts you to save.

When confirming a capture or working in the editor, press `⌘↵` to copy the full-size image or `⌥⌘↵` to copy a compressed version. Both work even when Auto copy is off. You can also Option-click a window or the Done button after scrolling to copy a compressed image. In the editor and capture history, Option-click the copy button or right-click it and choose Copy Compressed.

Under **Settings → Action shortcuts**, click the shortcut for Copy image, Copy Compressed, or Copy text and press a new combination. Use the buttons beside it to clear it or restore the default. Rimva flags conflicts and keeps the previous shortcut.

For automatic compression, enable **Settings → Capture → Auto copy**, then choose **Compressed** under **Copy as**. You can set **Copy quality** to High, Balanced (default), or Small even when Auto copy is off.

Rimva uses the width to scale tall screenshots, keeps transparency in PNG, and uses JPEG only when it saves at least 15% over PNG. If compression would not reduce the size, Rimva copies the original PNG. The confirmation shows the clipboard size. Saved PNGs and capture history keep their original resolution.

When a matching local image exists, Rimva includes its file URL on the clipboard under `app.rimva.image-file-url`. ClipMint can use this path to preview and copy the full-resolution file. Other apps with clipboard access can also read the path. If unsaved edits have no matching file, Rimva copies only the image data.

Choose Copy text at the top right, or press `⇧⌘C`, to recognize the current image with its crop, annotations, and redactions applied. Recognition runs on the Mac, detects languages automatically, and preserves recognized line breaks, including in long screenshots. An empty result leaves the clipboard unchanged.

Press `O` to select text directly in the image, then press `⌘C` or choose Copy text in the floating bar. Press `O` again, Escape, or Done to return to editing. Image text selection requires a Mac that supports Live Text.

The stacked-image icon at the top right opens capture history. It reads PNG, JPG, and JPEG files from the top level of the configured save folder and keeps local originals of new captures. An automatically saved capture appears once. Select a thumbnail to edit it in the current window, or use its Copy button to copy the original.

Opening history, changing the save folder, or selecting Refresh reloads the files. Switching images prompts you to save unsaved edits.

Image imports are checked before decoding: up to 32,768 pixels per side and 100 million pixels total, with a decoded-memory limit based on bit depth. Import decoding, export rendering, PNG encoding, and file writes run in the background. Saves preserve request order. If you edit the current document during scrolling capture, the completed capture stays in history without replacing those edits.

Closing the editor releases its image and previews. After capture writes finish and the app is idle for five seconds, Rimva returns unused allocator pages to the system. Opening a window or starting capture cancels pending reclamation.

Quiet Launch at Login runs Rimva in the background. If the menu bar icon is hidden, press `⌃⌥S` → `6` to open Settings.

## Command-line tool

Turn on **Settings → General → Command-line tool** to install `~/.local/bin/rimva`. Turn it off to remove the link. The command updates with the app when you replace Rimva in the same location.

```sh
rimva beautify screenshot.png
rimva beautify photo.jpg -o result.png
rimva --help
```

The first command writes `screenshot-rimva.png` next to the original. Use `-o` or `--output` to choose a PNG path. The command prints the saved path and never overwrites existing files.

Rimva applies your saved style and appearance to a PNG or JPEG, even when the app is closed. If your shell cannot find `rimva`, run `~/.local/bin/rimva` directly or add `~/.local/bin` to your `PATH`.

## Development

Requires macOS 14 or later, Xcode 26 or later, and [just](https://github.com/casey/just). Rimva uses Swift Package Manager with no third-party dependencies. Its Icon Composer assets require Xcode 26 or later.

### Configure a stable signing identity

List available code signing identities:

```sh
just signing-identities
```

Write a long-term certificate's SHA-1 or full name to `.codesign-identity` in the project root. This local, single-line file is ignored by Git. An environment variable takes precedence:

```sh
export RIMVA_CODESIGN_IDENTITY='<certificate SHA-1 or full name>'
```

The certificate and its private key must be in the keychain. A missing identity stops the build. Local builds require a stable certificate; keep personal certificate details out of commits.

### Build and test

```sh
just run          # Build and launch the Debug app
just test         # Run tests in Release configuration
just build        # Build the Release app
just build-debug  # Build the Debug app
just verify       # Verify the app signature
just preview all  # Render both themes, languages, and appearances
```

UI previews are saved to `.tmp/ui-preview/`. Use `just preview-live` to open a separate sample window.

The app bundle is `.tmp/Rimva.app`, with the fixed bundle identifier `com.yfff.Rimva`. Quit any running instance before `just run`. The command launches the signed app bundle. Running `zsh scripts/build.sh` directly defaults to Debug.

Use Release builds from `just build` or `just install` for scrolling capture and performance checks.

### Install and update a local build

Use `/Applications/Rimva.app` for daily use:

```sh
just install  # Build and install Release; quit Rimva first
just launch   # Launch the installed app
```

The installer verifies signatures and rejects updates while Rimva is running. It requires the old and new signing identities to match. When intentionally migrating from an older ad hoc signature to a stable certificate, allow that identity change once:

```sh
RIMVA_ALLOW_IDENTITY_CHANGE=1 just install
just launch
```

After migration, grant screen recording access again in System Settings. Keeping the same certificate, bundle identifier, and install path should preserve access during normal updates. Follow any macOS request to confirm access again.

### GitHub releases

GitHub Actions runs tests, builds a universal macOS app, and verifies its signature and both architectures. Pushing a tag that matches the version in `Sources/Info.plist`, such as `v0.1.0`, creates a release with the ZIP and `SHA256SUMS`. Release builds use ad hoc signing and are not notarized by Apple.

Run the Release workflow manually in Actions to produce build artifacts without publishing a release.

## Project layout

- `Sources/Rimva/`: application, capture flow, editor, settings, and export.
- `Sources/RimvaCore/`: image rendering, scrolling stitcher, background models, and localization resources.
- `Tests/RimvaCoreTests/`: rendering, stitching, background, and localization tests.
- `Tests/RimvaTests/`: editor state, tool shortcuts, capture selection, and export tests.

## License

[MIT](LICENSE)
