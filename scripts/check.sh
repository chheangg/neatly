#!/bin/sh
# Build and test. Exit non-zero on any failure.
set -e
cd "$(dirname "$0")/.."
scripts/swift.sh build 2>&1 | grep -E "error|warning: unre|Build complete" || true
scripts/swift.sh build >/dev/null
scripts/swift.sh test 2>&1 | grep -E "✘|error:|Test run with"
scripts/swift.sh test >/dev/null 2>&1
echo "check: ok"
