#!/bin/sh
# Run with a configured Bloodshot checkout (c39a3753) after ./scripts/bloodshot setup.
# Usage: sh film/render.sh /path/to/bloodshot
set -eu
film=$(cd "$(dirname "$0")" && pwd)
cd "${1:?pass the path to a Bloodshot checkout}"
source_file=src/examples/flagship/oximiter.blood
assets=assets/oximiter
if [ -e "$source_file" ] || [ -e "$assets" ] || [ -L "$source_file" ] || [ -L "$assets" ]; then
    echo 'Oximiter already staged in this checkout' >&2
    exit 1
fi
# Bloodshot 0.1.x discovers films in its own workspace, not in the app package.
cp "$film/oximiter.blood.in" "$source_file"
trap 'rm -f "$source_file" "$assets"' EXIT
ln -s "$film/assets" "$assets"
./scripts/bloodshot verify oximiter
./scripts/bloodshot render oximiter "$film/oximiter.mp4" --shutter-samples 1
