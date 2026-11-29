#!/usr/bin/env bash
# Release gate: launches the built app, lets it settle, then fails if its average CPU or its peak
# memory footprint is over budget. The copy that was running before is started again after.
#
#   APP=path/to/Nudge\ Lamp.app  SETTLE=20  WINDOW=60  MAX_CPU=1.0  MAX_MB=50
#
# Numbers depend on what is going on: busy sessions animate the bulb, and a session that needs
# you makes the app ask your terminal for its focused tab. Run it with your usual sessions open.
# CPU counts the app only, not the short-lived commands it runs (claude agents, osascript, rex).
set -euo pipefail

cd "$(dirname "$0")/.."
APP="${APP:-build/Nudge Lamp.app}"
SETTLE="${SETTLE:-20}"
WINDOW="${WINDOW:-60}"
MAX_CPU="${MAX_CPU:-1.0}"
MAX_MB="${MAX_MB:-50}"

cpu_seconds() { ps -o time= -p "$1" | awk -F: '{ s = 0; for (i = 1; i <= NF; i++) s = s * 60 + $i; print s }'; }
# $2 is phys_footprint (now) or phys_footprint_peak (highest since launch).
footprint_mb() { footprint -p "$1" -f bytes --noCategories | awk -v k="$2:" '$1 == k { printf "%.1f", $2 / 1048576; exit }'; }

previous="$(ps -axo command= | sed -n 's#^\(/.*\.app\)/Contents/MacOS/NudgeLamp\( --enable-login-item\)\{0,1\}$#\1#p' | head -1)"
stop_all() {
  pkill -x NudgeLamp || true
  for _ in {1..25}; do pgrep -x NudgeLamp >/dev/null || return 0; sleep 0.2; done
  pkill -9 -x NudgeLamp || true
}
restore() {
  stop_all
  # An `&&` here would make the script exit 1 when nothing was running before, as on CI.
  if [[ -n "$previous" ]]; then open "$previous"; fi
}

stop_all
trap restore EXIT
open "$APP"
# The oldest NudgeLamp is the app; it starts its helpers under the same name.
for _ in {1..50}; do pid="$(pgrep -o -x NudgeLamp || true)" && [[ -n "$pid" ]] && break; sleep 0.2; done
[[ -n "${pid:-}" ]] || { echo "resource check: $APP did not start" >&2; exit 1; }

echo "Settling for ${SETTLE}s, then measuring pid $pid for ${WINDOW}s..."
sleep "$SETTLE"
start="$(cpu_seconds "$pid")"
sleep "$WINDOW"
end="$(cpu_seconds "$pid")"
cpu="$(awk -v a="$start" -v b="$end" -v w="$WINDOW" 'BEGIN { printf "%.2f", (b - a) / w * 100 }')"
mem="$(footprint_mb "$pid" phys_footprint)"
peak="$(footprint_mb "$pid" phys_footprint_peak)"
[[ -n "$mem" && -n "$peak" ]] || { echo "resource check: no memory reading from footprint" >&2; exit 1; }

echo "CPU    ${cpu}% average (budget ${MAX_CPU}%)"
echo "Memory ${mem} MB footprint, ${peak} MB peak (budget ${MAX_MB} MB)"
awk -v c="$cpu" -v m="$peak" -v mc="$MAX_CPU" -v mm="$MAX_MB" 'BEGIN { exit !(c <= mc && m <= mm) }' \
  || { echo "resource check: over budget" >&2; exit 1; }
echo "resource check: within budget"
