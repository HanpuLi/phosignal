import Foundation

// Shared profile schema for PhoSignal UI + daemon.
// This is the single source of truth for mode defaults, validation, migration and persistence.

let signalHome = NSHomeDirectory()
let signalStateDir = ProcessInfo.processInfo.environment["PHOSIGNAL_STATE_DIR"]
    ?? (signalHome + "/Library/Application Support/PhoSignal")
let signalProfileStoreFile = signalStateDir + "/profiles.json"
// Published by the daemon, read by the menu-bar app (on-screen output + session list).
let signalEffectiveStateFile = signalStateDir + "/effective.json"
// Acknowledgement timestamp: approval/done sessions that entered their state at or before it are acknowledged.
let signalAckFile = signalStateDir + "/ack"

let signalStoreVersion = 3
let signalBuiltInModeIDs = ["attention", "smart", "focus", "agent", "sprint", "quiet"]
let signalValidModes: Set<String> = Set(signalBuiltInModeIDs + ["custom"])
let signalKeyboardPatterns: Set<String> = ["breathe", "triangle", "pulse", "steady"]
let signalBaseMagStyles: Set<String> = [
    "adaptive", "green-blink", "traffic", "amber-slow", "amber-fast",
    "green-breathe", "amber-breathe", "solid-green", "solid-amber"
]
let signalSourceMagStyles: Set<String> = signalBaseMagStyles.union(["inherit"])
// How an attention profile renders sessions that are merely working.
let signalWorkingOutputs: Set<String> = ["silent", "subtle", "full"]
let signalScreenModes: Set<String> = ["auto", "always", "off"]
let signalScreenEdges: Set<String> = ["top", "bottom", "left", "right", "all"]
let signalScreenDisplays: Set<String> = ["main", "all"]
let signalHiddenKeyboardPolicies: Set<String> = ["release", "keep"]

struct SignalEventConfig: Codable, Equatable {
    var flashes: Int
    var on: Double
    var off: Double
    var keyboard: Bool
    var magsafe: Bool
    var style: String

    func sanitized(fallback: SignalEventConfig) -> SignalEventConfig {
        SignalEventConfig(
            flashes: min(max(flashes, 1), 12),
            on: min(max(on, 0.05), 1.5),
            off: min(max(off, 0.05), 1.5),
            keyboard: keyboard,
            magsafe: magsafe,
            style: signalBaseMagStyles.contains(style) ? style : fallback.style
        )
    }
}

// Attention behaviour: approval and done become persistent states instead of one-shot flashes.
// Approval repeats until the session continues; done repeats until acknowledged or timed out.
struct SignalAttentionConfig: Codable, Equatable {
    var enabled: Bool
    var working: String            // silent | subtle | full
    var approvalPause: Double      // seconds between repeated approval flash groups
    var donePause: Double          // seconds between repeated done flash groups
    var doneTimeoutMinutes: Double // 0 = until acknowledged

    // Profiles stored before v3 have no attention block; they keep the one-shot behaviour.
    static let legacy = SignalAttentionConfig(
        enabled: false, working: "full", approvalPause: 0.6, donePause: 2.2, doneTimeoutMinutes: 60
    )

    func sanitized(fallback: SignalAttentionConfig) -> SignalAttentionConfig {
        SignalAttentionConfig(
            enabled: enabled,
            working: signalWorkingOutputs.contains(working) ? working : fallback.working,
            approvalPause: approvalPause.isFinite ? min(max(approvalPause, 0.2), 10) : fallback.approvalPause,
            donePause: donePause.isFinite ? min(max(donePause, 0.2), 30) : fallback.donePause,
            doneTimeoutMinutes: doneTimeoutMinutes.isFinite ? min(max(doneTimeoutMinutes, 0), 24 * 60) : fallback.doneTimeoutMinutes
        )
    }
}

struct SignalProfileConfig: Equatable {
    var keyboardLo: Float
    var keyboardHi: Float
    var keyboardPeriod: Double
    var keyboardPattern: String

    var fullStyle: String
    var otherStyle: String

    // "inherit" means use fullStyle/otherStyle for the current battery state.
    var chatgptStyle: String
    var codexStyle: String
    var claudeStyle: String
    var otherAgentStyle: String
    var concurrentStyle: String

    var approval: SignalEventConfig
    var done: SignalEventConfig
    var attention: SignalAttentionConfig = .legacy

    func sanitized(fallback: SignalProfileConfig) -> SignalProfileConfig {
        let lo = min(max(keyboardLo.isFinite ? keyboardLo : fallback.keyboardLo, 0), 1)
        let hi = min(max(keyboardHi.isFinite ? keyboardHi : fallback.keyboardHi, lo), 1)
        func base(_ value: String, _ fallbackValue: String) -> String {
            signalBaseMagStyles.contains(value) ? value : fallbackValue
        }
        func source(_ value: String, _ fallbackValue: String) -> String {
            signalSourceMagStyles.contains(value) ? value : fallbackValue
        }
        return SignalProfileConfig(
            keyboardLo: lo,
            keyboardHi: hi,
            keyboardPeriod: keyboardPeriod.isFinite ? min(max(keyboardPeriod, 0.6), 12) : fallback.keyboardPeriod,
            keyboardPattern: signalKeyboardPatterns.contains(keyboardPattern) ? keyboardPattern : fallback.keyboardPattern,
            fullStyle: base(fullStyle, fallback.fullStyle),
            otherStyle: base(otherStyle, fallback.otherStyle),
            chatgptStyle: source(chatgptStyle, fallback.chatgptStyle),
            codexStyle: source(codexStyle, fallback.codexStyle),
            claudeStyle: source(claudeStyle, fallback.claudeStyle),
            otherAgentStyle: source(otherAgentStyle, fallback.otherAgentStyle),
            concurrentStyle: source(concurrentStyle, fallback.concurrentStyle),
            approval: approval.sanitized(fallback: fallback.approval),
            done: done.sanitized(fallback: fallback.done),
            attention: attention.sanitized(fallback: fallback.attention)
        )
    }
}

extension SignalProfileConfig: Codable {
    enum CodingKeys: String, CodingKey {
        case keyboardLo, keyboardHi, keyboardPeriod, keyboardPattern
        case fullStyle, otherStyle
        case chatgptStyle, codexStyle, claudeStyle, otherAgentStyle, concurrentStyle
        case approval, done, attention
    }

    // v2 stores have no `attention`; decode it as the legacy one-shot behaviour instead of failing.
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        keyboardLo = try c.decode(Float.self, forKey: .keyboardLo)
        keyboardHi = try c.decode(Float.self, forKey: .keyboardHi)
        keyboardPeriod = try c.decode(Double.self, forKey: .keyboardPeriod)
        keyboardPattern = try c.decode(String.self, forKey: .keyboardPattern)
        fullStyle = try c.decode(String.self, forKey: .fullStyle)
        otherStyle = try c.decode(String.self, forKey: .otherStyle)
        chatgptStyle = try c.decode(String.self, forKey: .chatgptStyle)
        codexStyle = try c.decode(String.self, forKey: .codexStyle)
        claudeStyle = try c.decode(String.self, forKey: .claudeStyle)
        otherAgentStyle = try c.decode(String.self, forKey: .otherAgentStyle)
        concurrentStyle = try c.decode(String.self, forKey: .concurrentStyle)
        approval = try c.decode(SignalEventConfig.self, forKey: .approval)
        done = try c.decode(SignalEventConfig.self, forKey: .done)
        attention = (try? c.decodeIfPresent(SignalAttentionConfig.self, forKey: .attention)) ?? .legacy
    }
}

// Global output settings shared by every profile.
struct SignalOutputSettings: Codable, Equatable {
    var screen: String              // auto: only while the keyboard is not visible | always | off
    var screenEdge: String          // top | bottom | left | right | all
    var screenThickness: Double     // points
    var screenIntensity: Double     // 0.1 ... 1
    var screenDisplays: String      // main | all
    var keyboardWhenHidden: String  // release: leave the keyboard to macOS while it cannot be seen | keep
    var menuBarState: Bool          // colour/animate the menu-bar icon with the effective state

    static let defaults = SignalOutputSettings(
        screen: "auto", screenEdge: "top", screenThickness: 8, screenIntensity: 0.75,
        screenDisplays: "main", keyboardWhenHidden: "release", menuBarState: true
    )

    func sanitized() -> SignalOutputSettings {
        let d = SignalOutputSettings.defaults
        return SignalOutputSettings(
            screen: signalScreenModes.contains(screen) ? screen : d.screen,
            screenEdge: signalScreenEdges.contains(screenEdge) ? screenEdge : d.screenEdge,
            screenThickness: screenThickness.isFinite ? min(max(screenThickness, 2), 48) : d.screenThickness,
            screenIntensity: screenIntensity.isFinite ? min(max(screenIntensity, 0.1), 1) : d.screenIntensity,
            screenDisplays: signalScreenDisplays.contains(screenDisplays) ? screenDisplays : d.screenDisplays,
            keyboardWhenHidden: signalHiddenKeyboardPolicies.contains(keyboardWhenHidden) ? keyboardWhenHidden : d.keyboardWhenHidden,
            menuBarState: menuBarState
        )
    }
}

extension SignalOutputSettings {
    enum CodingKeys: String, CodingKey {
        case screen, screenEdge, screenThickness, screenIntensity, screenDisplays, keyboardWhenHidden, menuBarState
    }

    // Missing keys fall back individually so later additions never reset the other settings.
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let d = SignalOutputSettings.defaults
        screen = (try? c.decodeIfPresent(String.self, forKey: .screen)) ?? d.screen
        screenEdge = (try? c.decodeIfPresent(String.self, forKey: .screenEdge)) ?? d.screenEdge
        screenThickness = (try? c.decodeIfPresent(Double.self, forKey: .screenThickness)) ?? d.screenThickness
        screenIntensity = (try? c.decodeIfPresent(Double.self, forKey: .screenIntensity)) ?? d.screenIntensity
        screenDisplays = (try? c.decodeIfPresent(String.self, forKey: .screenDisplays)) ?? d.screenDisplays
        keyboardWhenHidden = (try? c.decodeIfPresent(String.self, forKey: .keyboardWhenHidden)) ?? d.keyboardWhenHidden
        menuBarState = (try? c.decodeIfPresent(Bool.self, forKey: .menuBarState)) ?? d.menuBarState
    }
}

struct SignalProfileStore: Equatable {
    var version: Int
    var revision: Int
    var activeCustomPreset: String
    var builtIns: [String: SignalProfileConfig]
    var customPresets: [String: SignalProfileConfig]
    var outputs: SignalOutputSettings = .defaults
}

extension SignalProfileStore: Codable {
    enum CodingKeys: String, CodingKey {
        case version, revision, activeCustomPreset, builtIns, customPresets, outputs
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        version = try c.decode(Int.self, forKey: .version)
        revision = try c.decode(Int.self, forKey: .revision)
        activeCustomPreset = try c.decode(String.self, forKey: .activeCustomPreset)
        builtIns = try c.decode([String: SignalProfileConfig].self, forKey: .builtIns)
        customPresets = try c.decode([String: SignalProfileConfig].self, forKey: .customPresets)
        outputs = (try? c.decodeIfPresent(SignalOutputSettings.self, forKey: .outputs)) ?? .defaults
    }
}

enum SignalProfiles {
    // Signal only when the user is needed: silent while working, urgent approval, done until acknowledged.
    static let attention = SignalProfileConfig(
        keyboardLo: 0.10, keyboardHi: 0.45, keyboardPeriod: 6.0, keyboardPattern: "breathe",
        fullStyle: "green-blink", otherStyle: "amber-slow",
        chatgptStyle: "inherit", codexStyle: "inherit", claudeStyle: "inherit",
        otherAgentStyle: "inherit", concurrentStyle: "inherit",
        approval: SignalEventConfig(flashes: 3, on: 0.12, off: 0.12, keyboard: true, magsafe: true, style: "amber-fast"),
        done: SignalEventConfig(flashes: 2, on: 0.28, off: 0.22, keyboard: true, magsafe: true, style: "green-blink"),
        attention: SignalAttentionConfig(enabled: true, working: "silent", approvalPause: 0.6, donePause: 2.2, doneTimeoutMinutes: 60)
    )

    static let smart = SignalProfileConfig(
        keyboardLo: 0.25, keyboardHi: 0.90, keyboardPeriod: 3.2, keyboardPattern: "breathe",
        fullStyle: "green-blink", otherStyle: "amber-slow",
        chatgptStyle: "inherit", codexStyle: "inherit", claudeStyle: "inherit",
        otherAgentStyle: "inherit", concurrentStyle: "inherit",
        approval: SignalEventConfig(flashes: 4, on: 0.15, off: 0.15, keyboard: true, magsafe: true, style: "amber-fast"),
        done: SignalEventConfig(flashes: 2, on: 0.15, off: 0.12, keyboard: true, magsafe: true, style: "green-blink")
    )

    static let focus = SignalProfileConfig(
        keyboardLo: 0.14, keyboardHi: 0.62, keyboardPeriod: 5.4, keyboardPattern: "breathe",
        fullStyle: "green-breathe", otherStyle: "amber-breathe",
        chatgptStyle: "inherit", codexStyle: "inherit", claudeStyle: "inherit",
        otherAgentStyle: "inherit", concurrentStyle: "inherit",
        approval: SignalEventConfig(flashes: 4, on: 0.15, off: 0.15, keyboard: true, magsafe: true, style: "amber-fast"),
        done: SignalEventConfig(flashes: 2, on: 0.18, off: 0.14, keyboard: true, magsafe: true, style: "green-blink")
    )

    static let agent = SignalProfileConfig(
        keyboardLo: 0.22, keyboardHi: 0.82, keyboardPeriod: 3.6, keyboardPattern: "breathe",
        fullStyle: "green-breathe", otherStyle: "amber-breathe",
        chatgptStyle: "green-breathe", codexStyle: "amber-breathe", claudeStyle: "inherit",
        otherAgentStyle: "inherit", concurrentStyle: "traffic",
        approval: SignalEventConfig(flashes: 4, on: 0.14, off: 0.14, keyboard: true, magsafe: true, style: "amber-fast"),
        done: SignalEventConfig(flashes: 2, on: 0.15, off: 0.12, keyboard: true, magsafe: true, style: "green-blink")
    )

    static let sprint = SignalProfileConfig(
        keyboardLo: 0.38, keyboardHi: 1.00, keyboardPeriod: 1.75, keyboardPattern: "breathe",
        fullStyle: "traffic", otherStyle: "traffic",
        chatgptStyle: "inherit", codexStyle: "inherit", claudeStyle: "inherit",
        otherAgentStyle: "inherit", concurrentStyle: "inherit",
        approval: SignalEventConfig(flashes: 6, on: 0.11, off: 0.11, keyboard: true, magsafe: true, style: "amber-fast"),
        done: SignalEventConfig(flashes: 3, on: 0.13, off: 0.10, keyboard: true, magsafe: true, style: "green-blink")
    )

    static let quiet = SignalProfileConfig(
        keyboardLo: 0.08, keyboardHi: 0.30, keyboardPeriod: 7.2, keyboardPattern: "breathe",
        fullStyle: "solid-green", otherStyle: "solid-amber",
        chatgptStyle: "inherit", codexStyle: "inherit", claudeStyle: "inherit",
        otherAgentStyle: "inherit", concurrentStyle: "inherit",
        approval: SignalEventConfig(flashes: 3, on: 0.18, off: 0.18, keyboard: true, magsafe: true, style: "amber-fast"),
        done: SignalEventConfig(flashes: 1, on: 0.22, off: 0.16, keyboard: true, magsafe: true, style: "green-blink")
    )

    static let custom = SignalProfileConfig(
        keyboardLo: 0.18, keyboardHi: 0.78, keyboardPeriod: 3.8, keyboardPattern: "breathe",
        fullStyle: "green-blink", otherStyle: "amber-slow",
        chatgptStyle: "green-breathe", codexStyle: "amber-breathe", claudeStyle: "inherit",
        otherAgentStyle: "inherit", concurrentStyle: "traffic",
        approval: SignalEventConfig(flashes: 4, on: 0.15, off: 0.15, keyboard: true, magsafe: true, style: "amber-fast"),
        done: SignalEventConfig(flashes: 2, on: 0.15, off: 0.12, keyboard: true, magsafe: true, style: "green-blink")
    )

    static let factoryBuiltIns: [String: SignalProfileConfig] = [
        "attention": attention, "smart": smart, "focus": focus, "agent": agent, "sprint": sprint, "quiet": quiet
    ]

    static func defaultStore() -> SignalProfileStore {
        SignalProfileStore(
            version: signalStoreVersion,
            revision: 0,
            activeCustomPreset: "My Preset",
            builtIns: factoryBuiltIns,
            customPresets: ["My Preset": custom],
            outputs: .defaults
        )
    }

    static func factoryProfile(for mode: String) -> SignalProfileConfig {
        mode == "custom" ? custom : (factoryBuiltIns[mode] ?? smart)
    }

    // Migration happens here: missing built-ins (e.g. `attention` in a v2 store) come from factory
    // defaults, existing customisations are preserved, and every value is clamped.
    static func sanitize(_ input: SignalProfileStore) -> SignalProfileStore {
        var out = defaultStore()
        out.revision = max(input.revision, 0)

        for mode in signalBuiltInModeIDs {
            let fallback = factoryBuiltIns[mode] ?? smart
            out.builtIns[mode] = (input.builtIns[mode] ?? fallback).sanitized(fallback: fallback)
        }

        var customs: [String: SignalProfileConfig] = [:]
        for (rawName, profile) in input.customPresets {
            let name = rawName.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !name.isEmpty else { continue }
            customs[name] = profile.sanitized(fallback: custom)
        }
        if customs.isEmpty { customs["My Preset"] = custom }
        out.customPresets = customs
        out.activeCustomPreset = customs[input.activeCustomPreset] != nil
            ? input.activeCustomPreset
            : (customs.keys.sorted().first ?? "My Preset")
        out.outputs = input.outputs.sanitized()
        return out
    }

    static func load() -> SignalProfileStore {
        let fm = FileManager.default
        if let data = fm.contents(atPath: signalProfileStoreFile),
           let decoded = try? JSONDecoder().decode(SignalProfileStore.self, from: data) {
            return sanitize(decoded)
        }
        return defaultStore()
    }

    @discardableResult
    static func save(_ input: SignalProfileStore) throws -> SignalProfileStore {
        let fm = FileManager.default
        var out = sanitize(input)
        out.version = signalStoreVersion
        out.revision = max(input.revision, load().revision) + 1
        try fm.createDirectory(atPath: signalStateDir, withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let data = try encoder.encode(out)
        try data.write(to: URL(fileURLWithPath: signalProfileStoreFile), options: .atomic)
        return out
    }

    static func profile(for mode: String, store: SignalProfileStore? = nil) -> SignalProfileConfig {
        let s = store ?? load()
        if mode == "custom" {
            return (s.customPresets[s.activeCustomPreset] ?? custom).sanitized(fallback: custom)
        }
        let fallback = factoryProfile(for: mode)
        return (s.builtIns[mode] ?? fallback).sanitized(fallback: fallback)
    }

    static func isCustomized(_ mode: String, store: SignalProfileStore? = nil) -> Bool {
        guard signalValidModes.contains(mode) else { return false }
        let s = store ?? load()
        return profile(for: mode, store: s) != factoryProfile(for: mode)
    }

    static func uniquePresetName(_ base: String, store: SignalProfileStore) -> String {
        if store.customPresets[base] == nil { return base }
        var i = 2
        while store.customPresets["\(base) \(i)"] != nil { i += 1 }
        return "\(base) \(i)"
    }
}

// Writes `data` next to `path` and renames it into place so readers never see a partial file.
func signalAtomicWrite(_ data: Data, to path: String) throws {
    try data.write(to: URL(fileURLWithPath: path), options: .atomic)
}

func signalReadAckTime() -> Double {
    guard let raw = try? String(contentsOfFile: signalAckFile, encoding: .utf8),
          let t = Double(raw.trimmingCharacters(in: .whitespacesAndNewlines)), t.isFinite else { return 0 }
    return t
}

func signalWriteAck(_ time: Double = Date().timeIntervalSince1970) {
    try? FileManager.default.createDirectory(atPath: signalStateDir, withIntermediateDirectories: true)
    try? signalAtomicWrite(Data(String(format: "%.3f\n", time).utf8), to: signalAckFile)
}
