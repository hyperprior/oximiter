#!/bin/sh
set -eu
cd "$(dirname "$0")/.."
export BLOOD_CC=${BLOOD_CC:-/usr/bin/clang}
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
app=$work/Oximiter.app
icons=$work/Oximiter.iconset
mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources" "$icons"
cp macos/Info.plist "$app/Contents/Info.plist"
blood build --release
cp oximiter "$app/Contents/MacOS/Oximiter"
for pt in 16 32 128 256 512; do
    for factor in 1 2; do
        suffix=''
        if [ "$factor" = 2 ]; then suffix=@2x; fi
        size=$((pt * factor))
        sips -s format png -z "$size" "$size" macos/Oximiter.svg \
            --out "$icons/icon_${pt}x${pt}${suffix}.png" >/dev/null
    done
done
iconutil -c icns "$icons" -o "$app/Contents/Resources/Oximiter.icns"
codesign --force --sign - "$app"
target=${1:-.}/Oximiter.app
if [ -e "$target" ] && [ "$(plutil -extract CFBundleIdentifier raw "$target/Contents/Info.plist")" != com.chrisaddy.oximiter ]; then
    echo "Refusing to replace another application at $target" >&2
    exit 1
fi
ditto "$app" "$target"
codesign --verify --strict "$target"
printf 'Built %s\n' "$target"
