#!/bin/sh
# Build the CLI (release), sign it with a stable identity, and (re)install the login watcher.
set -e
cd "$(dirname "$0")/.."
scripts/swift.sh build -c release 2>&1 | grep -E "error|Build complete" || true
scripts/sign.sh .build/release/neatly app.neatly.cli
.build/release/neatly install >/dev/null && echo "watcher installed"
