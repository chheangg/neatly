#!/bin/sh
# Build the Neatly app with Xcode. Output: build/Build/Products/Debug/Neatly.app
#   scripts/app.sh           debug build
#   scripts/app.sh release   release build
#   scripts/app.sh run       build + open
set -e
cd "$(dirname "$0")/.."
export DEVELOPER_DIR="${DEVELOPER_DIR:-/Applications/Xcode.app/Contents/Developer}"
CONFIG=Debug; [ "$1" = "release" ] && CONFIG=Release
xcodegen generate --quiet
APP="build/Build/Products/$CONFIG/Neatly.app"
rm -rf "$APP"
xcodebuild -project Neatly.xcodeproj -scheme Neatly -configuration "$CONFIG" -derivedDataPath build \
  -destination 'platform=macOS,arch=arm64' build 2>&1 | grep -E "error:|warning: .*App/|BUILD (SUCCEEDED|FAILED)" || true
[ -d "$APP" ] || { echo "build failed"; exit 1; }
scripts/sign.sh "$APP" app.neatly.Neatly >/dev/null   # stable identity: folder permissions survive rebuilds
echo "$APP"
[ "$1" = "run" ] && open "$APP"
exit 0
