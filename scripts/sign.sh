#!/bin/sh
# Sign a binary or app with a stable identity, so macOS remembers folder permissions across rebuilds.
# (Ad hoc signatures change every build, and macOS asks for Desktop/Documents/Downloads again each time.)
# Identity: $NEATLY_SIGN, else Developer ID Application, else Apple Development, else ad hoc.
#   scripts/sign.sh <path> <identifier>
set -e
TARGET="$1"; IDENT="$2"
ID="${NEATLY_SIGN:-}"
[ -z "$ID" ] && ID=$(security find-identity -v -p codesigning 2>/dev/null | grep -m1 "Developer ID Application" | sed -E 's/.*"(.*)"/\1/')
[ -z "$ID" ] && ID=$(security find-identity -v -p codesigning 2>/dev/null | grep -m1 "Apple Development" | sed -E 's/.*"(.*)"/\1/')
[ -z "$ID" ] && ID="-"
if [ -d "$TARGET" ]; then
  # An app: sign the bundled helper first, then the app (keeping its entitlements).
  HELPER="$TARGET/Contents/Helpers/neatly"
  [ -f "$HELPER" ] && codesign --force --sign "$ID" --identifier app.neatly.cli "$HELPER" 2>/dev/null
  codesign --force --sign "$ID" --identifier "${IDENT:-app.neatly.Neatly}" --preserve-metadata=entitlements "$TARGET" 2>/dev/null
else
  codesign --force --sign "$ID" --identifier "${IDENT:-app.neatly.cli}" "$TARGET" 2>/dev/null
fi
echo "signed $(basename "$TARGET") with ${ID}"
