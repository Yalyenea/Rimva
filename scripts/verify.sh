#!/bin/zsh
set -euo pipefail
app="${1:?请指定 Rimva.app 路径}"

framework="$app/Contents/Frameworks/Sparkle.framework"
for binary in "$app/Contents/MacOS/Rimva" "$framework"/{Sparkle,Autoupdate,Updater.app/Contents/MacOS/Updater}; do
    if [[ ! -x "$binary" || "$(lipo -archs "$binary")" != arm64 ]]; then
        print -u2 "缺少可执行文件或架构不符合 arm64 要求：$binary"
        exit 1
    fi
done
if [[ "$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "$app/Contents/Info.plist")" != 'com.yfff.Rimva' ]]; then
    print -u2 'Rimva 应用标识不匹配。'
    exit 1
fi
codesign --verify --deep --strict "$app"
