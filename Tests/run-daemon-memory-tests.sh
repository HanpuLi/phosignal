#!/bin/zsh
# Runs the real daemon against an isolated state directory with hardware disabled, keeps it in an
# animating state (50 ms tick) and checks that Foundation objects created per tick are released.
# Regression test for the 1.1.0 leak: the main loop never drained an autorelease pool, so every
# effective.json publish and session read stayed alive (about 10 GB after 3-4 days).
# Never touches the keyboard or MagSafe.
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
WORK="$(mktemp -d /tmp/phosignal-memory-tests.XXXXXX)"
STATE="$WORK/state"
BIN="$WORK/phosignal"
HOOK="$ROOT/Integrations/phosignal-hook.py"
DAEMON_PID=""
cleanup() {
  [[ -n "$DAEMON_PID" ]] && kill "$DAEMON_PID" 2>/dev/null || true
  rm -rf "$WORK"
}
trap cleanup EXIT
mkdir -p "$STATE/active"
export PHOSIGNAL_STATE_DIR="$STATE" PHOSIGNAL_DISABLE_HARDWARE=1 PHOSIGNAL_LOG_MAX_BYTES=4000

if ! command -v heap >/dev/null 2>&1; then
  echo "FAIL: /usr/bin/heap is not available; this test cannot measure anything without it" >&2
  exit 1
fi

cat "$ROOT/Sources/SignalProfiles.swift" "$ROOT/Sources/phosignald.swift" > "$WORK/main.swift"
xcrun swiftc -O "$WORK/main.swift" -o "$BIN"

fail() {
  echo "FAIL: $*" >&2
  echo "--- effective.json" >&2; cat "$STATE/effective.json" >&2 2>/dev/null || true
  echo "--- daemon.log" >&2; cat "$STATE/daemon.log" >&2 2>/dev/null || true
  exit 1
}

# live <class>: number of live heap objects of that class in the daemon
live() {
  local out
  out="$(heap "$DAEMON_PID" 2>/dev/null)" || fail "heap could not read the daemon (pid $DAEMON_PID)"
  print -r -- "$out" | awk -v c="$1" '$4 == c && $5 == "ObjC" { print $1; found = 1; exit } END { if (!found) print 0 }'
}

"$BIN" profiles init >/dev/null
"$BIN" mode attention >/dev/null
"$BIN" daemon 2>>"$STATE/daemon.log" &
DAEMON_PID=$!

# An approval keeps the visual active (repeating flash groups), so the loop runs at its 50 ms tick
# and publishes effective.json on every tick.
printf '%s' '{"hook_event_name":"UserPromptSubmit","session_id":"m1","cwd":"/x/mem","prompt":"p"}' \
  | /usr/bin/python3 -B "$HOOK" --source claude
printf '%s' '{"hook_event_name":"PermissionRequest","session_id":"m1"}' \
  | /usr/bin/python3 -B "$HOOK" --source claude
for _ in $(seq 1 50); do
  grep -q '"kind":"approval"' "$STATE/effective.json" 2>/dev/null && break
  sleep 0.1
done
grep -q '"kind":"approval"' "$STATE/effective.json" 2>/dev/null || fail "daemon never reached approval"

sleep 2
writers_a="$(live _NSJSONWriter)"; readers_a="$(live _NSJSONReader)"; dicts_a="$(live NSDictionary)"
SECONDS_RUN=20
sleep $SECONDS_RUN
kill -0 "$DAEMON_PID" 2>/dev/null || fail "daemon exited during the run"
writers_b="$(live _NSJSONWriter)"; readers_b="$(live _NSJSONReader)"; dicts_b="$(live NSDictionary)"

grow_w=$(( writers_b - writers_a )); grow_r=$(( readers_b - readers_a )); grow_d=$(( dicts_b - dicts_a ))
echo "over ${SECONDS_RUN}s at the 50 ms tick: _NSJSONWriter +$grow_w, _NSJSONReader +$grow_r, NSDictionary +$grow_d"
# Without a drained pool every tick leaves one writer behind (about 400 here). A handful of
# objects may legitimately be alive at the moment heap samples the process.
(( grow_w <= 20 )) || fail "_NSJSONWriter grew by $grow_w: per-tick objects are not released"
(( grow_r <= 20 )) || fail "_NSJSONReader grew by $grow_r: per-scan objects are not released"
(( grow_d <= 40 )) || fail "NSDictionary grew by $grow_d: per-tick objects are not released"

echo "daemon memory tests passed"
