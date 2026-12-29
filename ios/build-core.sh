#!/bin/sh
set -eu
cd "$SRCROOT/.."
export PATH="$HOME/.local/bin:$HOME/.blood/bin:$PATH"
case "$PLATFORM_NAME" in
    iphoneos) target=ios-arm64 ;;
    iphonesimulator) target=ios-sim-arm64 ;;
    *) echo "error: Unsupported Blood platform: $PLATFORM_NAME" >&2; exit 1 ;;
esac
BLOOD_CC=/usr/bin/clang blood build oximiter --target "$target" --emit staticlib -o "$SCRIPT_OUTPUT_FILE_0"
