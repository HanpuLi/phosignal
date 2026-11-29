#!/bin/zsh
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
STATE="$(mktemp -d /tmp/phosignal-profile-tests.XXXXXX)"
MAIN="$STATE/main.swift"
BIN="$STATE/profile-tests"
trap 'rm -rf "$STATE"' EXIT

cat "$ROOT/Sources/SignalProfiles.swift" > "$MAIN"
cat >> "$MAIN" <<'SWIFT'

func require(_ condition: @autoclosure () -> Bool, _ message: String) {
    if !condition() {
        FileHandle.standardError.write(Data(("FAIL: " + message + "\n").utf8))
        exit(1)
    }
}

var store = SignalProfiles.load()
require(store.version == 3, "default store version")
require(store.builtIns["attention"]?.attention.enabled == true, "attention built-in enables attention mode")
require(store.builtIns["attention"]?.attention.working == "silent", "attention built-in is silent while working")
require(store.builtIns["smart"]?.attention.enabled == false, "legacy built-ins keep one-shot behaviour")
require(store.outputs == SignalOutputSettings.defaults, "default output settings")
require(store.outputs.screen == "auto" && store.outputs.keyboardWhenHidden == "release", "auto screen, release hidden keyboard")
require(Set(store.builtIns.keys) == Set(signalBuiltInModeIDs), "all built-in modes exist")
require(store.customPresets[store.activeCustomPreset] != nil, "active custom preset exists")
require(!SignalProfiles.isCustomized("smart", store: store), "smart starts at factory default")

var smart = store.builtIns["smart"]!
smart.keyboardLo = 0.33
smart.keyboardHi = 0.33
smart.keyboardPattern = "steady"
smart.chatgptStyle = "traffic"
store.builtIns["smart"] = smart

let customName = SignalProfiles.uniquePresetName("Night", store: store)
store.customPresets[customName] = SignalProfiles.custom
store.activeCustomPreset = customName
let saved = try SignalProfiles.save(store)
require(saved.revision == 1, "first save revision")
require(SignalProfiles.isCustomized("smart", store: saved), "built-in override is detected")

let reloaded = SignalProfiles.load()
let smartReloaded = SignalProfiles.profile(for: "smart", store: reloaded)
require(abs(smartReloaded.keyboardLo - 0.33) < 0.0001, "keyboard low persisted")
require(abs(smartReloaded.keyboardHi - 0.33) < 0.0001, "keyboard high persisted")
require(smartReloaded.keyboardPattern == "steady", "keyboard pattern persisted")
require(smartReloaded.chatgptStyle == "traffic", "source-specific style persisted")
require(reloaded.activeCustomPreset == customName, "active custom preset persisted")

var invalid = smartReloaded
invalid.keyboardLo = 0.91
invalid.keyboardHi = 0.12
invalid.keyboardPeriod = 99
invalid.keyboardPattern = "nonsense"
invalid.fullStyle = "bad-style"
invalid.concurrentStyle = "bad-style"
store = reloaded
store.builtIns["smart"] = invalid
let sanitized = try SignalProfiles.save(store)
let fixed = SignalProfiles.profile(for: "smart", store: sanitized)
require(abs(fixed.keyboardLo - 0.91) < 0.0001, "low clamp preserved")
require(abs(fixed.keyboardHi - 0.91) < 0.0001, "high never falls below low")
require(abs(fixed.keyboardPeriod - 12) < 0.0001, "period clamped")
require(fixed.keyboardPattern == SignalProfiles.smart.keyboardPattern, "invalid pattern falls back")
require(fixed.fullStyle == SignalProfiles.smart.fullStyle, "invalid base style falls back")
require(fixed.concurrentStyle == SignalProfiles.smart.concurrentStyle, "invalid source style falls back")

// Output settings are clamped and persisted.
var withOutputs = SignalProfiles.load()
withOutputs.outputs.screen = "always"
withOutputs.outputs.screenEdge = "bottom"
withOutputs.outputs.screenThickness = 400
withOutputs.outputs.screenIntensity = -1
withOutputs.outputs.screenDisplays = "nonsense"
let savedOutputs = try SignalProfiles.save(withOutputs).outputs
require(savedOutputs.screen == "always" && savedOutputs.screenEdge == "bottom", "outputs persisted")
require(savedOutputs.screenThickness == 48 && savedOutputs.screenIntensity == 0.1, "outputs clamped")
require(savedOutputs.screenDisplays == "main", "invalid display choice falls back")
require(SignalProfiles.load().outputs == savedOutputs, "outputs reload")

// Attention settings are clamped.
var att = SignalProfiles.load()
var attProfile = att.builtIns["attention"]!
attProfile.attention.working = "loud"
attProfile.attention.donePause = 99
attProfile.attention.doneTimeoutMinutes = -5
att.builtIns["attention"] = attProfile
let attSaved = SignalProfiles.profile(for: "attention", store: try SignalProfiles.save(att))
require(attSaved.attention.working == "silent", "invalid working output falls back")
require(attSaved.attention.donePause == 30, "done pause clamped")
require(attSaved.attention.doneTimeoutMinutes == 0, "negative timeout clamps to until-acknowledged")

print("PASS profile-store revision=\(sanitized.revision) state=\(signalStateDir)")
SWIFT

PHOSIGNAL_STATE_DIR="$STATE/state" xcrun swiftc -O "$MAIN" -o "$BIN"
PHOSIGNAL_STATE_DIR="$STATE/state" "$BIN"

# Migration: a v1.0 (version 2) store has no attention blocks, no attention built-in and no outputs.
# Loading it must keep every customisation and fill only what is missing.
mkdir -p "$STATE/v2"
cat > "$STATE/v2/profiles.json" <<'JSON'
{
  "activeCustomPreset" : "Night",
  "builtIns" : {
    "smart" : {
      "approval" : { "flashes" : 4, "keyboard" : true, "magsafe" : true, "off" : 0.15, "on" : 0.15, "style" : "amber-fast" },
      "chatgptStyle" : "inherit", "claudeStyle" : "inherit", "codexStyle" : "inherit", "concurrentStyle" : "inherit",
      "done" : { "flashes" : 12, "keyboard" : true, "magsafe" : true, "off" : 0.27, "on" : 0.29, "style" : "traffic" },
      "fullStyle" : "green-blink", "keyboardHi" : 1, "keyboardLo" : 0, "keyboardPattern" : "breathe",
      "keyboardPeriod" : 3.2, "otherAgentStyle" : "inherit", "otherStyle" : "amber-slow"
    }
  },
  "customPresets" : {
    "Night" : {
      "approval" : { "flashes" : 2, "keyboard" : false, "magsafe" : true, "off" : 0.2, "on" : 0.2, "style" : "amber-fast" },
      "chatgptStyle" : "green-breathe", "claudeStyle" : "inherit", "codexStyle" : "amber-breathe", "concurrentStyle" : "traffic",
      "done" : { "flashes" : 1, "keyboard" : true, "magsafe" : false, "off" : 0.2, "on" : 0.2, "style" : "green-blink" },
      "fullStyle" : "solid-green", "keyboardHi" : 0.4, "keyboardLo" : 0.1, "keyboardPattern" : "pulse",
      "keyboardPeriod" : 6, "otherAgentStyle" : "inherit", "otherStyle" : "solid-amber"
    }
  },
  "revision" : 31,
  "version" : 2
}
JSON
cat "$ROOT/Sources/SignalProfiles.swift" > "$STATE/migrate.swift"
cat >> "$STATE/migrate.swift" <<'SWIFT'
func require(_ condition: @autoclosure () -> Bool, _ message: String) {
    if !condition() { FileHandle.standardError.write(Data(("FAIL: " + message + "\n").utf8)); exit(1) }
}
let s = SignalProfiles.load()
require(s.revision == 31, "revision preserved")
require(s.version == 3, "migrated to version 3 in memory")
let smart = SignalProfiles.profile(for: "smart", store: s)
require(smart.keyboardLo == 0 && smart.keyboardHi == 1, "customised smart keyboard range kept")
require(smart.done.flashes == 12 && smart.done.style == "traffic", "customised smart done kept")
require(smart.attention == SignalAttentionConfig.legacy, "v2 profiles default to legacy one-shot behaviour")
require(!SignalProfiles.isCustomized("focus", store: s), "missing built-ins come from factory")
require(SignalProfiles.profile(for: "attention", store: s).attention.enabled, "attention built-in added")
require(s.activeCustomPreset == "Night", "custom preset selection kept")
let night = SignalProfiles.profile(for: "custom", store: s)
require(night.keyboardPattern == "pulse" && night.approval.keyboard == false, "custom preset kept")
require(s.outputs == SignalOutputSettings.defaults, "missing outputs get defaults")
let saved = try SignalProfiles.save(s)
require(saved.revision == 32 && saved.version == 3, "first save after migration")
let text = try String(contentsOfFile: signalProfileStoreFile, encoding: .utf8)
require(text.contains("\"attention\"") && text.contains("\"outputs\""), "v3 fields written")
require(SignalProfiles.profile(for: "smart").done.flashes == 12, "customisation survives the migrating save")
print("PASS profile-store v2 → v3 migration")
SWIFT
xcrun swiftc -O "$STATE/migrate.swift" -o "$STATE/migrate"
PHOSIGNAL_STATE_DIR="$STATE/v2" "$STATE/migrate"
