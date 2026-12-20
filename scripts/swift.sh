#!/bin/sh
# Use full Xcode: the FoundationModels @Generable macros are not in Command Line Tools.
export DEVELOPER_DIR="${DEVELOPER_DIR:-/Applications/Xcode.app/Contents/Developer}"
exec xcrun swift "$@"
