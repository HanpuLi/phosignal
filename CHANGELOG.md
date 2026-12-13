# Changelog

## 1.1.1 — 2026-12-13

### Fixed
- **The daemon leaked memory continuously, roughly 3 GB a day.** Its main loop runs on the main thread without a run loop, so the autorelease pool was never drained: every `effective.json` publish (a JSON encode on each 50–250 ms tick), every session-file read and every battery check stayed alive. On a MacBook Pro the daemon reached a 10 GB footprint after three and a half days and pushed the machine deep into swap. Each loop pass now runs in its own autorelease pool, and the MagSafe helper queue drains after every run. Live heap objects now stay flat (about 480 KB in a 4-minute soak at the 50 ms tick).
- Restart the daemon (or reinstall) to release memory held by a running 1.1.0 daemon.

### Added
- `Tests/run-daemon-memory-tests.sh`: runs the real daemon with hardware disabled at its 50 ms tick and fails if JSON writer, reader or dictionary objects accumulate (1.1.0 left one writer behind per tick, about 380 in 20 seconds). Runs in CI and before tagged releases.

## 1.1.0 — 2026-11-29

### Added
- **Attention profile and per-profile attention mode.** Working can be silent, subtle or full; approval is a distinct, repeating urgent pattern; done repeats until you acknowledge it (open the menu-bar popover, click the icon, "Acknowledge all", `phosignal ack`), send a new prompt in that session, or a configurable timeout passes.
- **Per-session state.** Hooks write a small JSON record per session (source, session id, project folder name, state, timestamps, agent pid). States: working, approval (Claude `PermissionRequest` / `permission_prompt` / `elicitation_dialog` / `AskUserQuestion` / `ExitPlanMode`; Codex `PermissionRequest`; ChatGPT "needs input"), done (Stop; ChatGPT busy → idle), idle (Interrupt; `idle_prompt` after an interrupted turn).
- **Popover session list** with source, project, state and age, plus "Acknowledge all".
- **Visible in clamshell / on external displays.** The daemon detects the lid (`AppleClamshellState`) and whether the built-in display is active, and publishes `effective.json`. The menu-bar app renders it as a coloured, blinking menu-bar icon and an optional click-through screen-edge glow (edge, thickness, intensity, main/all screens; Auto shows it only while the keyboard is hidden).
- While the keyboard cannot be seen the daemon leaves it to macOS (configurable).
- Settings → "Screen & visibility" tab; attention settings on the Events tab.
- CLI: `sessions`, `ack`, `effective`, `lid <closed|open|auto> [seconds]` (debug override of lid detection), `ui snapshot` (renders the glow / icon / popover to `debug/` for diagnostics).
- `PHOSIGNAL_SIGN_IDENTITY` for stable local code signing so Accessibility survives rebuilds.
- Daemon state-machine test suite (runs with hardware disabled).

### Fixed
- Keyboard restore used a stale remembered level instead of what the keyboard showed when PhoSignal took it; idle-dimmed / lid-closed zero reads are no longer mistaken for the user's level, a user level of 0 is respected, and brightness-key changes made while PhoSignal animates become the new restore level.
- Sessions no longer count as working after Stop; sessions whose agent process exited are removed within a second; SessionEnd, Interrupt and interrupted turns are honoured; working sessions without events for 15 minutes stop signalling.
- Approval / done flashes no longer block the daemon loop (they were synchronous and could stall output for up to 36 s).
- The daemon LaunchAgent ran as a Background process, so macOS coalesced its 50 ms animation tick to ~250 ms and flashes aliased; it now runs as Interactive.
- MagSafe is returned to firmware synchronously on exit (the async write could be lost).
- `daemon.log` (2 MB+), `ui.log` and `chatgpt-watch.log` are rotated.
- Two ChatGPT watchers could run after an Accessibility re-request; an orphaned watcher now exits with its app, and the installer stops v1.0 watchers.
- The privacy test silently passed when `rg` was not installed.
- The installer replaces the hook atomically and no longer opens the app twice (which showed the popover).

### Changed
- Profile store version 3: adds `attention` per profile and global `outputs`; v2 stores migrate on load without losing customisations.
- Hooks no longer write one-shot `pulse` / `done` files; the daemon derives flashes from session transitions (the files are still accepted for previews and third-party tools).

## 1.0.0 — 2026-09-19

- First public release under the PhoSignal name.
- Editable built-in and custom profiles.
- Independent keyboard and MagSafe outputs.
- ChatGPT Desktop Accessibility watcher plus Codex/Claude lifecycle hooks.
- Restricted ACLC-only privileged helper.
- Atomic profile persistence, diagnostics and isolated tests.
