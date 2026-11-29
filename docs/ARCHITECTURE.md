# Architecture

## Processes

**PhoSignal.app** is a menu-bar UI. It edits profiles, exposes diagnostics, requests Accessibility permission when asked, and supervises the bundled ChatGPT status watcher. It renders the daemon's published state as the menu-bar icon, the session list and the optional screen-edge glow. It does not run its own state machine.

**phosignal daemon** owns the state machine and hardware output. It reads the session records, acknowledgement time, lid/display state and profile store, decides one output *visual* per tick, drives the keyboard and MagSafe channels and publishes `effective.json`.

**phosignal-hook.py** receives Codex/Claude lifecycle JSON on stdin and writes one JSON record per session.

**chatgpt-status-watch** reads ChatGPT's Accessibility status tree and writes the same kind of record (`active/chatgpt-ui`). It is launched as a child of the app so the user grants Accessibility to the app rather than to an unrelated global service, and it exits if the app goes away.

**magsafe-led** is the only privileged component. It writes only AppleSMC `ACLC`.

## State

Default state directory:

`~/Library/Application Support/PhoSignal/`

Important entries:

- `profiles.json` — atomic profile store (version 3: profiles, attention settings, global outputs);
- `mode` — selected profile id;
- `active/<id>` — one JSON record per session, written atomically (temp file + rename; names starting with `.` are temporaries). 0-byte files from older integrations count as working;
- `ack` — acknowledgement time;
- `effective.json` — published by the daemon (atomically, on change and every 2 s as a heartbeat);
- `pulse` / `done` — explicit one-shot flashes (previews, diagnostics, third-party tools);
- `off`, `keyboard-off`, `magsafe-off` — output flags;
- `lid-override` — test-only lid override with an expiry;
- `daemon.log`, `ui.log`, `chatgpt-watch.log` — rotated diagnostics.

Environment variable `PHOSIGNAL_STATE_DIR` overrides the state root for tests and advanced setups.

## Session states

| Event | State |
| --- | --- |
| UserPromptSubmit, Pre/PostToolUse, compaction, subagent events | working |
| PermissionRequest; Notification `permission_prompt` / `elicitation_dialog`; PreToolUse of `AskUserQuestion` / `ExitPlanMode`; ChatGPT "needs input" | approval |
| Stop; ChatGPT busy → idle | done |
| Interrupt; Notification `idle_prompt` while still working (a turn the user interrupted) | idle |
| SessionEnd | record removed |

The daemon adds what hooks cannot know:

- a record whose agent process has exited (pid and start time recorded by the hook) is removed;
- working with no event for 15 minutes becomes idle (or is removed when no process is known);
- approval and done entered at or before `ack` are acknowledged; done also expires after the profile's timeout;
- idle, acknowledged and expired records are dropped after six hours without events.

Overall state: approval (any unacknowledged) > done (any unacknowledged, unexpired) > working > idle.

## Output

Attention profiles render approval and done as repeating flash groups (keyboard, MagSafe, glow), and working as silent / subtle / full. Other profiles keep the v1 behaviour: approval counts as activity, and entering approval or finishing the last working session triggers a one-shot flash. One-shot flashes overlay only the channels they use and never block the loop.

Keyboard visibility is `!AppleClamshellState && built-in display active`. While it is hidden the keyboard is returned to macOS (`outputs.keyboardWhenHidden = release`), and the screen glow is active when `outputs.screen` is `auto`.

## Persistence

`SignalProfiles.swift` is shared verbatim by app and daemon. It performs validation, revisioning and atomic JSON writes.

## Hardware safety

Keyboard acquisition snapshots what the keyboard shows at that moment (level and auto-brightness) and restores exactly that on release. An idle-dimmed or lid-closed zero is not a level: then the last level learned while the keyboard was visibly lit is used. A zero read with the lid open and no dimming means the user turned the light off, and 0 is restored. If the read-back leaves the commanded breathing curve for several ticks, the user is pressing the brightness keys and the new level becomes the restore target. The snapshot is also written to `orig` for crash recovery.

MagSafe patterns are sequences of named, fixed ACLC states. The hardware does not expose continuous LED brightness; breathe effects are timing/duty-cycle effects.

## Timing

The daemon ticks every 50 ms while anything is shown and every 250 ms otherwise. Its LaunchAgent uses `ProcessType = Interactive`: as a Background (or Standard) agent, macOS coalesced the 50 ms sleep to roughly 180–250 ms, which aliased the flash patterns.

## Build and update safety

The daemon is executed directly by launchd. Install/update must `bootout` before replacing the executable and `bootstrap` afterwards because launchd may cache code-signing responsibility metadata for managed executables.

The build directory uses `phosignal-cli` for the CLI/daemon artifact and `PhoSignal` for the menu-bar executable. They must not differ only by case: the default macOS filesystem is case-insensitive and would otherwise allow one artifact to overwrite the other. The build script smoke-tests the CLI and rejects identical CLI/GUI artifacts.
