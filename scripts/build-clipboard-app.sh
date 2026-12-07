#!/bin/bash
set -euo pipefail

cd "$(dirname "$0")/.."

# AppKit uses the linked SDK version to choose its design. Keep the deployment
# target separate so a modern SDK can render Liquid Glass on supported macOS.
sdk_version=$(xcrun --sdk macosx --show-sdk-version)
deployment_target=$(/usr/libexec/PlistBuddy -c 'Print :LSMinimumSystemVersion' packaging/ClipHistory-Info.plist)
linker_options=(-Xlinker -platform_version -Xlinker macos -Xlinker "$deployment_target" -Xlinker "$sdk_version")
swift build "$@" "${linker_options[@]}" --configuration release --product ClipHistory
binary_dir=$(swift build "$@" "${linker_options[@]}" --configuration release --show-bin-path)

bundle="$PWD/.build/Clip History.app"
stage=$(mktemp -d "$PWD/.build/clip-history.XXXXXX")
trap 'rm -rf "$stage"' EXIT
staged_bundle="$stage/Clip History.app"

mkdir -p "$staged_bundle/Contents/MacOS"
mkdir -p "$staged_bundle/Contents/Resources"
install -m 755 "$binary_dir/ClipHistory" "$staged_bundle/Contents/MacOS/ClipHistory"
install -m 644 packaging/ClipHistory-Info.plist "$staged_bundle/Contents/Info.plist"

# Build the standard macOS icon set from square artwork with transparency.
icon_source="$PWD/packaging/AppIcon.png"
iconset="$stage/AppIcon.iconset"
if [[ ! -f "$icon_source" ]]; then
    printf 'Missing app icon source: %s\n' "$icon_source" >&2
    exit 1
fi
mkdir -p "$iconset"
for size in 16 32 128 256 512; do
    sips -z "$size" "$size" "$icon_source" --out "$iconset/icon_${size}x${size}.png" >/dev/null
    double_size=$((size * 2))
    sips -z "$double_size" "$double_size" "$icon_source" --out "$iconset/icon_${size}x${size}@2x.png" >/dev/null
done
iconutil -c icns "$iconset" -o "$staged_bundle/Contents/Resources/AppIcon.icns"
# An ad hoc signature's default requirement is the code hash, so every rebuild would lose the
# Accessibility grant. Pin the requirement to the bundle identifier to keep the grant across rebuilds.
codesign --force --sign - \
    --requirements '=designated => identifier "local.mac-clean.clip-history"' \
    "$staged_bundle"

rm -rf "$bundle"
mv "$staged_bundle" "$bundle"
printf '%s\n' "$bundle"
