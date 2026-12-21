#!/bin/sh
# Real screenshot of the app with a sample home, drawn as if focused, without touching the person's app or focus.
#   scripts/capture/shot.sh <sample home> <activity|rules|suggestions|space> <out.png> [light|dark] [WxH] [text to type into Tell Neatly]
# Fill the sample home first: CFFIXED_USER_HOME=<home> .build/debug/neatly plan / apply … (never the real home).
set -e
[ $# -ge 3 ] || { sed -n 2,5p "$0"; exit 1; }
cd "$(dirname "$0")/../.."
T="${TMPDIR:-/tmp}/neatly-capture"; mkdir -p "$T"
xcrun clang -fobjc-arc -dynamiclib -framework AppKit -arch arm64 -mmacosx-version-min=26.0 -o "$T/inject-$$.dylib" scripts/capture/inject.m
cat > "$T/win-$$.swift" <<'S'
import CoreGraphics
let pid = Int(CommandLine.arguments[1])!
for w in CGWindowListCopyWindowInfo([.optionAll], kCGNullWindowID) as! [[String: Any]]
where w["kCGWindowOwnerPID"] as? Int == pid && w["kCGWindowName"] as? String == "Neatly" { print(w["kCGWindowNumber"]!); break }
S
export CFFIXED_USER_HOME="$1" NEATLY_OWNER="Sam Rivera" NEATLY_SECTION="$2" CAP_LOOK="${4:-light}" CAP_SIZE="${5:-1000x680}"
[ -n "$6" ] && export CAP_SAY="$6"
DYLD_INSERT_LIBRARIES="$T/inject-$$.dylib" build/Build/Products/Debug/Neatly.app/Contents/MacOS/Neatly -ApplePersistenceIgnoreState YES >/dev/null 2>&1 &
P=$!; sleep 6; [ -n "$6" ] && sleep 6
screencapture -x -o -l"$(env -u CFFIXED_USER_HOME xcrun swift "$T/win-$$.swift" $P)" "$3"
kill $P; rm -f "$T"/*-$$.*
