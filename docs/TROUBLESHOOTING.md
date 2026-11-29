# Troubleshooting

Run:

```sh
"$HOME/Library/Application Support/PhoSignal/bin/phosignal" doctor
```

## Keyboard does not respond

Open the MacBook lid and confirm the built-in keyboard has a backlight. CoreBrightness is private and can change between macOS releases. MagSafe can continue independently if keyboard control is unavailable.

## MagSafe does not respond

Run `doctor`. The helper must exist, be root-owned, and the restricted sudoers entry must validate. The daemon intentionally cannot issue arbitrary SMC writes.

## ChatGPT is not detected

Open PhoSignal and press **Accessibility…**. Grant the current app in System Settings → Privacy & Security → Accessibility, then restart PhoSignal. `phosignal doctor` reports whether the last app launch had the grant. If a source rebuild replaced an ad-hoc-signed app that was previously allowed, use `tccutil reset Accessibility io.github.hanpuli.phosignal`, request Accessibility again, and enable the newly listed PhoSignal.app. To stop this happening on every rebuild, install with `PHOSIGNAL_SIGN_IDENTITY` (see the README). Do not automate passwords or Touch ID prompts.

## The keyboard does nothing with the lid closed

That is intended: a closed lid hides the keyboard, so PhoSignal returns it to macOS and, with the on-screen output on **Auto**, shows the edge glow instead. Set *Keyboard while hidden* to *Keep driving it* to change this.

## The glow does not appear

Check the popover's visibility line and `phosignal status`. With **Auto** the glow only appears while the keyboard is hidden and something needs showing (approval, done, or working in a non-silent profile). Use *Test glow* in Profile Settings → Screen & visibility, or `phosignal lid closed 60` to simulate a closed lid. `phosignal ui snapshot` writes what the app is rendering to `debug/`.

## A light stays on

`phosignal sessions` shows each session and why it counts. Open the popover (or `phosignal ack`) to acknowledge approval/done. Sessions whose agent process has exited are removed automatically; a working session with no events for 15 minutes stops counting.

## Signing prompt during build

With `PHOSIGNAL_SIGN_IDENTITY` set, the first `codesign` can show a keychain dialog asking to use the identity's private key. Choose **Always Allow** (it needs your login keychain password) or the build waits.

## Codex / Claude Code is not detected

Re-run `./scripts/install.sh`. The hook merger preserves existing hooks. Codex may ask you to trust a newly installed hook depending on your Codex version/security settings.

## After an update the daemon will not start

Use the installer instead of replacing the daemon binary manually. The installer performs launchd `bootout → replace → bootstrap` to avoid managed code-signing cache failures.
