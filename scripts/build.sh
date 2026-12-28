#!/bin/zsh
set -euo pipefail
cd "${0:A:h:h}"
configuration="${1:-debug}"
if (( $# > 1 )) || [[ "$configuration" != debug && "$configuration" != release ]]; then
    print -u2 '用法：zsh scripts/build.sh [debug|release]'
    exit 1
fi
app_path="$PWD/.tmp/Rimva.app"
build_arguments=(--configuration "$configuration" --arch arm64 --scratch-path .tmp/swift-build)
if [[ "$configuration" == release ]]; then
    build_arguments+=(-debug-info-format none)
fi
case "${RIMVA_SIGNING_MODE:-certificate}" in
    certificate)
        signing_identity="${RIMVA_CODESIGN_IDENTITY:-}"
        if [[ -z "$signing_identity" && -f .codesign-identity ]]; then
            signing_identity="$(< .codesign-identity)"
        fi
        if [[ -z "$signing_identity" || "$signing_identity" == "-" ]]; then
            print -u2 '请配置固定签名证书：设置 RIMVA_CODESIGN_IDENTITY，或将证书 SHA-1 写入 .codesign-identity。'
            exit 1
        fi
        if ! security find-identity -v -p codesigning | /usr/bin/grep -Fq -- "$signing_identity"; then
            print -u2 '配置的签名证书不可用。请用 just signing-identities 检查本机证书。'
            exit 1
        fi
        ;;
    adhoc)
        # Public builds without a Developer ID must explicitly opt into ad hoc signing.
        signing_identity="-"
        ;;
    *) print -u2 '签名模式必须是 certificate 或 adhoc。'; exit 1 ;;
esac
# Replacing a running development bundle would invalidate its live signature.
if /bin/ps -axo comm= | /usr/bin/grep -Fxq "$app_path/Contents/MacOS/Rimva"; then
    print -u2 '请先退出开发版 Rimva，再重新构建。'
    exit 1
fi
swift build "${build_arguments[@]}"
binary_dir="$(swift build "${build_arguments[@]}" --show-bin-path)"
mkdir -p "$app_path/Contents/MacOS"
mkdir -p "$app_path/Contents/Resources"
executable="$app_path/Contents/MacOS/Rimva"
cp "$binary_dir/Rimva" "$executable"
install -m 755 scripts/rimva "$app_path/Contents/Resources/rimva"
# SwiftPM links Sparkle beside the executable. The installed app loads it from Frameworks.
xcrun install_name_tool -add_rpath '@executable_path/../Frameworks' "$executable"
framework="$app_path/Contents/Frameworks/Sparkle.framework"
mkdir -p "$framework"
# Rimva is not sandboxed. Sparkle's optional XPC services and SDK headers are unused.
rsync -a --delete --delete-excluded --exclude=Headers --exclude=PrivateHeaders --exclude=Modules \
    --exclude=XPCServices "$binary_dir/Sparkle.framework/" "$framework/"
cp .tmp/swift-build/artifacts/*/Sparkle/LICENSE "$app_path/Contents/Resources/Sparkle-LICENSE.txt"
for binary in "$framework"/Versions/Current/{Sparkle,Autoupdate,Updater.app/Contents/MacOS/Updater}; do
    if [[ "$(lipo -archs "$binary")" != arm64 ]]; then
        lipo "$binary" -thin arm64 -output "$binary"
    fi
done
codesign --force --sign "$signing_identity" --timestamp=none "$framework"
if [[ "$configuration" == release ]]; then
    # SwiftPM can embed the developer's Xcode directory even without debug info.
    # Keep the system and loader-relative search paths for the packaged app.
    xcrun otool -l "$executable" |
        sed -nE 's|^[[:space:]]*path (/.+\.xctoolchain/usr/lib/swift[^/]*/macosx) \(offset [[:digit:]]+\)$|\1|p' |
        sort -u | while IFS= read -r rpath; do
            xcrun install_name_tool -delete_rpath "$rpath" "$executable"
        done
fi
# Mirror the generated bundle so removed or renamed presets cannot survive an update.
rsync -a --delete "$binary_dir/Rimva_RimvaCore.bundle/" "$app_path/Contents/Resources/Rimva_RimvaCore.bundle/"
# Xcode's shared icon compiler can retain another project's working directory.
xcrun actool "$PWD/Sources/AppIcon.icon" --compile "$app_path/Contents/Resources" \
    --app-icon AppIcon --include-all-app-icons --platform macosx --target-device mac \
    --minimum-deployment-target 14.0 --output-partial-info-plist "$PWD/.tmp/swift-build/AppIcon-partial.plist" \
    --output-format human-readable-text --errors --warnings
for language in en zh-Hans; do
    mkdir -p "$app_path/Contents/Resources/$language.lproj"
    cp "Sources/RimvaCore/Resources/$language.lproj/InfoPlist.strings" "$app_path/Contents/Resources/$language.lproj/"
done
cp Sources/Info.plist "$app_path/Contents/Info.plist"
if [[ "$signing_identity" != "-" ]]; then
    # A locally signed build must not silently switch to the public ad hoc identity.
    plutil -insert SUDefaultsDomain -string com.yfff.Rimva.development.updates "$app_path/Contents/Info.plist"
    plutil -insert SUAllowsAutomaticUpdates -bool false "$app_path/Contents/Info.plist"
fi
codesign --force --sign "$signing_identity" --timestamp=none --identifier com.yfff.Rimva "$app_path"
zsh scripts/verify.sh "$app_path"
echo "$app_path"
