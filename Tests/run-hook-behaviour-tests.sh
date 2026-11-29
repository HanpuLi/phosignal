#!/bin/zsh
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
STATE="$(mktemp -d /tmp/phosignal-hook-behaviour.XXXXXX)"
trap 'rm -rf "$STATE"' EXIT
HOOK="$ROOT/Integrations/phosignal-hook.py"

emit() {
  local source="$1" json="$2"
  printf "%s" "$json" | PHOSIGNAL_STATE_DIR="$STATE" /usr/bin/python3 -B "$HOOK" --source "$source"
}
count() { find "$STATE/$1" -type f ! -name '.*' | wc -l | tr -d " "; }
# field <source> <session_id> <key>
field() {
  /usr/bin/python3 - "$STATE" "$1" "$2" "$3" <<'PY'
import hashlib, json, sys
state, source, sid, key = sys.argv[1:]
name = f"{source}-" + hashlib.sha256(f"{source}:{sid}".encode()).hexdigest()[:16]
try:
    print(json.load(open(f"{state}/active/{name}")).get(key, ""))
except FileNotFoundError:
    print("<missing>")
PY
}
fail() { echo "FAIL: $*" >&2; exit 1; }

SECRET_PROMPT="PRIVATE_PROMPT_SHOULD_NEVER_BE_STORED_8f234bc1"
emit codex "{\"hook_event_name\":\"UserPromptSubmit\",\"session_id\":\"s1\",\"cwd\":\"/Users/someone/Code/my-repo\",\"prompt\":\"$SECRET_PROMPT\"}"
[[ "$(count active)" == "1" ]] || fail "one active session"
if grep -rq "$SECRET_PROMPT" "$STATE"; then fail "prompt text stored"; fi
[[ "$(field codex s1 state)" == "working" ]] || fail "UserPromptSubmit → working"
[[ "$(field codex s1 project)" == "my-repo" ]] || fail "project is the cwd basename"
[[ "$(field codex s1 source)" == "codex" ]] || fail "source recorded"
[[ -n "$(field codex s1 pid)" ]] || fail "agent pid recorded"
since1="$(field codex s1 since)"

emit codex '{"hook_event_name":"PostToolUse","session_id":"s1"}'
[[ "$(field codex s1 since)" == "$since1" ]] || fail "same state keeps its since"
[[ "$(field codex s1 project)" == "my-repo" ]] || fail "project survives events without cwd"

emit codex '{"hook_event_name":"PermissionRequest","session_id":"s1"}'
[[ "$(field codex s1 state)" == "approval" ]] || fail "PermissionRequest → approval"
[[ ! -f "$STATE/pulse" ]] || fail "hooks no longer write one-shot pulse files"
emit codex '{"hook_event_name":"PostToolUse","session_id":"s1"}'
[[ "$(field codex s1 state)" == "working" ]] || fail "PostToolUse after approval → working"

# A second source; Stop marks only its own session done (the daemon decides what to flash).
emit claude '{"hook_event_name":"UserPromptSubmit","session_id":"s2","prompt":"hello","cwd":"/tmp/other"}'
[[ "$(count active)" == "2" ]] || fail "two sessions"
emit codex '{"hook_event_name":"Stop","session_id":"s1"}'
[[ "$(field codex s1 state)" == "done" ]] || fail "Stop → done"
[[ "$(field claude s2 state)" == "working" ]] || fail "other session unaffected"
[[ ! -f "$STATE/done" ]] || fail "hooks no longer write one-shot done files"

# Claude notifications: permission prompt → approval; idle prompt after an interrupted turn → idle.
emit claude '{"hook_event_name":"Notification","session_id":"s2","notification_type":"permission_prompt","message":"Claude needs your permission to use Bash"}'
[[ "$(field claude s2 state)" == "approval" ]] || fail "permission_prompt → approval"
emit claude '{"hook_event_name":"PreToolUse","session_id":"s2","tool_name":"Bash"}'
[[ "$(field claude s2 state)" == "working" ]] || fail "PreToolUse → working"
emit claude '{"hook_event_name":"Notification","session_id":"s2","notification_type":"idle_prompt"}'
[[ "$(field claude s2 state)" == "idle" ]] || fail "idle_prompt while working (interrupted turn) → idle"
emit claude '{"hook_event_name":"UserPromptSubmit","session_id":"s2","prompt":"again"}'
emit claude '{"hook_event_name":"Stop","session_id":"s2"}'
emit claude '{"hook_event_name":"Notification","session_id":"s2","notification_type":"idle_prompt"}'
[[ "$(field claude s2 state)" == "done" ]] || fail "idle_prompt keeps done"
emit claude '{"hook_event_name":"Notification","session_id":"s2","message":"Claude needs your permission to use Edit"}'
[[ "$(field claude s2 state)" == "approval" ]] || fail "legacy message-only permission notification → approval"
emit claude '{"hook_event_name":"PreToolUse","session_id":"s2","tool_name":"AskUserQuestion"}'
[[ "$(field claude s2 state)" == "approval" ]] || fail "AskUserQuestion waits for the user"
emit claude '{"hook_event_name":"Notification","session_id":"s2","notification_type":"auth_success"}'
[[ "$(field claude s2 state)" == "approval" ]] || fail "unrelated notifications leave the state alone"

# Interrupt / SessionEnd.
emit codex '{"hook_event_name":"Interrupt","session_id":"s1"}'
[[ "$(field codex s1 state)" == "idle" ]] || fail "Interrupt → idle"
emit codex '{"hook_event_name":"SessionEnd","session_id":"s1"}'
[[ "$(field codex s1 state)" == "<missing>" ]] || fail "SessionEnd removes the session"
emit claude '{"hook_event_name":"SessionEnd","session_id":"s2"}'
[[ "$(count active)" == "0" ]] || fail "all sessions ended"

# The known synthetic Codex suggestion prompt is quarantined, not treated as user activity.
emit codex "{\"hook_event_name\":\"UserPromptSubmit\",\"session_id\":\"synthetic\",\"prompt\":\"Generate 0 to 3 hyperpersonalized suggestions for what this user can do with Codex in this local project\"}"
[[ "$(count active)" == "0" ]] || fail "synthetic prompt not active"
[[ "$(count ignored)" == "1" ]] || fail "synthetic session ignored"
emit codex '{"hook_event_name":"PreToolUse","session_id":"synthetic"}'
[[ "$(count active)" == "0" ]] || fail "ignored session stays ignored"
emit codex '{"hook_event_name":"Stop","session_id":"synthetic"}'
[[ "$(count ignored)" == "0" ]] || fail "ignored marker cleared on Stop"
[[ "$(count active)" == "0" ]] || fail "synthetic Stop leaves no session"

# Robustness: garbage input, unknown events and an unwritable state dir all exit 0.
printf 'not json' | PHOSIGNAL_STATE_DIR="$STATE" /usr/bin/python3 -B "$HOOK" --source claude
printf '{"hook_event_name":"Bogus","session_id":"x"}' | PHOSIGNAL_STATE_DIR="$STATE" /usr/bin/python3 -B "$HOOK" --source claude
printf '{"hook_event_name":"Stop","session_id":"x"}' | PHOSIGNAL_STATE_DIR="/dev/null/nope" /usr/bin/python3 -B "$HOOK" --source claude
[[ "$(count active)" == "0" ]] || fail "unknown events create nothing"
[[ -z "$(find "$STATE/active" -name '.*')" ]] || fail "no temp files left behind"

# Speed: the hook runs for every Claude/Codex event.
start=$(/usr/bin/python3 -c 'import time;print(time.time())')
for i in 1 2 3 4 5; do emit claude '{"hook_event_name":"PostToolUse","session_id":"speed"}'; done
elapsed=$(/usr/bin/python3 -c "import time;print(int((time.time()-$start)*1000/5))")
(( elapsed < 250 )) || fail "hook too slow: ${elapsed}ms per event"

echo "PASS lifecycle hook states/privacy (${elapsed}ms per event)"
