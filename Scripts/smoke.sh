#!/bin/bash
# Quick launch check of a built app. It reads the machine and draws the UI with made-up data;
# it closes nothing and writes no settings, so it is safe on a CI runner (unlike Scripts/drill.sh).
#   Scripts/smoke.sh                      checks "build/Dedotated Wam.app"
#   Scripts/smoke.sh <path to the .app>   checks that copy, for example one on a mounted disk image
#   --no-previews                         skips drawing the UI, for a machine whose icon service is stuck
set -euo pipefail

app=""
draw=yes
for arg in "$@"; do
  case "$arg" in
    --no-previews) draw=no ;;
    *) app="$arg" ;;
  esac
done
app="${app:-$(dirname "$0")/../build/Dedotated Wam.app}"
bin="$app/Contents/MacOS/DedotatedWam"
[ -x "$bin" ] || { echo "No app binary at $bin" >&2; exit 1; }

echo "Checking $app on $(uname -m), macOS $(sw_vers -productVersion); binary holds: $(lipo -archs "$bin")"
codesign --verify --strict "$app"

# The samplers and the closing order, from live readings.
snapshot="$("$bin" --print-snapshot)"
echo "$snapshot"
grep -q '^memory: ' <<<"$snapshot" || { echo "--print-snapshot printed no memory reading" >&2; exit 1; }
grep -q '^would close, in order: ' <<<"$snapshot" || { echo "--print-snapshot printed no closing order" >&2; exit 1; }

if [ "$draw" = no ]; then
  echo "Skipped drawing the previews. Smoke test passed."
  exit 0
fi

# Every menu bar style, the popover and each settings tab.
previews="$(mktemp -d)"
trap 'rm -rf "$previews"' EXIT
"$bin" --render-previews "$previews" &
pid=$!
for _ in $(seq 1 90); do kill -0 "$pid" 2>/dev/null || break; sleep 1; done
if kill -0 "$pid" 2>/dev/null; then
  # A hang would otherwise run until the job's time limit and say nothing. Show where it is stuck.
  echo "--render-previews was still running after 90 seconds. Drawn so far: $(ls "$previews" | tr '\n' ' ')" >&2
  echo "The deepest frames of its main thread:" >&2
  sample "$pid" 2 2>/dev/null | sed -n '/com.apple.main-thread/,/ Thread_/p' | sed -E 's/^[ +!:|]+//' | cut -c1-170 | tail -45 >&2 || true
  kill -9 "$pid" 2>/dev/null || true
  exit 1
fi
wait "$pid"
count="$(find "$previews" -name '*.png' -size +0 | wc -l | tr -d ' ')"
[ "$count" -gt 0 ] || { echo "--render-previews drew nothing" >&2; exit 1; }
echo "Drew $count previews. Smoke test passed."
