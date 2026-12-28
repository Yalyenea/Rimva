#!/bin/zsh
set -euo pipefail
app="${1:?请指定 Rimva.app 路径}"

if [[ "$(lipo -archs "$app/Contents/MacOS/Rimva")" != arm64 ]]; then
    print -u2 'Rimva 应用包只能包含 arm64 架构。'
    exit 1
fi
if [[ "$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "$app/Contents/Info.plist")" != 'com.yfff.Rimva' ]]; then
    print -u2 'Rimva 应用标识不匹配。'
    exit 1
fi
codesign --verify --deep --strict "$app"
