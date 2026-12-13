# PhoSignal

[![CI](https://github.com/HanpuLi/phosignal/actions/workflows/ci.yml/badge.svg)](https://github.com/HanpuLi/phosignal/actions/workflows/ci.yml)
[![CodeQL](https://github.com/HanpuLi/phosignal/actions/workflows/codeql.yml/badge.svg)](https://github.com/HanpuLi/phosignal/actions/workflows/codeql.yml)
[![License: MIT](https://img.shields.io/badge/License-MIT-blue.svg)](LICENSE)

Turn the MacBook itself into a local status light for AI agents.

**Maintainer:** [Hanpu Li / 李函璞](https://hanpuli.github.io/) · [portfolio / project index](https://hanpuli.github.io/#work)

PhoSignal maps ChatGPT Desktop, Codex and Claude Code activity to built-in hardware and to the screen:

- the MacBook keyboard backlight, with smooth continuous brightness curves;
- the MagSafe connector LED, with green / amber / off / firmware flash states;
- the menu-bar icon, which changes colour and blinks when an agent needs you;
- an optional thin, click-through glow along a screen edge, for when the lid is closed and the keyboard cannot be seen.

It is a native menu-bar app plus a small local daemon. There is no cloud service, account, telemetry or analytics.

> **Hardware / API note:** keyboard control uses Apple's private `CoreBrightness.KeyboardBrightnessClient` interface and MagSafe control uses the AppleSMC `ACLC` key. These are undocumented implementation details and can change in a macOS update. This project is intended for direct distribution / source builds, not the Mac App Store.

## What it does

- **Attention profile:** stays silent while agents work, uses a distinct urgent pattern when one needs approval or input, and keeps a "done" pattern lit until you acknowledge it (open the menu-bar popover, click the icon, or send a new prompt in that session) or a timeout passes. Useful when several sessions run at once and "working" is nearly always true.
- **Per-session list** in the popover: source, project folder, state (working / needs approval / done / idle) and age, with **Acknowledge all**.
- **Clamshell aware:** detects a closed lid (or an inactive built-in display), leaves the hidden keyboard to macOS and moves the signal to the screen: menu-bar icon plus an optional edge glow (Auto / Always / Off; edge, thickness, intensity, main or all screens).
- Seven editable profiles: Attention, Smart, Focus, Agent-aware, Sprint, Quiet and Custom. Attention mode can be switched on for any profile.
- Per-source MagSafe behaviour for ChatGPT, Codex, Claude Code, other agents and concurrent agents.
- Keyboard curves: smooth breathe, triangle, pulse and steady.
- Separate approval / completion feedback.
- Independent keyboard and MagSafe output toggles.
- Multiple custom presets with atomic persistence and hot reload.
- Source-aware previews that do not change the selected working profile.
- Built-in ChatGPT Desktop status watcher. The app requests Accessibility permission only when you press the permission button.
- Non-destructive Codex and Claude Code hook installation: existing hook entries are preserved.
- `doctor` diagnostics for keyboard, MagSafe helper, profiles and the daemon.

## Installation

Requirements:

- macOS 14 or later;
- a Mac with a supported built-in keyboard backlight and/or a MagSafe connector exposing `ACLC`;
- Xcode Command Line Tools when building from source;
- an administrator account for installing the narrowly scoped MagSafe helper.

Build and install:

```sh
./scripts/install.sh
```

The installer:

1. builds the app, daemon, hook and ACLC-only helper;
2. installs the app to `/Applications/PhoSignal.app`;
3. installs user binaries under `~/Library/Application Support/PhoSignal/bin/`;
4. installs one root-owned helper under `/Library/PrivilegedHelperTools/`;
5. installs a restricted `/etc/sudoers.d/phosignal` rule allowing only the helper's named LED commands;
6. installs the daemon and menu-bar LaunchAgents;
7. merges PhoSignal hooks into Codex and Claude Code JSON without deleting unrelated hooks;
8. verifies the daemon, helper and menu-bar process before reporting success.

After installation, open the menu-bar lightbulb. For ChatGPT Desktop, press **Accessibility…** once and grant the **current PhoSignal.app** in System Settings.

Source builds are ad-hoc signed by default. Rebuilding an ad-hoc app changes its code identity, so macOS forgets the Accessibility grant. To keep it across rebuilds, sign local builds with a code-signing identity from your keychain:

```sh
security find-identity -v -p codesigning          # pick one (name or SHA-1)
PHOSIGNAL_SIGN_IDENTITY="<identity>" ./scripts/install.sh
```

The first signed build may show a keychain prompt for `codesign`; choose **Always Allow**. After switching from ad-hoc to an identity, grant Accessibility once more; later rebuilds keep it.

Check the installation:

```sh
"$HOME/Library/Application Support/PhoSignal/bin/phosignal" doctor
```

## Releases

GitHub releases are source-only for now. CI validates an ad-hoc-signed build, but PhoSignal does not publish that build as a downloadable application because it is not Developer ID signed and notarised. Prebuilt app releases will only be added once that stable signing/notarisation path exists.

## Uninstall

```sh
./scripts/uninstall.sh
```

By default settings and logs are preserved. To remove them too:

```sh
./scripts/uninstall.sh --purge
```

Uninstall returns the MagSafe LED to firmware control, unloads LaunchAgents, removes only PhoSignal hook entries, removes the helper/sudoers rule, and leaves unrelated Codex/Claude hooks intact.

## Using it

- **Acknowledge:** opening the popover (clicking the icon) acknowledges every approval/done that is waiting; so does **Acknowledge all** or `phosignal ack`. A new prompt in a session clears its own done state.
- **Lid closed:** with the on-screen output on **Auto**, the glow appears only while the keyboard is hidden. Choose **Always** to see it with the lid open, or **Off** to rely on the menu-bar icon and MagSafe.
- `phosignal sessions` lists sessions; `phosignal status` shows lid/visibility and the effective state; `phosignal lid closed 60` simulates a closed lid for a minute (testing only).

## Architecture

```text
Codex hooks ───────┐   active/<session>.json   ┌──> CoreBrightness ──> keyboard light
Claude hooks ──────┼──> (working / approval /  ├──> ACLC helper ─────> MagSafe LED
ChatGPT AX watcher ┘     done / idle)          │
                              │                │
                              ▼                │
                       phosignal daemon ───────┘
                              │ effective.json (state, pattern, sessions, lid)
                              ▼
                       PhoSignal.app ──> menu-bar icon, screen-edge glow, session list
```

Profile schema and defaults live in `Sources/SignalProfiles.swift` and are shared by the app and daemon. See [Architecture](docs/ARCHITECTURE.md) for the state machine, persistence model and privilege boundary.

## Privacy

PhoSignal is local-only. It contains no networking code in the app, daemon or lifecycle hook. Hook payloads are used only to derive lifecycle state; prompts are not stored. Session records keep the source, session id, project folder name and state for the session list. The ChatGPT watcher inspects accessibility status labels, not conversation text. See [PRIVACY.md](PRIVACY.md).

## Security

The root helper can address **only** the `ACLC` key and exposes a fixed command set. The installer does not grant general passwordless sudo. See [SECURITY.md](SECURITY.md).

## Compatibility

Keyboard and MagSafe are independent channels. If `KeyboardBrightnessClient` is unavailable, the daemon can continue in MagSafe-only mode. If the `ACLC` helper is unavailable, keyboard signalling still works.

## Development

```sh
./Tests/run-profile-store-tests.sh
./Tests/run-hook-config-tests.sh
./Tests/run-hook-behaviour-tests.sh
./Tests/run-daemon-state-tests.sh
./Tests/run-daemon-memory-tests.sh
./scripts/build.sh
```

CI builds all native components on macOS and runs persistence, hook-merge, hook-state, daemon state-machine and daemon memory tests without touching real hardware (`PHOSIGNAL_DISABLE_HARDWARE=1`, isolated `PHOSIGNAL_STATE_DIR`).

## Project history and name

PhoSignal grew from a personal prototype called Agent Glow. The public project was renamed before release because another open-source AI-agent lighting project already uses `AgentGlow`. This repository is an independent implementation.

## License

MIT. See [LICENSE](LICENSE), [THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md), and [docs/PROVENANCE.md](docs/PROVENANCE.md).
