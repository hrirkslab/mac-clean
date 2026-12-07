#!/bin/bash
set -euo pipefail

cd "$(dirname "$0")/.."

swift build "$@" --configuration release --product MacClean
binary_dir=$(swift build "$@" --configuration release --show-bin-path)

bundle="$PWD/.build/Mac Clean.app"
stage=$(mktemp -d "$PWD/.build/mac-clean.XXXXXX")
trap 'rm -rf "$stage"' EXIT
staged_bundle="$stage/Mac Clean.app"

mkdir -p "$staged_bundle/Contents/MacOS"
mkdir -p "$staged_bundle/Contents/Resources"
install -m 755 "$binary_dir/MacClean" "$staged_bundle/Contents/MacOS/MacClean"
install -m 644 packaging/Info.plist "$staged_bundle/Contents/Info.plist"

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
codesign --force --sign - "$staged_bundle"

rm -rf "$bundle"
mv "$staged_bundle" "$bundle"
printf '%s\n' "$bundle"
