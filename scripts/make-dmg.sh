#!/bin/bash
# Builds DJ Mac with the agent helper and the agent skills inside, and packs it into dist/DJMac-<version>.dmg.
# Usage: scripts/make-dmg.sh [version] [build number]
set -euo pipefail
cd "$(dirname "$0")/.."

version="${1:-$(sed -n 's/.*MARKETING_VERSION = \(.*\);/\1/p' DJMac.xcodeproj/project.pbxproj | head -1)}"
build="${2:-1}"
app=DerivedData/Build/Products/Release/DJMac.app

xcodebuild -project DJMac.xcodeproj -scheme DJMac -configuration Release -derivedDataPath DerivedData \
    -destination 'generic/platform=macOS' ARCHS=arm64 MARKETING_VERSION="$version" CURRENT_PROJECT_VERSION="$build" \
    -quiet build
swift build -c release --arch arm64 --package-path DJAgent
helper="$(swift build -c release --arch arm64 --package-path DJAgent --show-bin-path)/djmac-mcp"

stage="$(mktemp -d)"
trap 'rm -rf "$stage"' EXIT
ditto "$app" "$stage/DJMac.app"
mkdir -p "$stage/DJMac.app/Contents/Helpers"
cp "$helper" "$stage/DJMac.app/Contents/Helpers/djmac-mcp"
for skill in dj-mix dj-live; do
    mkdir -p "$stage/DJMac.app/Contents/Resources/$skill"
    cp .claude/skills/$skill/*.md "$stage/DJMac.app/Contents/Resources/$skill/"
done

# Signed for this Mac only ("ad hoc"): there is no Apple Developer ID, so macOS asks before the first launch.
codesign --force --sign - "$stage/DJMac.app/Contents/Helpers/djmac-mcp"
codesign --force --sign - "$stage/DJMac.app"
codesign --verify --deep --strict "$stage/DJMac.app"

ln -s /Applications "$stage/Applications"
mkdir -p dist
hdiutil create -volname "DJ Mac" -srcfolder "$stage" -format UDZO -ov "dist/DJMac-$version.dmg"
