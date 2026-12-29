#!/bin/sh
# Builds "Container Deploy.app" and puts it beside this directory, or into the directory given as argument.
# Needs Apple's Command Line Tools: xcode-select --install
set -eu
source=$(cd "$(dirname "$0")" && pwd)
target=${1:-$(dirname "$source")}
# Outside of iCloud, whose attributes make signing fail
work="${HOME:?}/Library/Caches/container-deploy-build"
mkdir -p "$work"
cd "$source"
# The SDK of macOS 27 needs a SwiftUI plugin that only Xcode has. With the Command Line Tools, use the SDK before it
tools=$(xcode-select -p)
former="$tools/SDKs/MacOSX26.sdk"
if [ -z "${SDKROOT:-}" ] && [ "${tools##*/}" = CommandLineTools ] && [ -d "$former" ]; then export SDKROOT="$former"; fi
swift build -c release --product ContainerDeploy --scratch-path "$work/swift"

stage=$(mktemp -d "$work/stage.XXXXXX")
app="$stage/Container Deploy.app"
mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources"
cp "$work/swift/release/ContainerDeploy" "$app/Contents/MacOS/"
cp Resources/ionos-dns.py "$app/Contents/Resources/"
cp Resources/Info.plist "$app/Contents/"
icons="$stage/AppIcon.iconset"
mkdir "$icons"
for size in 16 32 128 256 512; do
    sips -z $size $size Resources/icon.png --out "$icons/icon_${size}x${size}.png" >/dev/null
    sips -z $((size * 2)) $((size * 2)) Resources/icon.png --out "$icons/icon_${size}x${size}@2x.png" >/dev/null
done
iconutil -c icns "$icons" -o "$app/Contents/Resources/AppIcon.icns"
xattr -cr "$app"
codesign --force --sign - "$app"
codesign --verify --strict "$app"

old="$target/Container Deploy.app"
if [ -e "$old" ]; then mv "$old" "$stage/former.app"; fi
ditto "$app" "$old"
echo "Built $old"
