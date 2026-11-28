#!/bin/bash
# Quick launch check of a built app. It reads the machine and draws the UI with made-up data;
# it closes nothing and writes no settings, so it is safe on a CI runner (unlike Scripts/drill.sh).
#   Scripts/smoke.sh                      checks "build/Dedotated Wam.app"
#   Scripts/smoke.sh <path to the .app>   checks that copy, for example one on a mounted disk image
set -euo pipefail

app="${1:-$(dirname "$0")/../build/Dedotated Wam.app}"
bin="$app/Contents/MacOS/DedotatedWam"
[ -x "$bin" ] || { echo "No app binary at $bin" >&2; exit 1; }

echo "Checking $app on $(uname -m), macOS $(sw_vers -productVersion); binary holds: $(lipo -archs "$bin")"
codesign --verify --strict "$app"

# The samplers and the closing order, from live readings.
snapshot="$("$bin" --print-snapshot)"
echo "$snapshot"
grep -q '^memory: ' <<<"$snapshot" || { echo "--print-snapshot printed no memory reading" >&2; exit 1; }
grep -q '^would close, in order: ' <<<"$snapshot" || { echo "--print-snapshot printed no closing order" >&2; exit 1; }

# Every menu bar style, the popover and each settings tab.
previews="$(mktemp -d)"
trap 'rm -rf "$previews"' EXIT
"$bin" --render-previews "$previews"
count="$(find "$previews" -name '*.png' -size +0 | wc -l | tr -d ' ')"
[ "$count" -gt 0 ] || { echo "--render-previews drew nothing" >&2; exit 1; }
echo "Drew $count previews. Smoke test passed."
