#!/usr/bin/env bash
# Closing the window must hide Lantern to the tray, not quit it (#9403).
# Run under xvfb-run.
set -euo pipefail

BIN="${LANTERN_BIN:-/usr/bin/lantern}"
LOG="${LANTERN_CLOSE_SMOKE_LOG:-/tmp/lantern-close-smoke.log}"
ARM_WAIT="${LANTERN_CLOSE_ARM_WAIT:-30}"
HIDE_WAIT="${LANTERN_CLOSE_HIDE_WAIT:-15}"
X11="$(dirname "$0")/x11_window.py"

"$BIN" >"$LOG" 2>&1 &
pid=$!
trap 'kill "$pid" 2>/dev/null || true' EXIT

fail() {
  echo "close-to-tray smoke: $1"
  grep -v "no translations in" "$LOG" | tail -n 400 || true
  ls -la "$(dirname "$(readlink -f "$BIN")")/lib" || true
  exit 1
}

wid=""
for _ in $(seq 1 60); do
  kill -0 "$pid" 2>/dev/null || fail "app exited before showing a window"
  wid="$(python3 "$X11" find || true)"
  [[ -n "$wid" ]] && break
  sleep 1
done
[[ -n "$wid" ]] || fail "no window after 60s"

# Close interception is armed only once the first frame is on screen. The app
# logs when it is; fall back to the full wait if that line never shows.
for _ in $(seq 1 "$ARM_WAIT"); do
  grep -Fq "Window close now hides to tray" "$LOG" && break
  sleep 1
done
kill -0 "$pid" 2>/dev/null || fail "app exited before the close request"

python3 "$X11" close "$wid"

window_state="viewable"
for _ in $(seq 1 "$HIDE_WAIT"); do
  sleep 1
  kill -0 "$pid" 2>/dev/null || fail "app exited when its window was closed"
  window_state="$(python3 "$X11" state "$wid")"
  [[ "$window_state" == "hidden" ]] && break
done
[[ "$window_state" == "hidden" ]] || fail "window is $window_state after the close request, expected hidden"

echo "close-to-tray smoke: app stayed up and the window hid"
