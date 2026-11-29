#!/usr/bin/env python3
"""Agent lifecycle hook -> PhoSignal state bus.

Each agent session gets one small JSON file in active/<source>-<hash>:
  {"v":1,"source":"claude","session_id":"...","project":"repo","state":"working",
   "since":..., "updated":..., "event":"PostToolUse","pid":123,"pid_start":...}
States: working | approval | done | idle. Prompt text is never stored.
The hook must stay fast, never block and always exit 0.
"""
from __future__ import annotations
import hashlib, json, os, sys, time

DEFAULT_STATE = os.path.join(os.path.expanduser("~"), "Library", "Application Support", "PhoSignal")
INTERNAL_PROMPT_MARKERS = (
    "generate 0 to 3 hyperpersonalized suggestions for what this user can do with codex in this local project",
)
WORKING_EVENTS = {"userpromptsubmit", "pretooluse", "posttooluse", "precompact", "postcompact",
                  "subagentstart", "subagentstop", "sessionstart"}
# Tools that block on the user answering rather than on the agent working.
INPUT_TOOLS = {"askuserquestion", "exitplanmode"}
SHELL_NAMES = {"sh", "bash", "zsh", "dash", "fish", "env", "python", "python3", "Python",
               "timeout", "nice", "uv", "node-shim"}
STATES = {"working", "approval", "done", "idle"}


def norm_event(value):
    return "".join(ch for ch in str(value or "").lower() if ch.isalnum())


def raw_session_id(payload):
    return str(payload.get("session_id") or payload.get("thread_id") or
               payload.get("agent_id") or payload.get("conversation_id") or
               f"ppid-{os.getppid()}")


def session_key(source, payload):
    sid = raw_session_id(payload)
    digest = hashlib.sha256(f"{source}:{sid}".encode("utf-8", "replace")).hexdigest()[:16]
    safe_source = "".join(ch if ch.isalnum() else "_" for ch in source)[:20] or "agent"
    return f"{safe_source}-{digest}"


def prompt_text(payload):
    p = payload.get("prompt", "")
    if isinstance(p, str):
        return p
    if isinstance(p, list):
        out = []
        for item in p:
            if isinstance(item, str):
                out.append(item)
            elif isinstance(item, dict):
                for k in ("text", "content", "input_text"):
                    if isinstance(item.get(k), str):
                        out.append(item[k])
        return "\n".join(out)
    return str(p or "")


def is_internal_background(payload):
    text = prompt_text(payload).lower()
    return any(marker in text for marker in INTERNAL_PROMPT_MARKERS)


def project_name(payload):
    cwd = payload.get("cwd") or payload.get("workspace") or payload.get("project_dir") or ""
    if not isinstance(cwd, str) or not cwd.strip():
        return ""
    name = os.path.basename(os.path.normpath(cwd.strip()))
    # A display label only: keep it short and printable.
    return "".join(ch for ch in name if ch.isprintable())[:64]


_libproc = None


def _proc_info(pid):
    """(ppid, comm, start_sec) for pid via libproc, or None. ~0.05 ms per call."""
    global _libproc
    try:
        import ctypes, struct
        if _libproc is None:
            _libproc = (ctypes.CDLL("/usr/lib/libproc.dylib"), ctypes.create_string_buffer(136))
        lib, buf = _libproc
        # PROC_PIDTBSDINFO = 3; sizeof(struct proc_bsdinfo) = 136
        if lib.proc_pidinfo(int(pid), 3, ctypes.c_uint64(0), buf, 136) < 136:
            return None
        raw = buf.raw
        ppid = struct.unpack_from("I", raw, 16)[0]
        comm = raw[48:64].split(b"\0", 1)[0].decode("utf-8", "replace")
        start = struct.unpack_from("Q", raw, 120)[0]
        return ppid, comm, start
    except Exception:
        return None


def agent_process():
    """The nearest ancestor that is not a shell: the agent CLI that owns this session."""
    pid = os.getppid()
    for _ in range(4):
        info = _proc_info(pid)
        if info is None:
            return pid, 0
        ppid, comm, start = info
        if comm not in SHELL_NAMES or ppid <= 1:
            return pid, start
        pid = ppid
    info = _proc_info(pid)
    return pid, (info[2] if info else 0)


def read_json(path):
    try:
        with open(path, "rb") as f:
            data = f.read(8192)
        obj = json.loads(data) if data.strip() else {}
        return obj if isinstance(obj, dict) else {}
    except (OSError, ValueError):
        return {}


def write_json_atomic(path, obj):
    directory = os.path.dirname(path)
    tmp = os.path.join(directory, f".{os.path.basename(path)}.{os.getpid()}.tmp")
    with open(tmp, "w") as f:
        json.dump(obj, f, separators=(",", ":"))
    os.replace(tmp, path)


def touch(path):
    os.makedirs(os.path.dirname(path), exist_ok=True)
    with open(path, "a"):
        pass
    os.utime(path, None)


def remove(path):
    try:
        os.unlink(path)
    except FileNotFoundError:
        pass


def cleanup_old(directory, max_age=86400.0):
    now = time.time()
    try:
        for name in os.listdir(directory):
            p = os.path.join(directory, name)
            try:
                if os.path.isfile(p) and now - os.stat(p).st_mtime > max_age:
                    os.unlink(p)
            except OSError:
                pass
    except OSError:
        pass


def next_state(event, payload, raw, current):
    """Map one lifecycle event to the session's new state; None = leave the file unchanged."""
    if event in WORKING_EVENTS:
        if event == "pretooluse" and norm_event(payload.get("tool_name")) in INPUT_TOOLS:
            return "approval"
        return "working"
    if event == "permissionrequest":
        return "approval"
    if event == "notification":
        kind = norm_event(payload.get("notification_type") or payload.get("notificationType"))
        message = str(payload.get("message") or "").lower()
        if not kind:
            # Older Claude Code builds send only a message.
            if "permission_prompt" in raw.lower() or "needs your permission" in message:
                kind = "permissionprompt"
            elif "waiting for your input" in message:
                kind = "idleprompt"
        if kind in {"permissionprompt", "elicitationdialog"}:
            return "approval"
        if kind == "idleprompt":
            # The agent is waiting at its prompt. A turn that ended without Stop was interrupted
            # by the user, so it is idle rather than "done"; done/approval/idle stay as they are.
            return "idle" if current == "working" else None
        return None
    if event == "stop":
        return "done"
    if event == "interrupt":
        return "idle"
    return None


def main():
    source = "codex"
    argv = sys.argv[1:]
    for i, arg in enumerate(argv):
        if arg == "--source" and i + 1 < len(argv):
            source = argv[i + 1]
        elif arg.startswith("--source="):
            source = arg.split("=", 1)[1]
    try:
        raw = sys.stdin.read()
        payload = json.loads(raw) if raw.strip() else {}
        if not isinstance(payload, dict):
            payload = {}
    except Exception:
        raw, payload = "", {}

    state_dir = os.path.expanduser(os.environ.get("PHOSIGNAL_STATE_DIR", DEFAULT_STATE))
    active_dir = os.path.join(state_dir, "active")
    ignored_dir = os.path.join(state_dir, "ignored")
    os.makedirs(active_dir, exist_ok=True)
    os.makedirs(ignored_dir, exist_ok=True)

    key = session_key(source, payload)
    active = os.path.join(active_dir, key)
    ignored = os.path.join(ignored_dir, key)
    event = norm_event(payload.get("hook_event_name") or payload.get("hookEventName") or payload.get("event"))

    if event == "userpromptsubmit" and is_internal_background(payload):
        cleanup_old(ignored_dir)
        remove(active)
        touch(ignored)
        return 0

    if os.path.exists(ignored):
        if event in {"stop", "interrupt", "sessionend"}:
            remove(active)
            remove(ignored)
        else:
            touch(ignored)
        return 0

    if event == "sessionend":
        remove(active)
        return 0

    current = read_json(active) if os.path.exists(active) else {}
    current_state = current.get("state") if current.get("state") in STATES else None
    new_state = next_state(event, payload, raw, current_state)
    if new_state is None:
        return 0

    now = round(time.time(), 3)
    since = current.get("since") if current_state == new_state else None
    if not isinstance(since, (int, float)):
        since = now
    record = {
        "v": 1,
        "source": source,
        "session_id": raw_session_id(payload)[:80],
        "project": project_name(payload) or str(current.get("project") or "")[:64],
        "state": new_state,
        "since": since,
        "updated": now,
        "event": str(payload.get("hook_event_name") or payload.get("hookEventName") or event)[:40],
    }
    # Recorded on every write: a resumed session can live in a new agent process.
    pid, start = agent_process()
    if pid > 1:
        record["pid"], record["pid_start"] = pid, start
    write_json_atomic(active, record)
    return 0


if __name__ == "__main__":
    try:
        main()
    except Exception:
        pass
    raise SystemExit(0)
