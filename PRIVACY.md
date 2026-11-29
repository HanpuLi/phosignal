# Privacy

PhoSignal is designed to work entirely on the local Mac.

## What is observed

- Codex and Claude Code lifecycle hook events such as prompt submitted, tool use, permission request and stop.
- ChatGPT Desktop accessibility **status labels** used to distinguish working / waiting / idle.
- Local battery / charging state for profile selection.

## What is stored

- one small JSON record per agent session in `active/`: source (claude / codex / chatgpt), the agent's session id, the **project folder name** (the last path component of the hook's working directory, never the full path), the lifecycle state (working / approval / done / idle), timestamps, the hook event name and the agent process id used to detect sessions whose process has exited;
- the file name of each record is a hash of source + session id;
- `effective.json`: the daemon's published overall state and session list, read by the menu-bar app;
- `ack`: the time you last acknowledged approval/done sessions;
- profile and output settings, custom presets;
- daemon/UI diagnostic logs (rotated at about 1 MB / 512 KB).

## What is not stored

- conversation transcripts;
- prompt text;
- tool arguments or tool output;
- account tokens or credentials.

The hook briefly reads the current hook payload in memory to classify lifecycle state and to suppress one known synthetic background task. It does not write prompt contents, messages, tool names or tool input to disk. Session records are removed on SessionEnd, when the agent process exits, or after six hours without activity.

## Network

The shipped app, daemon and integrations contain no telemetry or analytics and require no remote service.

## Accessibility

ChatGPT Desktop detection requires macOS Accessibility permission. The bundled watcher uses the Accessibility API to inspect application status elements; it does not use screenshots or OCR, and it does not record conversation titles.

## On-screen output

The optional screen-edge glow is drawn by PhoSignal's own click-through windows. PhoSignal does not capture the screen and does not need Screen Recording permission.
