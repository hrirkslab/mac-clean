#!/bin/bash
set -euo pipefail

repo_root=$(cd "$(dirname "$0")/.." && pwd)
cd "$repo_root"

# Keep the build pipeline and its SwiftPM argument handling in one place.
"$repo_root/scripts/build-app.sh" "$@"

app="$repo_root/.build/Mac Clean.app"
info="$app/Contents/Info.plist"
binary="$app/Contents/MacOS/MacClean"

if [[ ! -d "$app" || ! -f "$info" || ! -x "$binary" ]]; then
    echo "Expected a complete app bundle at: $app" >&2
    exit 1
fi

version=$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$info")
if [[ -z "$version" ]]; then
    echo "CFBundleShortVersionString is empty in $info" >&2
    exit 1
fi

architectures=$(lipo -archs "$binary")
case " $architectures " in
    *" arm64 "*) ;;
    *) echo "Built app is not Apple silicon (arm64): $architectures" >&2; exit 1 ;;
esac

codesign --verify --deep --strict --verbose=2 "$app"

release_dir="$repo_root/.build/releases"
mkdir -p "$release_dir"
stage=$(mktemp -d "$release_dir/.package.XXXXXX")
cleanup() { rm -rf "$stage"; }
trap cleanup EXIT HUP INT TERM

source_dir="$stage/source"
mkdir -p "$source_dir"
ditto "$app" "$source_dir/Mac Clean.app"
ln -s /Applications "$source_dir/Applications"

artifact="$release_dir/Mac-Clean-$version-arm64.dmg"
temporary_dmg="$stage/Mac-Clean-$version-arm64.dmg"
hdiutil create \
    -volname "Mac Clean $version" \
    -srcfolder "$source_dir" \
    -format UDZO \
    -ov "$temporary_dmg"

# The staging directory and destination share a filesystem, so this publishes
# the finished image in one rename without exposing a partial artifact.
mv -f "$temporary_dmg" "$artifact"
printf '%s\n' "$artifact"
