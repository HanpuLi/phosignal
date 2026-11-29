#!/bin/zsh
# Runs the real daemon against an isolated state directory with hardware disabled and checks the
# published effective.json for each lifecycle transition. Never touches the keyboard or MagSafe.
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
WORK="$(mktemp -d /tmp/phosignal-daemon-tests.XXXXXX)"
STATE="$WORK/state"
BIN="$WORK/phosignal"
HOOK="$ROOT/Integrations/phosignal-hook.py"
DAEMON_PID=""
cleanup() {
  [[ -n "$DAEMON_PID" ]] && kill "$DAEMON_PID" 2>/dev/null || true
  [[ -n "${SLEEPER:-}" ]] && kill "$SLEEPER" 2>/dev/null || true
  rm -rf "$WORK"
}
trap cleanup EXIT
mkdir -p "$STATE/active"
export PHOSIGNAL_STATE_DIR="$STATE" PHOSIGNAL_DISABLE_HARDWARE=1 PHOSIGNAL_WORKING_STALE_SEC=4 PHOSIGNAL_LOG_MAX_BYTES=800

cat "$ROOT/Sources/SignalProfiles.swift" "$ROOT/Sources/phosignald.swift" > "$WORK/main.swift"
xcrun swiftc -Onone "$WORK/main.swift" -o "$BIN"

fail() {
  echo "FAIL: $*" >&2
  echo "--- effective.json" >&2; cat "$STATE/effective.json" >&2 2>/dev/null || true
  echo "--- daemon.log" >&2; cat "$STATE/daemon.log" >&2 2>/dev/null || true
  exit 1
}
emit() {
  # Run the hook from a long-lived parent so the recorded agent pid stays alive.
  printf "%s" "$2" | /usr/bin/python3 -B "$HOOK" --source "$1"
}
# eff <python expression over d> — evaluated against effective.json
eff() {
  /usr/bin/python3 - "$STATE/effective.json" "$1" <<'PY'
import json, sys
d = json.load(open(sys.argv[1]))
print(eval(sys.argv[2]))
PY
}
# wait_for <expression> <expected> [seconds]
# The daemon log rotates at PHOSIGNAL_LOG_MAX_BYTES (tiny here), so a line may
# already have moved to daemon.log.1 when it is checked.
logq() { cat "$STATE/daemon.log.1" "$STATE/daemon.log" 2>/dev/null | grep -q "$1"; }

wait_for() {
  local expr="$1" want="$2" limit="${3:-4}" got=""
  for _ in $(seq 1 $(( limit * 10 ))); do
    got="$(eff "$expr" 2>/dev/null || true)"
    [[ "$got" == "$want" ]] && return 0
    sleep 0.1
  done
  fail "$expr: expected '$want', got '$got'"
}

"$BIN" profiles init >/dev/null
"$BIN" mode attention >/dev/null
"$BIN" daemon 2>>"$STATE/daemon.log" &
DAEMON_PID=$!
wait_for "d['state']" idle

# --- attention profile: silent while working, urgent approval, done until acknowledged
emit claude '{"hook_event_name":"UserPromptSubmit","session_id":"t1","cwd":"/x/alpha","prompt":"p"}'
wait_for "d['state']" working
wait_for "d['visual']['kind']" none
wait_for "d['sessions'][0]['project']" alpha

emit claude '{"hook_event_name":"PermissionRequest","session_id":"t1"}'
wait_for "d['state']" approval
wait_for "d['visual']['kind']" approval
wait_for "d['visual']['magsafe']" amber-fast
wait_for "d['visual']['color']" amber

emit claude '{"hook_event_name":"PostToolUse","session_id":"t1"}'
wait_for "d['state']" working
emit claude '{"hook_event_name":"Stop","session_id":"t1"}'
wait_for "d['state']" done
wait_for "d['visual']['kind']" done
wait_for "d['visual']['color']" green
wait_for "d['counts']['pending']" 1
sleep 1
wait_for "d['state']" done   # done persists

"$BIN" ack >/dev/null
wait_for "d['state']" idle
wait_for "d['visual']['kind']" none
wait_for "d['sessions'][0]['acked']" True

# A new prompt in that session starts over; its next Stop is pending again.
emit claude '{"hook_event_name":"UserPromptSubmit","session_id":"t1","prompt":"again"}'
wait_for "d['state']" working
emit claude '{"hook_event_name":"Stop","session_id":"t1"}'
wait_for "d['state']" done

# Approval outranks done; done in one session and working in another stays done.
emit codex '{"hook_event_name":"UserPromptSubmit","session_id":"t2","cwd":"/x/beta","prompt":"p"}'
wait_for "d['state']" done
emit codex '{"hook_event_name":"PermissionRequest","session_id":"t2"}'
wait_for "d['state']" approval
"$BIN" ack >/dev/null
wait_for "d['state']" idle
emit codex '{"hook_event_name":"SessionEnd","session_id":"t2"}'
emit claude '{"hook_event_name":"SessionEnd","session_id":"t1"}'
wait_for "len(d['sessions'])" 0

# --- clamshell: keyboard hidden → on-screen output (auto) takes over; screen off disables it
emit claude '{"hook_event_name":"UserPromptSubmit","session_id":"t3","prompt":"p"}'
emit claude '{"hook_event_name":"Stop","session_id":"t3"}'
wait_for "d['state']" done
# Deterministic baseline: CI runners are VMs without a built-in display, so the
# IOKit-derived state would already report the keyboard as hidden.
"$BIN" lid open 60 >/dev/null
wait_for "d['lid']['source']" override
wait_for "d['lid']['closed']" False
wait_for "d['lid']['keyboardVisible']" True
wait_for "d['channels']['screen']['active']" False
"$BIN" lid closed 60 >/dev/null
wait_for "d['lid']['closed']" True
wait_for "d['lid']['keyboardVisible']" False
wait_for "d['lid']['source']" override
wait_for "d['channels']['screen']['active']" True
wait_for "d['channels']['keyboard']['reason']" "hidden: lid closed"
/usr/bin/python3 - "$STATE/profiles.json" <<'PY'
import json, sys
p = sys.argv[1]; d = json.load(open(p)); d["outputs"]["screen"] = "off"; d["revision"] += 1
json.dump(d, open(p, "w"))
PY
wait_for "d['channels']['screen']['active']" False
/usr/bin/python3 - "$STATE/profiles.json" <<'PY'
import json, sys
p = sys.argv[1]; d = json.load(open(p)); d["outputs"]["screen"] = "always"; d["revision"] += 1
json.dump(d, open(p, "w"))
PY
"$BIN" lid open 60 >/dev/null
wait_for "d['lid']['closed']" False
wait_for "d['channels']['screen']['active']" True
"$BIN" lid auto >/dev/null
wait_for "d['lid']['source']" iokit
"$BIN" ack >/dev/null
wait_for "d['state']" idle
wait_for "d['channels']['screen']['active']" False   # nothing to show
emit claude '{"hook_event_name":"SessionEnd","session_id":"t3"}'

# --- done timeout
/usr/bin/python3 - "$STATE/profiles.json" <<'PY'
import json, sys
p = sys.argv[1]; d = json.load(open(p))
d["builtIns"]["attention"]["attention"]["doneTimeoutMinutes"] = 0.03   # ~2 s
d["revision"] += 1
json.dump(d, open(p, "w"))
PY
emit claude '{"hook_event_name":"UserPromptSubmit","session_id":"t4","prompt":"p"}'
emit claude '{"hook_event_name":"Stop","session_id":"t4"}'
wait_for "d['state']" done
wait_for "d['state']" idle 5
wait_for "d['sessions'][0]['expired']" True
emit claude '{"hook_event_name":"SessionEnd","session_id":"t4"}'
wait_for "len(d['sessions'])" 0

# --- stale and dead sessions
/bin/sleep 600 &
SLEEPER=$!
cat > "$STATE/active/claude-live" <<JSON
{"v":1,"source":"claude","session_id":"live","project":"p","state":"working","since":1,"updated":1,"event":"PostToolUse","pid":$SLEEPER,"pid_start":0}
JSON
/bin/sh -c 'exit 0' & DEAD=$!; wait $DEAD 2>/dev/null || true
cat > "$STATE/active/claude-dead" <<JSON
{"v":1,"source":"claude","session_id":"dead","project":"p","state":"approval","since":1,"updated":1,"event":"PermissionRequest","pid":$DEAD,"pid_start":0}
JSON
: > "$STATE/active/legacy-marker"
wait_for "sorted(s['id'] for s in d['sessions'])" "['claude-live', 'legacy-marker']"
wait_for "{s['id']: s['state'] for s in d['sessions']}['legacy-marker']" working
logq "removed session claude-dead: agent process $DEAD exited" || fail "dead agent session removed"
touch -t 202001010000 "$STATE/active/claude-live" "$STATE/active/legacy-marker"
wait_for "[(s['id'], s['state'], s['stale']) for s in d['sessions']]" "[('claude-live', 'idle', True)]"
logq "removed session legacy-marker: no activity" || fail "stale legacy marker removed"
kill "$SLEEPER"; wait "$SLEEPER" 2>/dev/null || true; SLEEPER=""
wait_for "len(d['sessions'])" 0

# --- legacy profile: approval counts as activity and flashes once; done flashes once
"$BIN" mode smart >/dev/null
wait_for "d['mode']" smart
emit claude '{"hook_event_name":"UserPromptSubmit","session_id":"t5","prompt":"p"}'
wait_for "d['visual']['kind']" working
emit claude '{"hook_event_name":"PermissionRequest","session_id":"t5"}'
for _ in $(seq 1 30); do logq "approval flash" && break; sleep 0.1; done
logq "approval flash" || fail "legacy approval one-shot"
wait_for "d['visual']['kind']" working
emit claude '{"hook_event_name":"Stop","session_id":"t5"}'
for _ in $(seq 1 30); do logq "done flash" && break; sleep 0.1; done
logq "done flash" || fail "legacy done one-shot"
wait_for "d['visual']['kind']" none
wait_for "d['state']" done     # the menu bar still shows done until acknowledged
emit claude '{"hook_event_name":"SessionEnd","session_id":"t5"}'

# --- master off, log rotation, clean exit
"$BIN" off >/dev/null
wait_for "d['state']" paused
"$BIN" on >/dev/null
wait_for "d['state']" idle
[[ -f "$STATE/daemon.log.1" ]] || fail "daemon.log rotated at PHOSIGNAL_LOG_MAX_BYTES"
kill -TERM "$DAEMON_PID"
wait "$DAEMON_PID" || fail "daemon exit status"
DAEMON_PID=""
wait_for "d['state']" paused 1
logq "outputs returned to system; exiting" || fail "clean exit logged"
[[ -z "$(find "$STATE/active" -type f)" ]] || fail "no sessions left"

echo "PASS daemon state machine / effective.json"
