// PhoSignal daemon: local AI-agent activity -> keyboard backlight + MagSafe LED + published effective state.
// State root defaults to ~/Library/Application Support/PhoSignal/:
//   active/<id>   one JSON record per agent session (working | approval | done | idle); 0-byte legacy markers = working
//   ack           acknowledgement time; approval/done sessions that entered their state at or before it are acknowledged
//   pulse / done  explicit one-shot attention / completion flashes (previews, diagnostics, third-party tools)
//   off           master output switch; keyboard-off / magsafe-off disable one channel
//   effective.json  overall state, per-channel output and session list, published atomically for the menu-bar app
// Keyboard output uses private CoreBrightness; MagSafe uses the ACLC-only privileged helper.
import Foundation
import ObjectiveC
import IOKit
import CoreGraphics
import Darwin

let home = signalHome
let stateDir = signalStateDir
let activeDir = stateDir + "/active"
let origFile = stateDir + "/orig"
let userLevelFile = stateDir + "/userlevel"
let magsafeStyleFile = stateDir + "/magsafe-style"
let modeFile = stateDir + "/mode"
let rawStyleOverrideFile = stateDir + "/raw-style-override"
let keyboardOffFile = stateDir + "/keyboard-off"
let magsafeOffFile = stateDir + "/magsafe-off"
let previewModeFile = stateDir + "/preview-mode"
let previewSourceFile = stateDir + "/preview-source"
let previewMarkerFile = activeDir + "/_preview"
let lidOverrideFile = stateDir + "/lid-override"
let daemonLogFile = stateDir + "/daemon.log"
let effectiveFile = signalEffectiveStateFile
let defaultLevel: Float = 0.5
let defaultMagsafeStyle = "adaptive"
let defaultMode = "smart"
let validModes = signalValidModes
let validMagsafeStyles = signalBaseMagStyles
let previewSources = ["default", "chatgpt", "codex", "claude", "other", "concurrent"]
let env = ProcessInfo.processInfo.environment
// Tests and CI: never touch the keyboard or the MagSafe helper.
let hardwareDisabled = env["PHOSIGNAL_DISABLE_HARDWARE"] == "1"
let magsafeBin = hardwareDisabled ? "/nonexistent/phosignal-magsafe-disabled"
    : (env["PHOSIGNAL_MAGSAFE_HELPER"] ?? "/Library/PrivilegedHelperTools/io.github.hanpuli.phosignal.magsafe-led")
func envSeconds(_ key: String, _ fallback: Double) -> Double {
    if let raw = env[key], let v = Double(raw), v.isFinite, v > 0 { return v }
    return fallback
}
// A working session with no hook event for this long is treated as idle (interrupted turn, lost Stop).
let workingStaleSec = envSeconds("PHOSIGNAL_WORKING_STALE_SEC", 15 * 60)
// An approval with no agent process to check is dropped after this long.
let approvalStaleSec = envSeconds("PHOSIGNAL_APPROVAL_STALE_SEC", 2 * 3600)
// Idle / acknowledged / expired sessions stay listed this long after their last event.
let idleRetainSec = envSeconds("PHOSIGNAL_IDLE_RETAIN_SEC", 6 * 3600)
let logMaxBytes = Int64(envSeconds("PHOSIGNAL_LOG_MAX_BYTES", 1_000_000))
let fm = FileManager.default

// ---- Logging (stderr is daemon.log via launchd; rotated in place) ----
let logLock = NSLock()
let logFormatter: DateFormatter = { let f = DateFormatter(); f.dateFormat = "MM-dd HH:mm:ss"; return f }()
var logWritesSinceCheck = 0
// CLI invocations stay quiet; only the daemon writes its log.
var logEnabled = false

func log(_ s: String) {
    guard logEnabled else { return }
    logLock.lock(); defer { logLock.unlock() }
    FileHandle.standardError.write(Data((logFormatter.string(from: Date()) + " " + s + "\n").utf8))
    logWritesSinceCheck += 1
    if logWritesSinceCheck >= 10 { logWritesSinceCheck = 0; rotateLogLocked() }
}

// Only rotates when stderr really is daemon.log (the launchd StandardErrorPath): rename it to
// daemon.log.1 and point stdout/stderr at a fresh daemon.log so crash output keeps landing there.
func rotateLogLocked() {
    var errStat = stat(), fileStat = stat()
    guard fstat(2, &errStat) == 0, stat(daemonLogFile, &fileStat) == 0,
          errStat.st_dev == fileStat.st_dev, errStat.st_ino == fileStat.st_ino,
          Int64(errStat.st_size) > logMaxBytes else { return }
    _ = rename(daemonLogFile, daemonLogFile + ".1")
    let fd = open(daemonLogFile, O_WRONLY | O_CREAT | O_APPEND, 0o644)
    guard fd >= 0 else { return }
    _ = dup2(fd, 1); _ = dup2(fd, 2); close(fd)
}

func rotateLogIfNeeded() { logLock.lock(); rotateLogLocked(); logLock.unlock() }

private func freshNullHandle() -> FileHandle? {
    FileHandle(forWritingAtPath: "/dev/null")
}

private func closePipe(_ pipe: Pipe) {
    try? pipe.fileHandleForReading.close()
    try? pipe.fileHandleForWriting.close()
}

func readTrimmed(_ path: String) -> String? {
    (try? String(contentsOfFile: path, encoding: .utf8))?.trimmingCharacters(in: .whitespacesAndNewlines)
}

func mtime(_ path: String) -> Double? {
    var st = stat()
    guard stat(path, &st) == 0 else { return nil }
    return Double(st.st_mtimespec.tv_sec) + Double(st.st_mtimespec.tv_nsec) / 1e9
}

final class KB {
    typealias FQ = @convention(c) (AnyObject, Selector, UInt64) -> Float
    typealias BQ = @convention(c) (AnyObject, Selector, UInt64) -> Bool
    typealias BFQ = @convention(c) (AnyObject, Selector, Float, UInt64) -> Bool
    typealias BBQ = @convention(c) (AnyObject, Selector, Bool, UInt64) -> Bool
    static let sGet = NSSelectorFromString("brightnessForKeyboard:")
    static let sSet = NSSelectorFromString("setBrightness:forKeyboard:")
    static let sAuto = NSSelectorFromString("isAutoBrightnessEnabledForKeyboard:")
    static let sEnAuto = NSSelectorFromString("enableAutoBrightness:forKeyboard:")
    static let sSup = NSSelectorFromString("isBacklightSuppressedOnKeyboard:")
    static let sDim = NSSelectorFromString("isBacklightDimmedOnKeyboard:")
    static let sSusp = NSSelectorFromString("suspendIdleDimming:forKeyboard:")
    let c: NSObject
    let ids: [UInt64]
    let fGet: FQ, fSet: BFQ, fAuto: BQ, fEnAuto: BBQ, fSup: BQ, fSusp: BBQ, fDim: BQ

    init?() {
        guard !hardwareDisabled,
              dlopen("/System/Library/PrivateFrameworks/CoreBrightness.framework/CoreBrightness", RTLD_NOW) != nil,
              let cls = NSClassFromString("KeyboardBrightnessClient") as? NSObject.Type,
              let g = cls.instanceMethod(for: KB.sGet), let s = cls.instanceMethod(for: KB.sSet),
              let a = cls.instanceMethod(for: KB.sAuto), let ea = cls.instanceMethod(for: KB.sEnAuto),
              let su = cls.instanceMethod(for: KB.sSup), let sd = cls.instanceMethod(for: KB.sSusp),
              let dm = cls.instanceMethod(for: KB.sDim) else { return nil }
        fGet = unsafeBitCast(g, to: FQ.self); fSet = unsafeBitCast(s, to: BFQ.self)
        fAuto = unsafeBitCast(a, to: BQ.self); fEnAuto = unsafeBitCast(ea, to: BBQ.self)
        fSup = unsafeBitCast(su, to: BQ.self); fSusp = unsafeBitCast(sd, to: BBQ.self); fDim = unsafeBitCast(dm, to: BQ.self)
        let obj = cls.init()
        c = obj
        ids = (obj.perform(NSSelectorFromString("copyKeyboardBacklightIDs"))?.takeRetainedValue() as? [NSNumber])?.map { $0.uint64Value } ?? []
        if ids.isEmpty { return nil }
    }
    var brightness: Float { fGet(c, KB.sGet, ids[0]) }
    var autoEnabled: Bool { fAuto(c, KB.sAuto, ids[0]) }
    var suppressed: Bool { fSup(c, KB.sSup, ids[0]) }
    var dimmed: Bool { fDim(c, KB.sDim, ids[0]) }
    func set(_ v: Float) { for k in ids { _ = fSet(c, KB.sSet, v, k) } }
    func enableAuto(_ on: Bool) { for k in ids { _ = fEnAuto(c, KB.sEnAuto, on, k) } }
    func suspendIdleDim(_ on: Bool) { for k in ids { _ = fSusp(c, KB.sSusp, on, k) } }
}

// Drain an autorelease pool after every helper run: GCD makes no promise about when a queue's
// default pool is drained, and each run creates a Process, file handles and their plumbing.
let magsafeQueue = DispatchQueue(label: "io.github.hanpuli.phosignal.magsafe", autoreleaseFrequency: .workItem)
private func runMagsafeHelper(_ mode: String) {
    let p = Process()
    let stdout = freshNullHandle()
    let stderr = freshNullHandle()
    p.executableURL = URL(fileURLWithPath: "/usr/bin/sudo")
    p.arguments = ["-n", magsafeBin, mode]
    p.standardOutput = stdout
    p.standardError = stderr
    defer {
        try? stdout?.close()
        try? stderr?.close()
    }
    do { try p.run(); p.waitUntilExit() } catch { log("magsafe: \(error)") }
}
var magsafeAvailable: Bool { fm.isExecutableFile(atPath: magsafeBin) }
func magsafe(_ mode: String) {
    guard magsafeAvailable else { return }
    magsafeQueue.async { runMagsafeHelper(mode) }
}
// Used on exit: queued writes must finish before the process ends or the LED keeps its last pattern.
func magsafeSync(_ mode: String) {
    guard magsafeAvailable else { return }
    magsafeQueue.sync { runMagsafeHelper(mode) }
}

// ---- Keyboard visibility (lid / built-in display) ----
final class Visibility {
    private let rootDomain: io_service_t = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("IOPMrootDomain"))
    var lidClosed = false
    var builtInActive = true
    var source = "iokit"
    var keyboardVisible: Bool { !lidClosed && builtInActive }

    func clamshell() -> Bool? {
        guard rootDomain != 0,
              let v = IORegistryEntryCreateCFProperty(rootDomain, "AppleClamshellState" as CFString, kCFAllocatorDefault, 0)?
                .takeRetainedValue() else { return nil }
        return v as? Bool
    }

    func builtInDisplayActive() -> Bool? {
        var ids = [CGDirectDisplayID](repeating: 0, count: 32)
        var n: UInt32 = 0
        guard CGGetOnlineDisplayList(32, &ids, &n) == .success else { return nil }
        for i in 0..<Int(n) where CGDisplayIsBuiltin(ids[i]) != 0 {
            return CGDisplayIsActive(ids[i]) != 0 && CGDisplayIsAsleep(ids[i]) == 0
        }
        return false
    }

    // Debug/test override: "closed <expiry>" or "open <expiry>" (seconds since 1970).
    func override(now: Double) -> Bool? {
        guard let raw = readTrimmed(lidOverrideFile) else { return nil }
        let parts = raw.split(separator: " ")
        guard let first = parts.first, first == "closed" || first == "open" else { return nil }
        if parts.count > 1, let expiry = Double(parts[1]), now > expiry {
            try? fm.removeItem(atPath: lidOverrideFile)
            log("lid override expired")
            return nil
        }
        return first == "closed"
    }

    @discardableResult
    func refresh(now: Double) -> Bool {
        let before = (lidClosed, builtInActive)
        if let forced = override(now: now) {
            lidClosed = forced
            builtInActive = !forced
            source = "override"
        } else {
            lidClosed = clamshell() ?? false
            builtInActive = builtInDisplayActive() ?? !lidClosed
            source = "iokit"
        }
        return before != (lidClosed, builtInActive)
    }
}

// ---- Sessions ----
struct AgentSession {
    let id: String
    var source: String
    var sessionID: String
    var project: String
    var recorded: String     // state written by the integration
    var since: Double
    var updated: Double      // last event (file mtime)
    var event: String
    var pid: Int32
    var pidStart: UInt64
    var legacy: Bool
    var state = "idle"       // effective: working | approval | done | idle
    var acked = false
    var expired = false
    var stale = false

    // Still asking for the user (drives attention output).
    var pending: Bool { (state == "approval" || state == "done") && !acked && !expired }
}

func inferSource(_ name: String) -> String {
    if name == "chatgpt-ui" || name.hasPrefix("chatgpt-") { return "chatgpt" }
    if name == "codex-exec-process" || name.hasPrefix("codex-") { return "codex" }
    if UUID(uuidString: name) != nil || name.hasPrefix("claude-") { return "claude" }
    if name == "_test" { return "test" }
    return "other"
}

// nil = no such process; distinguishes PID reuse through the recorded start time.
func processAlive(_ pid: Int32, start: UInt64) -> Bool {
    guard pid > 1 else { return true }
    var info = proc_bsdinfo()
    let size = Int32(MemoryLayout<proc_bsdinfo>.stride)
    if proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) == size {
        return start == 0 || info.pbi_start_tvsec == start
    }
    return kill(pid, 0) == 0 || errno == EPERM
}

struct SessionScan {
    var sessions: [AgentSession] = []
    var previewActive = false
}

// Reads active/; with prune, removes dead, stale and leftover files (the daemon). The CLI only reads.
func scanSessions(now: Double, ack: Double, doneTimeoutMinutes: Double, prune: Bool) -> SessionScan {
    var out = SessionScan()
    let files = (try? fm.contentsOfDirectory(atPath: activeDir)) ?? []
    func drop(_ path: String, _ why: String) {
        guard prune else { return }
        try? fm.removeItem(atPath: path)
        log("removed session \((path as NSString).lastPathComponent): \(why)")
    }
    for name in files.sorted() {
        let path = activeDir + "/" + name
        guard let modified = mtime(path) else { continue }
        let age = now - modified
        if name.hasPrefix(".") {
            if prune, age > 60 { try? fm.removeItem(atPath: path) }   // abandoned temp file
            continue
        }
        if name == "_preview" {
            if age > 30 { drop(path, "preview expired") } else { out.previewActive = true }
            continue
        }

        var json: [String: Any] = [:]
        if let attrs = try? fm.attributesOfItem(atPath: path), let size = attrs[.size] as? Int, size > 0, size < 16_384,
           let data = fm.contents(atPath: path),
           let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            json = obj
        }
        let recordedState = json["state"] as? String
        let legacy = recordedState.map { !["working", "approval", "done", "idle"].contains($0) } ?? true
        var s = AgentSession(
            id: name,
            source: (json["source"] as? String).map { String($0.prefix(20)) } ?? inferSource(name),
            sessionID: (json["session_id"] as? String).map { String($0.prefix(80)) } ?? "",
            project: (json["project"] as? String).map { String($0.prefix(64)) } ?? "",
            recorded: legacy ? "working" : recordedState!,
            since: (json["since"] as? Double) ?? modified,
            updated: max(modified, (json["updated"] as? Double) ?? 0),
            event: (json["event"] as? String).map { String($0.prefix(40)) } ?? "",
            pid: Int32(truncatingIfNeeded: (json["pid"] as? Int) ?? 0),
            pidStart: UInt64(max(0, (json["pid_start"] as? Int) ?? 0)),
            legacy: legacy
        )
        if s.pid > 1, !processAlive(s.pid, start: s.pidStart) {
            drop(path, "agent process \(s.pid) exited")
            continue
        }
        let quiet = now - s.updated
        switch s.recorded {
        case "working":
            if quiet > workingStaleSec {
                if s.pid <= 1 { drop(path, "no activity for \(Int(quiet))s"); continue }
                s.state = "idle"; s.stale = true
            } else {
                s.state = "working"
            }
        case "approval":
            if s.pid <= 1, quiet > approvalStaleSec { drop(path, "approval unanswered for \(Int(quiet))s"); continue }
            s.state = "approval"
            s.acked = s.since <= ack
        case "done":
            if quiet > idleRetainSec { drop(path, "done \(Int(quiet))s ago"); continue }
            s.state = "done"
            s.acked = s.since <= ack
            s.expired = doneTimeoutMinutes > 0 && now - s.since > doneTimeoutMinutes * 60
        default:
            if quiet > idleRetainSec { drop(path, "idle \(Int(quiet))s"); continue }
            s.state = "idle"
        }
        out.sessions.append(s)
    }
    return out
}

// ---- Output descriptions ----
// A visual is what every channel renders: keyboard levels, MagSafe program and the on-screen glow.
struct SignalVisual: Equatable {
    var kind = "none"        // none | working | subtle | approval | done | event-approval | event-done | preview
    var pattern = "none"     // none | breathe | group
    var color = "none"       // green | amber | blue
    var curve = "breathe"
    var lo: Double = 0
    var hi: Double = 1
    var period: Double = 3
    var flashes = 1
    var on: Double = 0.15
    var off: Double = 0.15
    var pause: Double = 0
    var keyboard = true
    var magsafe: String? = nil   // MagSafe style; nil = return to firmware
    var screenScale: Double = 1  // relative on-screen intensity
    var origin: Double = 0       // phase origin

    var isNone: Bool { pattern == "none" }
    var cycle: Double { Double(flashes) * (on + off) + pause }

    func sameShape(_ o: SignalVisual) -> Bool {
        var a = self, b = o
        a.origin = 0; b.origin = 0
        return a == b
    }

    // Group phase at time t: (inOnPhase, flashIndexWithinCycle, cycleIndex)
    func groupPhase(_ t: Double) -> (Bool, Int, Int) {
        let c = max(cycle, 0.05)
        let elapsed = max(0, t - origin)
        let cycleIndex = Int(elapsed / c)
        let p = elapsed.truncatingRemainder(dividingBy: c)
        let flashLen = on + off
        let i = Int(p / max(flashLen, 0.01))
        if i >= flashes { return (false, flashes, cycleIndex) }
        return (p - Double(i) * flashLen < on, i, cycleIndex)
    }

    func keyboardLevel(_ t: Double) -> Float {
        switch pattern {
        case "breathe":
            let periodSafe = max(period, 0.1)
            let phase = (max(0, t - origin) / periodSafe).truncatingRemainder(dividingBy: 1.0)
            let unit: Double
            switch curve {
            case "steady": unit = 1
            case "triangle": unit = phase < 0.5 ? phase * 2 : (1 - phase) * 2
            case "pulse": unit = pow(max(0, sin(Double.pi * phase)), 6)
            default: unit = 0.5 - 0.5 * cos(2 * Double.pi * phase)
            }
            return Float(lo + (hi - lo) * unit)
        case "group":
            return groupPhase(t).0 ? Float(hi) : Float(lo)
        default:
            return 0
        }
    }

    func json() -> [String: Any] {
        var d: [String: Any] = [
            "kind": kind, "pattern": pattern, "color": color, "curve": curve,
            "lo": lo, "hi": hi, "period": period, "flashes": flashes, "on": on, "off": off,
            "pause": pause, "keyboard": keyboard, "screenScale": screenScale, "origin": origin
        ]
        d["magsafe"] = magsafe ?? "system"
        return d
    }
}

func eventColor(_ style: String, fallback: String) -> String {
    if style.contains("amber") { return "amber" }
    if style.contains("green") { return "green" }
    return fallback
}

var gStop = false
final class SignalEngine {
    let kb: KB?
    let visibility = Visibility()

    // keyboard ownership
    var keyboardOwned = false
    var restoreTarget: Float = defaultLevel
    var restoreAuto = false
    var lastKeyboardSet: Float?
    var deviationTicks = 0
    var lastRelease: (time: Double, target: Float, auto: Bool)?
    var lastLearn = 0.0
    var userLevel: Float? = Float(readTrimmed(userLevelFile) ?? "")

    // MagSafe
    var magMode = ""
    var magStep = 0
    var nextMagEvent = Date.distantPast
    var magProgram = ""          // what the MagSafe channel is running
    var cachedMagStyle = defaultMagsafeStyle
    var lastMagStyleRead = Date.distantPast
    var batteryPercent = -1
    var batteryCharged = false
    var batteryOnAC = false
    var lastBatteryCheck = Date.distantPast

    // profiles / mode
    var cachedMode = defaultMode
    var lastModeRead = Date.distantPast
    var cachedProfileStore = SignalProfiles.load()
    var lastProfileStoreRead = Date.distantPast

    // sessions / state
    var scan = SessionScan()
    var lastScan = 0.0
    var lastActiveDirMtime = 0.0
    var ackTime = signalReadAckTime()
    var knownStates: [String: (String, Double)] = [:]
    var statesInitialised = false
    var oneShot: (visual: SignalVisual, until: Double)?
    var baseVisual = SignalVisual()   // state-derived output
    var visual = SignalVisual()       // what the screen/menu bar shows (base or a one-shot flash)
    var keyboardVisual = SignalVisual()
    var magVisual = SignalVisual()
    var overall = "idle"
    var lastPublished: String = ""
    var lastPublishTime = 0.0
    var lastVisibilityCheck = 0.0
    var loggedVisibility = ""

    init(kb: KB?) { self.kb = kb }

    var keyboardOutputEnabled: Bool { !fm.fileExists(atPath: keyboardOffFile) }
    var magsafeOutputEnabled: Bool { !fm.fileExists(atPath: magsafeOffFile) }
    var outputs: SignalOutputSettings { cachedProfileStore.outputs }

    // ---- profile / mode ----
    @discardableResult
    func loadMode(force: Bool = false) -> String {
        let now = Date()
        if force || now.timeIntervalSince(lastModeRead) >= 1.0 {
            lastModeRead = now
            let raw = readTrimmed(modeFile) ?? defaultMode
            let mode = validModes.contains(raw) ? raw : defaultMode
            if mode != cachedMode {
                cachedMode = mode
                resetMagPattern()
                log("mode → \(mode)")
            }
        }
        return cachedMode
    }

    @discardableResult
    func loadProfileStore(force: Bool = false) -> SignalProfileStore {
        let now = Date()
        if force || now.timeIntervalSince(lastProfileStoreRead) >= 0.5 {
            lastProfileStoreRead = now
            let fresh = SignalProfiles.load()
            if fresh != cachedProfileStore {
                cachedProfileStore = fresh
                resetMagPattern()
                log("profile store hot-reload revision=\(fresh.revision)")
            }
        }
        return cachedProfileStore
    }

    func previewMode() -> String? {
        guard fm.fileExists(atPath: previewMarkerFile),
              let raw = readTrimmed(previewModeFile), validModes.contains(raw) else { return nil }
        return raw
    }

    func previewSource() -> String? {
        guard fm.fileExists(atPath: previewMarkerFile),
              let source = readTrimmed(previewSourceFile), previewSources.contains(source) else { return nil }
        return source
    }

    func currentModeID() -> String { previewMode() ?? loadMode() }

    func currentProfile(forceStore: Bool = false) -> SignalProfileConfig {
        SignalProfiles.profile(for: currentModeID(), store: loadProfileStore(force: forceStore))
    }

    func resolveProfileStyle(_ rawStyle: String, profile: SignalProfileConfig) -> String {
        var style = rawStyle
        if style == "inherit" {
            style = batteryFull ? profile.fullStyle : profile.otherStyle
        }
        if style == "adaptive" {
            style = batteryFull ? "green-blink" : "amber-slow"
        }
        return style
    }

    func sourceStyle(_ source: String, profile: SignalProfileConfig) -> String {
        switch source {
        case "chatgpt": return profile.chatgptStyle
        case "codex": return profile.codexStyle
        case "claude": return profile.claudeStyle
        case "other": return profile.otherAgentStyle
        case "concurrent": return profile.concurrentStyle
        default: return "inherit"
        }
    }

    func workingAgentStyle(_ sessions: [AgentSession], profile: SignalProfileConfig) -> String {
        if let source = previewSource() { return sourceStyle(source, profile: profile) }
        let kinds = Set(sessions.map { s -> String in
            switch s.source {
            case "chatgpt", "codex", "claude": return s.source
            case "test": return "test"
            default: return "other"
            }
        }.filter { $0 != "test" })
        if kinds.count > 1 { return profile.concurrentStyle }
        if kinds.contains("chatgpt") { return profile.chatgptStyle }
        if kinds.contains("codex") { return profile.codexStyle }
        if kinds.contains("claude") { return profile.claudeStyle }
        if kinds.contains("other") { return profile.otherAgentStyle }
        return "inherit"
    }

    @discardableResult
    func loadMagsafeStyle(force: Bool = false) -> String {
        let now = Date()
        if force || now.timeIntervalSince(lastMagStyleRead) >= 1.0 {
            lastMagStyleRead = now
            let raw = readTrimmed(magsafeStyleFile) ?? defaultMagsafeStyle
            let style = validMagsafeStyles.contains(raw) ? raw : defaultMagsafeStyle
            if style != cachedMagStyle {
                cachedMagStyle = style
                resetMagPattern()
                log("MagSafe style → \(style)")
            }
        }
        return cachedMagStyle
    }

    // ---- battery ----
    func invalidateBattery(_ reason: String) {
        batteryPercent = -1
        batteryCharged = false
        batteryOnAC = false
        log(reason)
    }

    func refreshBattery(force: Bool = false) {
        let now = Date()
        guard force || now.timeIntervalSince(lastBatteryCheck) >= 30 else { return }
        lastBatteryCheck = now

        let p = Process()
        let pipe = Pipe()
        let stderr = freshNullHandle()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/pmset")
        p.arguments = ["-g", "batt"]
        p.standardOutput = pipe
        p.standardError = stderr
        defer {
            closePipe(pipe)
            try? stderr?.close()
        }

        do {
            try p.run()
            p.waitUntilExit()
            let data = pipe.fileHandleForReading.readDataToEndOfFile()
            guard p.terminationStatus == 0,
                  let text = String(data: data, encoding: .utf8),
                  let re = try? NSRegularExpression(pattern: #"([0-9]+)%"#),
                  let m = re.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)),
                  let r = Range(m.range(at: 1), in: text),
                  let percent = Int(text[r])
            else {
                if batteryPercent != -1 { invalidateBattery("battery read returned no valid charge state") }
                return
            }
            batteryPercent = percent
            batteryCharged = text.localizedCaseInsensitiveContains("; charged;")
            batteryOnAC = text.localizedCaseInsensitiveContains("AC Power")
        } catch {
            invalidateBattery("battery read failed: \(error)")
        }
    }

    var batteryFull: Bool { batteryCharged || batteryPercent >= 100 }

    // ---- keyboard ----
    func learnUserLevel(_ b: Float) {
        guard b > 0.02, abs(b - (userLevel ?? -1)) > 0.004 else { return }
        userLevel = b
        try? signalAtomicWrite(Data("\(b)".utf8), to: userLevelFile)
    }

    // Learn the user's level while PhoSignal does not own the keyboard and it is visibly lit.
    func sampleUserLevel(now: Double) {
        guard let kb, !keyboardOwned, visibility.keyboardVisible, now - lastLearn >= 2 else { return }
        if let r = lastRelease, now - r.time < 5 { return }   // our own restore may still be fading
        lastLearn = now
        guard !kb.dimmed else { return }
        learnUserLevel(kb.brightness)
    }

    // brightnessForKeyboard: returns the effective level; lid closed, idle dimming and a user level of 0
    // all read as 0. Decide what to restore from what is actually known at acquire time.
    func acquireKeyboard(now: Double) {
        guard let kb, !keyboardOwned else { return }
        let b = kb.brightness
        let auto = kb.autoEnabled
        let dimmed = kb.dimmed
        var target: Float
        var restoreAutoValue = auto
        var reason: String
        if let r = lastRelease, now - r.time < 3 {
            target = r.target; restoreAutoValue = r.auto; reason = "re-acquired within 3s of release"
        } else if b > 0.02 && !dimmed {
            target = b; reason = "current level"
            learnUserLevel(b)
        } else if auto {
            target = userLevel ?? defaultLevel; reason = "auto-brightness will take over"
        } else if visibility.keyboardVisible && !dimmed {
            target = 0; reason = "keyboard light is off"
        } else {
            target = userLevel ?? defaultLevel
            reason = userLevel == nil ? "level unreadable; default" : "level unreadable; last learned"
        }
        restoreTarget = target
        restoreAuto = restoreAutoValue
        let orig: [String: Any] = ["level": Double(target), "auto": restoreAutoValue]
        if let data = try? JSONSerialization.data(withJSONObject: orig) { try? signalAtomicWrite(data, to: origFile) }
        kb.enableAuto(false)
        kb.suspendIdleDim(true)
        keyboardOwned = true
        lastKeyboardSet = nil
        deviationTicks = 0
        log("keyboard output acquired (current \(b), auto=\(auto), dimmed=\(dimmed)) → will restore \(target) auto=\(restoreAutoValue) [\(reason)]")
    }

    func releaseKeyboard(_ why: String) {
        guard keyboardOwned else { return }
        keyboardOwned = false
        try? fm.removeItem(atPath: origFile)
        guard let kb else { return }
        kb.set(restoreTarget)
        kb.suspendIdleDim(false)
        if restoreAuto { kb.enableAuto(true) }
        lastRelease = (Date().timeIntervalSince1970, restoreTarget, restoreAuto)
        log("keyboard output released (restore \(restoreTarget), auto=\(restoreAuto); \(why))")
    }

    func setKeyboard(_ level: Float, detectUser: Bool) {
        guard let kb else { return }
        // A user pressing the brightness keys while PhoSignal breathes: the read-back leaves the commanded
        // curve for several consecutive ticks. Adopt the new level as what to restore. Only checked on smooth
        // curves (flash groups jump by design) and only while the commanded value moves slowly.
        if detectUser, let last = lastKeyboardSet, abs(level - last) < 0.06, visibility.keyboardVisible, !kb.dimmed {
            let r = kb.brightness
            if abs(r - last) > 0.15 {
                deviationTicks += 1
                if deviationTicks >= 4 {
                    restoreTarget = r > 0.02 ? r : 0
                    deviationTicks = 0
                    if r > 0.02 { learnUserLevel(r) }
                    log("keyboard adjusted by the user during signalling (read \(r), commanded \(last)) → restore target \(restoreTarget)")
                }
            } else {
                deviationTicks = 0
            }
        } else {
            deviationTicks = 0
        }
        kb.set(level)
        lastKeyboardSet = level
    }

    // ---- MagSafe ----
    func setMag(_ mode: String, force: Bool = false) {
        guard force || mode != magMode else { return }
        magMode = mode
        magsafe(mode)
    }

    func resetMagPattern() {
        magProgram = ""
        magStep = 0
        nextMagEvent = .distantPast
    }

    // Repeating MagSafe sequences for working styles.
    func driveMagSequence(_ style: String, now: Date) {
        if magProgram != "seq:" + style {
            magProgram = "seq:" + style
            magStep = 0
            nextMagEvent = .distantPast
            log("MagSafe working style \(style) (battery=\(batteryPercent)% charged=\(batteryCharged))")
        }
        guard now >= nextMagEvent else { return }

        func step(_ sequence: [(String, Double)]) {
            let item = sequence[magStep % sequence.count]
            setMag(item.0)
            magStep += 1
            nextMagEvent = now.addingTimeInterval(item.1)
        }

        switch style {
        case "green-blink":
            step([("green", 0.72), ("off", 0.72)])
        case "traffic":
            // Hold each traffic colour for 0.8s so both colours remain visually distinct.
            step([("green", 0.80), ("amber", 0.80)])
        case "amber-slow":
            setMag("amber-slow"); nextMagEvent = now.addingTimeInterval(20)
        case "amber-fast":
            setMag("amber-fast"); nextMagEvent = now.addingTimeInterval(20)
        case "green-breathe":
            // ACLC has no brightness levels; breathe patterns vary duty cycle/timing, not PWM intensity.
            step([
                ("green", 0.14), ("off", 0.34),
                ("green", 0.20), ("off", 0.26),
                ("green", 0.30), ("off", 0.18),
                ("green", 0.52), ("off", 0.16),
                ("green", 0.30), ("off", 0.18),
                ("green", 0.20), ("off", 0.26),
                ("green", 0.14), ("off", 0.48)
            ])
        case "amber-breathe":
            step([
                ("amber", 0.14), ("off", 0.34),
                ("amber", 0.20), ("off", 0.26),
                ("amber", 0.30), ("off", 0.18),
                ("amber", 0.52), ("off", 0.16),
                ("amber", 0.30), ("off", 0.18),
                ("amber", 0.20), ("off", 0.26),
                ("amber", 0.14), ("off", 0.48)
            ])
        case "solid-green":
            setMag("green"); nextMagEvent = now.addingTimeInterval(20)
        case "solid-amber":
            setMag("amber"); nextMagEvent = now.addingTimeInterval(20)
        default:
            setMag("amber-slow"); nextMagEvent = now.addingTimeInterval(20)
        }
    }

    // Flash groups (approval / done) follow the visual's phase; hardware-flash styles are written once.
    func driveMagGroup(_ style: String, visual v: SignalVisual, now t: Double) {
        let resolved = style == "adaptive" ? (batteryFull ? "green-blink" : "amber-slow") : style
        if magProgram != "grp:" + resolved {
            magProgram = "grp:" + resolved
            log("MagSafe \(v.kind) style \(resolved)")
        }
        let (phaseOn, _, _) = v.groupPhase(t)
        switch resolved {
        case "amber-fast", "amber-slow": setMag(resolved)
        case "solid-green": setMag("green")
        case "solid-amber": setMag("amber")
        case "traffic": setMag(phaseOn ? "green" : "amber")
        case "amber-breathe": setMag(phaseOn ? "amber" : "off")
        default: setMag(phaseOn ? "green" : "off")
        }
    }

    func driveMagsafe(_ v: SignalVisual, now: Double) {
        guard magsafeOutputEnabled else {
            if magProgram != "disabled" {
                magProgram = "disabled"
                setMag("auto", force: true)
                log("MagSafe output disabled; returned to firmware")
            }
            return
        }
        if fm.fileExists(atPath: rawStyleOverrideFile), !v.isNone {
            driveMagSequence(resolveProfileStyle(loadMagsafeStyle(), profile: currentProfile()), now: Date())
            return
        }
        guard let style = v.magsafe else {
            if magProgram != "system" {
                magProgram = "system"
                setMag("auto", force: true)
            }
            return
        }
        if v.pattern == "group" { driveMagGroup(style, visual: v, now: now) }
        else { driveMagSequence(style, now: Date()) }
    }

    // ---- state ----
    func eventVisual(_ kind: String, _ cfg: SignalEventConfig, origin: Double, pause: Double, persistent: Bool) -> SignalVisual {
        var v = SignalVisual()
        v.kind = persistent ? kind : "event-" + kind
        v.pattern = "group"
        v.color = eventColor(cfg.style, fallback: kind == "approval" ? "amber" : "green")
        v.lo = 0; v.hi = 1
        v.flashes = cfg.flashes; v.on = cfg.on; v.off = cfg.off
        v.pause = pause
        v.keyboard = cfg.keyboard
        v.magsafe = cfg.magsafe ? cfg.style : nil
        v.origin = origin
        return v
    }

    func fireOneShot(_ kind: String, profile: SignalProfileConfig, now: Double, cycles: Int = 1) {
        let cfg = kind == "approval" ? profile.approval : profile.done
        let pause = cycles > 1 ? (kind == "approval" ? profile.attention.approvalPause : profile.attention.donePause) : 0
        let v = eventVisual(kind, cfg, origin: now, pause: pause, persistent: false)
        oneShot = (v, now + v.cycle * Double(max(cycles, 1)) - (cycles > 1 ? pause : 0) + 0.05)
        log("\(kind) flash (\(cfg.flashes)×, \(cycles) cycle)")
    }

    func workingVisual(_ sessions: [AgentSession], profile: SignalProfileConfig, subtle: Bool, origin: Double) -> SignalVisual {
        var v = SignalVisual()
        v.kind = subtle ? "subtle" : "working"
        v.pattern = "breathe"
        v.color = "blue"
        v.curve = profile.keyboardPattern
        v.lo = Double(profile.keyboardLo)
        v.hi = Double(profile.keyboardHi)
        v.period = profile.keyboardPeriod
        v.keyboard = true
        v.magsafe = subtle ? nil : resolveProfileStyle(workingAgentStyle(sessions, profile: profile), profile: profile)
        v.screenScale = subtle ? 0.35 : 0.7
        v.origin = origin
        return v
    }

    // Legacy (non-attention) profiles flash once on entering approval, and once on completion
    // when nothing else is still working.
    func detectTransitions(_ sessions: [AgentSession], profile: SignalProfileConfig, now: Double) {
        var next: [String: (String, Double)] = [:]
        var approvalEntered = false
        var doneEntered = false
        for s in sessions {
            next[s.id] = (s.state, s.since)
            guard statesInitialised else { continue }
            let prev = knownStates[s.id]
            let isNew = prev == nil || prev!.0 != s.state || abs(prev!.1 - s.since) > 0.0005
            if isNew && s.state == "approval" && !s.acked { approvalEntered = true }
            if isNew && s.state == "done" && !s.acked { doneEntered = true }
        }
        knownStates = next
        if !statesInitialised { statesInitialised = true; return }
        guard !profile.attention.enabled else { return }
        if approvalEntered { fireOneShot("approval", profile: profile, now: now) }
        else if doneEntered && !sessions.contains(where: { $0.state == "working" || $0.state == "approval" }) {
            fireOneShot("done", profile: profile, now: now)
        }
    }

    func rescan(now: Double, profile: SignalProfileConfig) {
        lastScan = now
        let newAck = signalReadAckTime()
        if newAck > ackTime { log("acknowledged at \(String(format: "%.0f", newAck))") }
        ackTime = newAck
        scan = scanSessions(now: now, ack: ackTime, doneTimeoutMinutes: profile.attention.doneTimeoutMinutes, prune: true)
        detectTransitions(scan.sessions, profile: profile, now: now)
    }

    func computeVisual(profile: SignalProfileConfig, now: Double) -> SignalVisual {
        let sessions = scan.sessions
        let working = sessions.filter { $0.state == "working" }
        let approvals = sessions.filter { $0.state == "approval" && $0.pending }
        let dones = sessions.filter { $0.state == "done" && $0.pending }
        overall = !approvals.isEmpty ? "approval" : (!dones.isEmpty ? "done" : (!working.isEmpty ? "working" : "idle"))

        if scan.previewActive {
            var v = workingVisual(working, profile: profile, subtle: false, origin: baseVisual.kind == "preview" ? baseVisual.origin : now)
            v.kind = "preview"
            return v
        }
        let keepOrigin: (String) -> Double = { kind in self.baseVisual.kind == kind ? self.baseVisual.origin : now }
        // `phosignal test` / the diagnostics preview always show the full working output.
        if sessions.contains(where: { $0.source == "test" && $0.state == "working" }) {
            return workingVisual(working, profile: profile, subtle: false, origin: keepOrigin("working"))
        }
        if profile.attention.enabled {
            if let first = approvals.min(by: { $0.since < $1.since }) {
                _ = first
                return eventVisual("approval", profile.approval, origin: keepOrigin("approval"),
                                   pause: profile.attention.approvalPause, persistent: true)
            }
            if !dones.isEmpty {
                return eventVisual("done", profile.done, origin: keepOrigin("done"),
                                   pause: profile.attention.donePause, persistent: true)
            }
            if !working.isEmpty {
                switch profile.attention.working {
                case "full": return workingVisual(working, profile: profile, subtle: false, origin: keepOrigin("working"))
                case "subtle": return workingVisual(working, profile: profile, subtle: true, origin: keepOrigin("subtle"))
                default: return SignalVisual()
                }
            }
            return SignalVisual()
        }
        // Legacy: approval counts as activity; completion is a one-shot flash.
        let active = sessions.filter { $0.state == "working" || $0.state == "approval" }
        if !active.isEmpty { return workingVisual(active, profile: profile, subtle: false, origin: keepOrigin("working")) }
        return SignalVisual()
    }

    var screenActive: Bool {
        switch outputs.screen {
        case "always": return true
        case "off": return false
        default: return !visibility.keyboardVisible
        }
    }

    func keyboardAllowed() -> (Bool, String) {
        guard keyboardOutputEnabled else { return (false, "disabled") }
        if !visibility.keyboardVisible && outputs.keyboardWhenHidden == "release" {
            return (false, visibility.lidClosed ? "hidden: lid closed" : "hidden: built-in display off")
        }
        guard kb != nil else { return (false, "unavailable") }
        return (true, visibility.keyboardVisible ? "visible" : "hidden: kept")
    }

    func publish(now: Double, paused: Bool, keyboardReason: String) {
        let mode = currentModeID()
        let profile = currentProfile()
        let sessions = scan.sessions.map { s -> [String: Any] in
            [
                "id": s.id, "source": s.source, "session": String(s.sessionID.prefix(12)), "project": s.project,
                "state": s.state, "recorded": s.recorded, "since": s.since, "updated": s.updated,
                "acked": s.acked, "expired": s.expired, "stale": s.stale, "legacy": s.legacy, "pending": s.pending
            ]
        }
        var counts: [String: Int] = ["working": 0, "approval": 0, "done": 0, "idle": 0, "pending": 0]
        for s in scan.sessions {
            counts[s.state, default: 0] += 1
            if s.pending { counts["pending", default: 0] += 1 }
        }
        let shown = paused ? SignalVisual() : visual
        let body: [String: Any] = [
            "v": 1,
            "pid": Int(getpid()),
            "mode": mode,
            "attention": profile.attention.enabled,
            "state": paused ? "paused" : overall,
            "visual": shown.json(),
            "ack": ackTime,
            "doneTimeoutMinutes": profile.attention.doneTimeoutMinutes,
            "counts": counts,
            "sessions": sessions,
            "lid": [
                "closed": visibility.lidClosed, "builtInActive": visibility.builtInActive,
                "keyboardVisible": visibility.keyboardVisible, "source": visibility.source
            ],
            "channels": [
                "keyboard": ["enabled": keyboardOutputEnabled, "owned": keyboardOwned, "reason": keyboardReason,
                             "available": kb != nil],
                "magsafe": ["enabled": magsafeOutputEnabled, "available": magsafeAvailable,
                            "program": magProgram.isEmpty ? "system" : magProgram],
                "screen": ["active": !paused && screenActive && !shown.isNone, "setting": outputs.screen,
                           "edge": outputs.screenEdge, "thickness": outputs.screenThickness,
                           "intensity": outputs.screenIntensity, "displays": outputs.screenDisplays],
                "menuBar": ["state": outputs.menuBarState]
            ]
        ]
        guard let data = try? JSONSerialization.data(withJSONObject: body, options: [.sortedKeys]),
              let text = String(data: data, encoding: .utf8) else { return }
        guard text != lastPublished || now - lastPublishTime >= 2 else { return }
        var withTime = body
        withTime["updated"] = now
        guard let out = try? JSONSerialization.data(withJSONObject: withTime, options: [.sortedKeys]) else { return }
        do {
            try signalAtomicWrite(out, to: effectiveFile)
            lastPublished = text
            lastPublishTime = now
        } catch {
            log("effective state write failed: \(error)")
            lastPublishTime = now
        }
    }

    func releaseAll(_ why: String) {
        releaseKeyboard(why)
        if magProgram != "system" || magMode != "auto" {
            magProgram = "system"
            setMag("auto", force: true)
        }
        oneShot = nil
    }

    func recoverAfterCrash() {
        guard let s = readTrimmed(origFile) else { return }
        var level: Float = userLevel ?? defaultLevel
        var auto = false
        if let data = s.data(using: .utf8), let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            if let l = obj["level"] as? Double { level = Float(l) }
            auto = (obj["auto"] as? Bool) ?? false
        } else {
            // v1.0 format "<level> <auto>"; its level could be a lid-closed zero, so only trust a lit value.
            let parts = s.split(separator: " ")
            if parts.count == 2 {
                if let l = Float(parts[0]), l > 0.02 { level = l }
                auto = parts[1] == "true"
            }
        }
        if let kb {
            kb.set(level)
            if auto { kb.enableAuto(true) }
            kb.suspendIdleDim(false)
        }
        setMag("auto", force: true)
        try? fm.removeItem(atPath: origFile)
        log("recovered outputs after unclean daemon exit (keyboard \(level), auto=\(auto))")
    }

    func takeFlag(_ name: String) -> Bool {
        let p = stateDir + "/" + name
        guard fm.fileExists(atPath: p) else { return false }
        try? fm.removeItem(atPath: p); return true
    }

    func shutdown() -> Never {
        releaseKeyboard("daemon exit")
        magProgram = "system"
        magsafeSync("auto")
        publish(now: Date().timeIntervalSince1970, paused: true, keyboardReason: "daemon stopped")
        log("received termination signal; outputs returned to system; exiting")
        exit(0)
    }

    func run() -> Never {
        try? fm.createDirectory(atPath: activeDir, withIntermediateDirectories: true)
        rotateLogIfNeeded()
        recoverAfterCrash()
        refreshBattery(force: true)
        visibility.refresh(now: Date().timeIntervalSince1970)
        log("PhoSignal daemon started, keyboard ids \(kb?.ids.description ?? "unavailable"), MagSafe \(magsafeAvailable ? "helper ok" : "unavailable"), lid \(visibility.lidClosed ? "closed" : "open"), userLevel \(userLevel.map { "\($0)" } ?? "unknown")")
        var wasActive = false
        while true {
            // The daemon has no run loop, so nothing drains the main thread's autorelease pool.
            // Foundation objects created during a tick (JSON writers and their buffers for
            // effective.json, session reads, Process plumbing) would otherwise live forever:
            // 1.1.0 grew to ~10 GB after 3-4 days. Each tick gets its own pool.
            let pause = autoreleasepool { tick(wasActive: &wasActive) }
            usleep(pause)
        }
    }

    /// One pass of the main loop. Returns how long to sleep before the next pass, in microseconds.
    func tick(wasActive: inout Bool) -> useconds_t {
        if gStop { shutdown() }
        let now = Date().timeIntervalSince1970
        let profile = currentProfile()

        if now - lastVisibilityCheck >= 1 {
            lastVisibilityCheck = now
            visibility.refresh(now: now)
            let desc = "lid=\(visibility.lidClosed ? "closed" : "open") builtIn=\(visibility.builtInActive ? "on" : "off") (\(visibility.source))"
            if desc != loggedVisibility { log("visibility \(desc); keyboard \(visibility.keyboardVisible ? "visible" : "hidden")"); loggedVisibility = desc }
        }
        let dirMtime = mtime(activeDir) ?? 0
        if now - lastScan >= 0.5 || dirMtime != lastActiveDirMtime {
            lastActiveDirMtime = dirMtime
            rescan(now: now, profile: profile)
        }

        if fm.fileExists(atPath: stateDir + "/off") {
            if wasActive || keyboardOwned { releaseAll("master off"); log("■ paused (outputs returned to system)") }
            wasActive = false
            visual = SignalVisual()
            publish(now: now, paused: true, keyboardReason: "paused")
            return 400_000
        }

        if takeFlag("pulse") { fireOneShot("approval", profile: profile, now: now, cycles: profile.attention.enabled ? 2 : 1) }
        if takeFlag("done") { fireOneShot("done", profile: profile, now: now, cycles: profile.attention.enabled ? 2 : 1) }

        refreshBattery()
        let next = computeVisual(profile: profile, now: now)
        if next.kind != baseVisual.kind {
            log(next.isNone ? "■ \(overall) (outputs returned to system)" : "▶ \(next.kind) [state \(overall)]")
        }
        baseVisual = next
        // A one-shot flash overlays only the channels it uses; the others keep the base output.
        var kbV = baseVisual, magV = baseVisual, screenV = baseVisual
        if let shot = oneShot {
            if now < shot.until {
                screenV = shot.visual
                if shot.visual.keyboard { kbV = shot.visual }
                if shot.visual.magsafe != nil { magV = shot.visual }
            } else {
                oneShot = nil
            }
        }
        if !magV.sameShape(magVisual) { resetMagPattern() }
        visual = screenV; keyboardVisual = kbV; magVisual = magV

        let (allowed, reason) = keyboardAllowed()
        if allowed && !kbV.isNone && kbV.keyboard {
            acquireKeyboard(now: now)
            setKeyboard(kbV.keyboardLevel(now), detectUser: kbV.pattern == "breathe")
        } else {
            releaseKeyboard(kbV.isNone ? "idle" : reason)
            sampleUserLevel(now: now)
        }
        driveMagsafe(magV, now: now)
        publish(now: now, paused: false, keyboardReason: reason)

        wasActive = !visual.isNone || !kbV.isNone || !magV.isNone
        return wasActive ? 50_000 : 250_000
    }
}

// ---- CLI ----
func sessionsSummary(_ sessions: [AgentSession], now: Double) -> String {
    if sessions.isEmpty { return "none" }
    return sessions.map { s in
        let flag = s.state == "done" || s.state == "approval" ? (s.acked ? "/ack" : (s.expired ? "/expired" : "")) : (s.stale ? "/stale" : "")
        let project = s.project.isEmpty ? "" : ":" + s.project
        return "\(s.source)\(project)=\(s.state)\(flag)(\(Int(now - s.since))s)"
    }.joined(separator: " ")
}

let args = CommandLine.arguments
let cmd = args.count > 1 ? args[1] : "status"
let kb = KB()
switch cmd {
case "daemon":
    logEnabled = true
    // The 50 ms output tick drives visible animation; keep it out of utility-class timer coalescing.
    _ = pthread_set_qos_class_self_np(QOS_CLASS_USER_INTERACTIVE, 0)
    signal(SIGTERM, SIG_IGN); signal(SIGINT, SIG_IGN)
    let sources = [SIGTERM, SIGINT].map { sig -> DispatchSourceSignal in
        let s = DispatchSource.makeSignalSource(signal: sig, queue: .global()); s.setEventHandler { gStop = true }; s.resume(); return s
    }
    _ = sources
    SignalEngine(kb: kb).run()
case "get", "status":
    let ul = readTrimmed(userLevelFile) ?? "unknown"
    let g = SignalEngine(kb: kb); g.refreshBattery(force: true)
    let persistentMode = g.loadMode(force: true)
    let previewMode = g.previewMode()
    let mode = previewMode ?? persistentMode
    let rawOverride = fm.fileExists(atPath: rawStyleOverrideFile)
    let style = rawOverride ? g.loadMagsafeStyle(force: true) : defaultMagsafeStyle
    let keyboardEnabled = !fm.fileExists(atPath: keyboardOffFile)
    let magsafeEnabled = !fm.fileExists(atPath: magsafeOffFile)
    let store = g.loadProfileStore(force: true)
    let profile = SignalProfiles.profile(for: mode, store: store)
    let now = Date().timeIntervalSince1970
    let scanned = scanSessions(now: now, ack: signalReadAckTime(), doneTimeoutMinutes: profile.attention.doneTimeoutMinutes, prune: false)
    let requested = rawOverride ? style : g.workingAgentStyle(scanned.sessions.filter { $0.state == "working" }, profile: profile)
    let effective = !magsafeEnabled ? "system" : g.resolveProfileStyle(requested, profile: profile)
    let previewTag = previewMode.map { _ in " [PREVIEW \(g.previewSource() ?? "default")]" } ?? ""
    g.visibility.refresh(now: now)
    if let kb {
        print("keyboard=\(kb.brightness)  auto=\(kb.autoEnabled)  suppressed=\(kb.suppressed)  dimmed=\(kb.dimmed)  rememberedUserLevel=\(ul)")
    } else {
        print("keyboard=unavailable  rememberedUserLevel=\(ul)")
    }
    print("lid=\(g.visibility.lidClosed ? "closed" : "open")  builtInDisplay=\(g.visibility.builtInActive ? "active" : "off")  keyboardVisible=\(g.visibility.keyboardVisible) (\(g.visibility.source))")
    print("mode=\(mode)\(previewTag)  attention=\(profile.attention.enabled)  workingMagSafe=\(effective)\(rawOverride && magsafeEnabled ? " [DEBUG override \(style)]" : "")  battery=\(g.batteryPercent)% charged=\(g.batteryCharged) AC=\(g.batteryOnAC)")
    let off = fm.fileExists(atPath: stateDir + "/off")
    print("outputs keyboard=\(keyboardEnabled ? "on" : "OFF")  MagSafe=\(magsafeEnabled ? "on" : "OFF")  screen=\(store.outputs.screen) edge=\(store.outputs.screenEdge)")
    if let data = fm.contents(atPath: effectiveFile),
       let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
        let age = now - ((obj["updated"] as? Double) ?? 0)
        let visual = (obj["visual"] as? [String: Any])?["kind"] as? String ?? "?"
        print("effective state=\(obj["state"] as? String ?? "?")  visual=\(visual)  published \(Int(age))s ago")
    } else {
        print("effective state unavailable (daemon not publishing)")
    }
    print("master=\(off ? "OFF" : "on")  sessions=\(sessionsSummary(scanned.sessions, now: now))")
case "sessions":
    let now = Date().timeIntervalSince1970
    let profile = SignalProfiles.profile(for: readTrimmed(modeFile) ?? defaultMode)
    let scanned = scanSessions(now: now, ack: signalReadAckTime(), doneTimeoutMinutes: profile.attention.doneTimeoutMinutes, prune: false)
    if scanned.sessions.isEmpty { print("no sessions") }
    for s in scanned.sessions {
        let flags = [s.acked ? "acknowledged" : nil, s.expired ? "expired" : nil, s.stale ? "stale" : nil, s.legacy ? "legacy" : nil]
            .compactMap { $0 }.joined(separator: ",")
        print("\(s.id)  \(s.source)  \(s.project.isEmpty ? "-" : s.project)  \(s.state)\(flags.isEmpty ? "" : " [\(flags)]")  since \(Int(now - s.since))s  last event \(Int(now - s.updated))s \(s.event)")
    }
case "ack":
    signalWriteAck()
    print("acknowledged all pending approval/done sessions")
case "effective":
    if let data = fm.contents(atPath: effectiveFile), let text = String(data: data, encoding: .utf8) { print(text) }
    else { print("no effective state published"); exit(1) }
case "lid":
    guard args.count > 2, ["closed", "open", "auto"].contains(args[2]) else {
        print("phosignal lid <closed|open|auto> [seconds]   (debug override of lid detection, default 600s)"); exit(2)
    }
    if args[2] == "auto" {
        try? fm.removeItem(atPath: lidOverrideFile)
        print("lid detection → automatic")
    } else {
        let sec = args.count > 3 ? min(max(Double(args[3]) ?? 600, 5), 24 * 3600) : 600
        try? fm.createDirectory(atPath: stateDir, withIntermediateDirectories: true)
        try? "\(args[2]) \(Date().timeIntervalSince1970 + sec)\n".write(toFile: lidOverrideFile, atomically: true, encoding: .utf8)
        print("lid override → \(args[2]) for \(Int(sec))s")
    }
case "on": try? fm.removeItem(atPath: stateDir + "/off"); print("on")
case "off": fm.createFile(atPath: stateDir + "/off", contents: nil); print("off (daemon will restore outputs)")
case "output":
    let channels = ["keyboard": keyboardOffFile, "magsafe": magsafeOffFile]
    if args.count <= 2 {
        print("keyboard \(fm.fileExists(atPath: keyboardOffFile) ? "off" : "on")")
        print("magsafe \(fm.fileExists(atPath: magsafeOffFile) ? "off" : "on")")
    } else {
        let channel = args[2].lowercased()
        guard let flag = channels[channel] else {
            print("unknown output \(channel); choices: keyboard magsafe"); exit(2)
        }
        if args.count <= 3 {
            print("\(channel) \(fm.fileExists(atPath: flag) ? "off" : "on")")
        } else {
            let state = args[3].lowercased()
            guard state == "on" || state == "off" else {
                print("state must be on or off"); exit(2)
            }
            try? fm.createDirectory(atPath: stateDir, withIntermediateDirectories: true)
            if state == "on" { try? fm.removeItem(atPath: flag) }
            else { fm.createFile(atPath: flag, contents: nil) }
            print("\(channel) → \(state)")
        }
    }
case "mode":
    if args.count <= 2 {
        let raw = readTrimmed(modeFile) ?? defaultMode
        print("mode: \(validModes.contains(raw) ? raw : defaultMode)")
        print("choices: \(validModes.sorted().joined(separator: " "))")
    } else {
        let mode = args[2]
        guard validModes.contains(mode) else {
            print("unknown mode \(mode); choices: \(validModes.sorted().joined(separator: " "))"); exit(2)
        }
        try? fm.createDirectory(atPath: stateDir, withIntermediateDirectories: true)
        try? (mode + "\n").write(toFile: modeFile, atomically: true, encoding: .utf8)
        try? fm.removeItem(atPath: rawStyleOverrideFile)
        print("mode → \(mode) (debug override cleared)")
    }
case "style":
    if args.count <= 2 {
        let raw = readTrimmed(magsafeStyleFile) ?? defaultMagsafeStyle
        print("DEBUG MagSafe style: \(validMagsafeStyles.contains(raw) ? raw : defaultMagsafeStyle)  override=\(fm.fileExists(atPath: rawStyleOverrideFile))")
        print("choices: clear \(validMagsafeStyles.sorted().joined(separator: " "))")
    } else {
        let style = args[2]
        if style == "clear" {
            try? fm.removeItem(atPath: rawStyleOverrideFile)
            print("DEBUG MagSafe override cleared")
        } else {
            guard validMagsafeStyles.contains(style) else {
                print("unknown style \(style); choices: \(validMagsafeStyles.sorted().joined(separator: " "))"); exit(2)
            }
            try? fm.createDirectory(atPath: stateDir, withIntermediateDirectories: true)
            try? (style + "\n").write(toFile: magsafeStyleFile, atomically: true, encoding: .utf8)
            fm.createFile(atPath: rawStyleOverrideFile, contents: nil)
            print("DEBUG MagSafe style → \(style) (temporary mode override)")
        }
    }
case "set":
    guard args.count > 2, let v = Float(args[2]) else { print("phosignal set <0-1>"); exit(2) }
    guard let kb else { print("keyboard backlight unavailable"); exit(3) }
    kb.enableAuto(false); kb.set(v); print("set \(v) -> readback \(kb.brightness)")
case "flash":
    // Asks the daemon for one completion flash with the active profile (never drives hardware directly).
    fm.createFile(atPath: stateDir + "/done", contents: nil)
    print("completion flash requested")
case "ui":
    guard args.count > 2 else {
        print("phosignal ui <show|accessibility|snapshot>"); exit(2)
    }
    switch args[2] {
    case "show":
        DistributedNotificationCenter.default().postNotificationName(
            Notification.Name("io.github.hanpuli.phosignal.show"),
            object: nil,
            userInfo: nil,
            deliverImmediately: true
        )
        print("UI show request sent")
    case "accessibility":
        DistributedNotificationCenter.default().postNotificationName(
            Notification.Name("io.github.hanpuli.phosignal.requestAccessibility"),
            object: nil,
            userInfo: nil,
            deliverImmediately: true
        )
        print("Accessibility request sent")
    case "snapshot":
        // Diagnostics: the app renders its glow windows / menu-bar icon to <state>/debug.
        let report = stateDir + "/debug/snapshot.txt"
        let before = mtime(report) ?? 0
        DistributedNotificationCenter.default().postNotificationName(
            Notification.Name("io.github.hanpuli.phosignal.snapshot"),
            object: nil,
            userInfo: nil,
            deliverImmediately: true
        )
        for _ in 0..<80 {
            Thread.sleep(forTimeInterval: 0.1)
            if let m = mtime(report), m > before, let text = readTrimmed(report) { print(text); exit(0) }
        }
        print("no snapshot from the menu-bar app (is it running?)"); exit(1)
    default:
        print("unknown UI action \(args[2]); choices: show accessibility snapshot"); exit(2)
    }
case "doctor":
    var failures: [String] = []
    print("PhoSignal doctor")
    print("state: \(stateDir)")
    if let kb {
        print("keyboard: ok ids=\(kb.ids)")
    } else {
        print("keyboard: unavailable (MagSafe-only operation remains possible)")
    }
    if fm.isExecutableFile(atPath: magsafeBin) {
        let p = Process()
        let pipe = Pipe()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/sudo")
        p.arguments = ["-n", magsafeBin, "read"]
        p.standardOutput = pipe
        p.standardError = pipe
        do {
            defer { closePipe(pipe) }
            try p.run(); p.waitUntilExit()
            let text = String(data: pipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8)?
                .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            if p.terminationStatus == 0 { print("magsafe: ok \(text)") }
            else { print("magsafe: helper present but not authorised (\(text))"); failures.append("magsafe") }
        } catch {
            print("magsafe: helper execution failed \(error)"); failures.append("magsafe")
        }
    } else {
        print("magsafe: helper missing at \(magsafeBin)"); failures.append("magsafe")
    }
    let store = SignalProfiles.load()
    print("profiles: ok version=\(store.version) revision=\(store.revision) mode=\(readTrimmed(modeFile) ?? defaultMode)")
    let vis = Visibility(); vis.refresh(now: Date().timeIntervalSince1970)
    print("visibility: lid \(vis.lidClosed ? "closed" : "open"), built-in display \(vis.builtInActive ? "active" : "off") (\(vis.source)); on-screen output \(store.outputs.screen)")
    let service = "gui/\(getuid())/io.github.hanpuli.phosignal.daemon"
    let lp = Process()
    let lpipe = Pipe()
    let lstderr = freshNullHandle()
    lp.executableURL = URL(fileURLWithPath: "/bin/launchctl")
    lp.arguments = ["print", service]
    lp.standardOutput = lpipe
    lp.standardError = lstderr
    var daemonRunning = false
    do {
        defer {
            closePipe(lpipe)
            try? lstderr?.close()
        }
        try lp.run(); lp.waitUntilExit()
        let text = String(data: lpipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
        daemonRunning = text.contains("state = running")
        if daemonRunning { print("daemon: running") }
        else { print("daemon: not running"); failures.append("daemon") }
    } catch {
        print("daemon: launchctl check failed"); failures.append("daemon")
    }
    if let data = fm.contents(atPath: effectiveFile),
       let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
       let updated = obj["updated"] as? Double {
        let age = Date().timeIntervalSince1970 - updated
        let counts = (obj["counts"] as? [String: Int]) ?? [:]
        print("effective state: \(obj["state"] as? String ?? "?") published \(Int(age))s ago; sessions working=\(counts["working"] ?? 0) approval=\(counts["approval"] ?? 0) done=\(counts["done"] ?? 0) idle=\(counts["idle"] ?? 0)")
        if daemonRunning && age > 10 { print("effective state: stale"); failures.append("effective-state") }
    } else if daemonRunning {
        print("effective state: missing"); failures.append("effective-state")
    }
    let uiLog = stateDir + "/ui.log"
    if let text = try? String(contentsOfFile: uiLog, encoding: .utf8),
       let line = text.split(separator: "\n").last(where: { $0.contains("accessibility trusted=") }) {
        print("ui accessibility (last app launch): \(line.contains("trusted=true") ? "granted" : "NOT granted — ChatGPT detection is off")")
    }
    if failures.isEmpty { print("doctor: PASS") }
    else { print("doctor: FAIL [\(failures.joined(separator: ","))]"); exit(1) }
case "profiles":
    if args.count > 2, args[2] == "init" {
        if fm.fileExists(atPath: signalProfileStoreFile) {
            let existing = SignalProfiles.load()
            print("profiles already exist revision=\(existing.revision)")
        } else {
            do {
                let saved = try SignalProfiles.save(SignalProfiles.defaultStore())
                print("profiles initialised revision=\(saved.revision) custom=\(saved.activeCustomPreset)")
            } catch {
                print("profiles init failed: \(error)"); exit(1)
            }
        }
    } else {
        let store = SignalProfiles.load()
        let changed = signalBuiltInModeIDs.filter { SignalProfiles.isCustomized($0, store: store) }
        print("profiles revision=\(store.revision) version=\(store.version) file=\(signalProfileStoreFile)")
        print("built-ins customized: \(changed.isEmpty ? "none" : changed.joined(separator: ","))")
        print("custom active=\(store.activeCustomPreset) count=\(store.customPresets.count)")
    }
case "preview":
    guard args.count >= 4 else {
        print("phosignal preview <mode> <default|chatgpt|codex|claude|other|concurrent> [seconds]"); exit(2)
    }
    let mode = args[2]
    let source = args[3]
    guard validModes.contains(mode), previewSources.contains(source) else {
        print("invalid preview arguments"); exit(2)
    }
    let sec = args.count > 4 ? min(max(Double(args[4]) ?? 5, 0.5), 30) : 5
    try? fm.createDirectory(atPath: activeDir, withIntermediateDirectories: true)
    try? (mode + "\n").write(toFile: previewModeFile, atomically: true, encoding: .utf8)
    try? (source + "\n").write(toFile: previewSourceFile, atomically: true, encoding: .utf8)
    fm.createFile(atPath: previewMarkerFile, contents: nil)
    print("preview \(mode)/\(source) \(sec)s …")
    Thread.sleep(forTimeInterval: sec)
    try? fm.removeItem(atPath: previewMarkerFile)
    try? fm.removeItem(atPath: previewModeFile)
    try? fm.removeItem(atPath: previewSourceFile)
    print("preview finished")
case "preview-event":
    guard args.count >= 4 else {
        print("phosignal preview-event <mode> <approval|done>"); exit(2)
    }
    let mode = args[2]
    let event = args[3]
    guard validModes.contains(mode), event == "approval" || event == "done" else {
        print("invalid preview-event arguments"); exit(2)
    }
    try? fm.createDirectory(atPath: activeDir, withIntermediateDirectories: true)
    try? (mode + "\n").write(toFile: previewModeFile, atomically: true, encoding: .utf8)
    try? ("default\n").write(toFile: previewSourceFile, atomically: true, encoding: .utf8)
    fm.createFile(atPath: previewMarkerFile, contents: nil)
    Thread.sleep(forTimeInterval: 0.4)
    fm.createFile(atPath: stateDir + "/" + (event == "approval" ? "pulse" : "done"), contents: nil)
    let profile = SignalProfiles.profile(for: mode)
    let config = event == "approval" ? profile.approval : profile.done
    let cycles = profile.attention.enabled ? 2.0 : 1.0
    let pause = profile.attention.enabled ? (event == "approval" ? profile.attention.approvalPause : profile.attention.donePause) : 0
    let duration = min(max(cycles * Double(config.flashes) * (config.on + config.off) + pause + 0.8, 1.0), 16.0)
    print("preview event \(mode)/\(event) …")
    Thread.sleep(forTimeInterval: duration)
    try? fm.removeItem(atPath: previewMarkerFile)
    try? fm.removeItem(atPath: previewModeFile)
    try? fm.removeItem(atPath: previewSourceFile)
    print("event preview finished")
case "test":
    let sec = args.count > 2 ? Double(args[2]) ?? 6 : 6
    try? fm.createDirectory(atPath: activeDir, withIntermediateDirectories: true)
    fm.createFile(atPath: activeDir + "/_test", contents: nil)
    print("simulating active session for \(sec)s …"); Thread.sleep(forTimeInterval: sec)
    try? fm.removeItem(atPath: activeDir + "/_test"); fm.createFile(atPath: stateDir + "/done", contents: nil)
    print("simulation complete (current completion feedback queued)")
default:
    print("usage: phosignal daemon | status | sessions | ack | effective | doctor | lid <closed|open|auto> [seconds] | ui <show|accessibility|snapshot> | profiles [init] | preview <mode> <source> [seconds] | preview-event <mode> <approval|done> | on | off | output [keyboard|magsafe] [on|off] | mode [attention|smart|focus|agent|sprint|quiet|custom] | style [clear|adaptive|green-blink|traffic|amber-slow|amber-fast|green-breathe|amber-breathe|solid-green|solid-amber] | get | set <0-1> | flash | test [seconds]"); exit(2)
}
