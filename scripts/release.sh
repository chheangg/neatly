#!/bin/sh
# Build a Neatly you can hand to someone: dist/Neatly-<version>.dmg (and .zip).
# - With a "Developer ID Application" certificate in the keychain: signed, then notarized and stapled if
#   NOTARY_PROFILE names a notarytool keychain profile (xcrun notarytool store-credentials <name> …).
#   Friends just open it.
# - Without one: signed ad hoc. Friends open it once via System Settings → Privacy & Security → Open Anyway.
set -e
cd "$(dirname "$0")/.."
export DEVELOPER_DIR="${DEVELOPER_DIR:-/Applications/Xcode.app/Contents/Developer}"
scripts/check.sh >/dev/null && echo "release: tests ok"
scripts/app.sh release >/dev/null
APP="build/Build/Products/Release/Neatly.app"
VERSION=$(/usr/libexec/PlistBuddy -c "Print CFBundleShortVersionString" "$APP/Contents/Info.plist")
IDENTITY=$(security find-identity -v -p codesigning | sed -n 's/.*"\(Developer ID Application:[^"]*\)".*/\1/p' | head -1)
SIGN="${IDENTITY:--}"
echo "release: signing $VERSION with ${IDENTITY:-ad hoc (no Developer ID)}"
# Inside out: the bundled CLI first, then the app. Hardened runtime + timestamp are what notarization wants.
[ -n "$IDENTITY" ] && TS="--timestamp" || TS=""
codesign --force --options runtime $TS --identifier app.neatly.cli --sign "$SIGN" "$APP/Contents/Helpers/neatly"
codesign --force --options runtime $TS --sign "$SIGN" "$APP"
codesign --verify --deep --strict "$APP" && echo "release: signature ok"
mkdir -p dist
rm -f "dist/Neatly-$VERSION.zip" "dist/Neatly-$VERSION.dmg"
ditto -c -k --keepParent "$APP" "dist/Neatly-$VERSION.zip"
STAGE=$(mktemp -d); cp -R "$APP" "$STAGE/"; ln -s /Applications "$STAGE/Applications"
hdiutil create -quiet -volname "Neatly $VERSION" -srcfolder "$STAGE" -ov -format UDZO "dist/Neatly-$VERSION.dmg"
rm -rf "$STAGE"
if [ -n "$IDENTITY" ] && [ -n "$NOTARY_PROFILE" ]; then
  codesign --force --timestamp --sign "$IDENTITY" "dist/Neatly-$VERSION.dmg"
  xcrun notarytool submit "dist/Neatly-$VERSION.dmg" --keychain-profile "$NOTARY_PROFILE" --wait
  xcrun stapler staple "dist/Neatly-$VERSION.dmg"
  echo "release: notarized"
else
  echo "release: NOT notarized. Friends: open the app once via System Settings → Privacy & Security → Open Anyway."
fi
echo "dist/Neatly-$VERSION.dmg"
