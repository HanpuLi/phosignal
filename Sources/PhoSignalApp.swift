import AppKit
import ApplicationServices
import Foundation
import QuartzCore
import Darwin

private let fm = FileManager.default
private let home = fm.homeDirectoryForCurrentUser.path
private let stateDir = signalStateDir
private let modeFile = stateDir + "/mode"
private let styleFile = stateDir + "/magsafe-style"
private let rawOverrideFile = stateDir + "/raw-style-override"
private let offFile = stateDir + "/off"
private let keyboardOffFile = stateDir + "/keyboard-off"
private let magsafeOffFile = stateDir + "/magsafe-off"
private let pulseFile = stateDir + "/pulse"
private let doneFile = stateDir + "/done"
private let daemonLog = stateDir + "/daemon.log"
private let cliBin = stateDir + "/bin/phosignal"
private let loginPlist = home + "/Library/LaunchAgents/io.github.hanpuli.phosignal.ui.plist"
private let uiLog = stateDir + "/ui.log"

private let uiLogFormatter: DateFormatter = {
    let f = DateFormatter()
    f.dateFormat = "MM-dd HH:mm:ss.SSS"
    return f
}()

private func appLog(_ message: String) {
    try? fm.createDirectory(atPath: stateDir, withIntermediateDirectories: true)
    if let attrs = try? fm.attributesOfItem(atPath: uiLog), let size = attrs[.size] as? Int, size > 512 * 1024 {
        try? fm.removeItem(atPath: uiLog + ".1")
        try? fm.moveItem(atPath: uiLog, toPath: uiLog + ".1")
    }
    let line = uiLogFormatter.string(from: Date()) + " " + message + "\n"
    if !fm.fileExists(atPath: uiLog) { fm.createFile(atPath: uiLog, contents: nil) }
    if let h = FileHandle(forWritingAtPath: uiLog) {
        defer { try? h.close() }
        _ = try? h.seekToEnd()
        try? h.write(contentsOf: Data(line.utf8))
    }
}

struct SignalMode {
    let id: String
    let name: String
    let subtitle: String
    let symbol: String
}

private let signalModes: [SignalMode] = [
    .init(id: "attention", name: "Attention",
          subtitle: "Silent while agents work. Urgent on approval; done stays until you look.",
          symbol: "bell.badge.fill"),
    .init(id: "smart", name: "Smart",
          subtitle: "Battery-aware MagSafe, medium breathe, attention and done flashes.",
          symbol: "wand.and.stars"),
    .init(id: "focus", name: "Focus",
          subtitle: "Slow, gentle breathe with a low-distraction MagSafe rhythm.",
          symbol: "moon.stars.fill"),
    .init(id: "agent", name: "Agent-aware",
          subtitle: "Different MagSafe states for ChatGPT, Codex and concurrent agents.",
          symbol: "person.2.wave.2.fill"),
    .init(id: "sprint", name: "Sprint",
          subtitle: "Fast, bright breathe with stronger feedback.",
          symbol: "bolt.fill"),
    .init(id: "quiet", name: "Quiet",
          subtitle: "Low, slow breathe and minimal MagSafe flashing.",
          symbol: "speaker.slash.fill"),
    .init(id: "custom", name: "Custom",
          subtitle: "Your own presets, edited in Profile Settings.",
          symbol: "slider.horizontal.3")
]

struct RawStyle {
    let id: String
    let name: String
}

private let rawStyles: [RawStyle] = [
    .init(id: "adaptive", name: "Adaptive"),
    .init(id: "green-blink", name: "Green blink"),
    .init(id: "traffic", name: "Green ⇄ amber (0.8s)"),
    .init(id: "amber-slow", name: "Amber slow flash"),
    .init(id: "amber-fast", name: "Amber fast flash"),
    .init(id: "green-breathe", name: "Green breathe rhythm"),
    .init(id: "amber-breathe", name: "Amber breathe rhythm"),
    .init(id: "solid-green", name: "Solid green"),
    .init(id: "solid-amber", name: "Solid amber")
]

private func freshNullHandle() -> FileHandle? {
    FileHandle(forWritingAtPath: "/dev/null")
}

private func closePipe(_ pipe: Pipe) {
    try? pipe.fileHandleForReading.close()
    try? pipe.fileHandleForWriting.close()
}

@discardableResult
private func run(_ executable: String, _ args: [String], wait: Bool = true) -> String {
    let p = Process()
    p.executableURL = URL(fileURLWithPath: executable)
    p.arguments = args

    if !wait {
        let stdout = freshNullHandle()
        let stderr = freshNullHandle()
        p.standardOutput = stdout
        p.standardError = stderr
        defer {
            try? stdout?.close()
            try? stderr?.close()
        }
        do {
            try p.run()
            return ""
        } catch {
            return ""
        }
    }

    let pipe = Pipe()
    let stderr = freshNullHandle()
    p.standardOutput = pipe
    p.standardError = stderr
    defer {
        closePipe(pipe)
        try? stderr?.close()
    }

    do {
        try p.run()
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        return String(data: data, encoding: .utf8) ?? ""
    } catch {
        return ""
    }
}

private func systemImage(_ name: String, size: CGFloat = 16, weight: NSFont.Weight = .regular) -> NSImage? {
    guard let img = NSImage(systemSymbolName: name, accessibilityDescription: nil) else { return nil }
    let config = NSImage.SymbolConfiguration(pointSize: size, weight: weight)
    return img.withSymbolConfiguration(config)
}

private func templateSystemImage(_ name: String, size: CGFloat = 16, weight: NSFont.Weight = .regular) -> NSImage? {
    guard let img = systemImage(name, size: size, weight: weight)?.copy() as? NSImage else { return nil }
    img.isTemplate = true
    return img
}

private func colouredSystemImage(_ name: String, color: NSColor, size: CGFloat = 15, weight: NSFont.Weight = .semibold) -> NSImage? {
    guard let base = NSImage(systemSymbolName: name, accessibilityDescription: nil) else { return nil }
    let config = NSImage.SymbolConfiguration(pointSize: size, weight: weight)
        .applying(NSImage.SymbolConfiguration(paletteColors: [color]))
    let img = base.withSymbolConfiguration(config)
    img?.isTemplate = false
    return img
}

private func label(
    _ text: String,
    size: CGFloat,
    weight: NSFont.Weight = .regular,
    color: NSColor = .labelColor
) -> NSTextField {
    let f = NSTextField(labelWithString: text)
    f.font = NSFont.systemFont(ofSize: size, weight: weight)
    f.textColor = color
    f.lineBreakMode = .byTruncatingTail
    return f
}

private func wrappingLabel(
    _ text: String,
    size: CGFloat,
    weight: NSFont.Weight = .regular,
    color: NSColor = .labelColor,
    lines: Int = 2
) -> NSTextField {
    let f = NSTextField(wrappingLabelWithString: text)
    f.font = NSFont.systemFont(ofSize: size, weight: weight)
    f.textColor = color
    f.maximumNumberOfLines = lines
    f.lineBreakMode = .byWordWrapping
    f.cell?.wraps = true
    f.cell?.isScrollable = false
    f.setContentCompressionResistancePriority(.required, for: .vertical)
    return f
}

private func ageText(_ seconds: Double) -> String {
    let s = max(0, Int(seconds))
    if s < 60 { return "\(s)s" }
    if s < 3600 { return "\(s / 60)m" }
    return "\(s / 3600)h\(s % 3600 / 60 > 0 ? " \(s % 3600 / 60)m" : "")"
}

private func sourceName(_ source: String) -> String {
    switch source {
    case "claude": return "Claude Code"
    case "codex": return "Codex"
    case "chatgpt": return "ChatGPT"
    case "test": return "Test"
    default: return "Agent"
    }
}

// ---- Effective state published by the daemon ----

struct EffectiveVisual: Equatable {
    var kind = "none"
    var pattern = "none"
    var color = "none"
    var curve = "breathe"
    var lo = 0.0, hi = 1.0, period = 3.0
    var flashes = 1
    var on = 0.15, off = 0.15, pause = 0.0
    var screenScale = 1.0

    init() {}
    init(_ d: [String: Any]) {
        kind = d["kind"] as? String ?? "none"
        pattern = d["pattern"] as? String ?? "none"
        color = d["color"] as? String ?? "none"
        curve = d["curve"] as? String ?? "breathe"
        lo = d["lo"] as? Double ?? 0
        hi = d["hi"] as? Double ?? 1
        period = d["period"] as? Double ?? 3
        flashes = d["flashes"] as? Int ?? 1
        on = d["on"] as? Double ?? 0.15
        off = d["off"] as? Double ?? 0.15
        pause = d["pause"] as? Double ?? 0
        screenScale = d["screenScale"] as? Double ?? 1
    }
    var isNone: Bool { pattern == "none" }
}

struct EffectiveSession {
    var id: String
    var source: String
    var project: String
    var state: String
    var since: Double
    var acked: Bool
    var expired: Bool
    var stale: Bool
    var pending: Bool
}

struct ScreenSettings: Equatable {
    var active = false
    var edge = "top"
    var thickness = 8.0
    var intensity = 0.75
    var displays = "main"
}

struct EffectiveState {
    var state = "idle"
    var mode = "smart"
    var attention = false
    var visual = EffectiveVisual()
    var screen = ScreenSettings()
    var menuBarState = true
    var sessions: [EffectiveSession] = []
    var lidClosed = false
    var keyboardVisible = true
    var lidSource = "iokit"
    var keyboardReason = ""
    var updated = 0.0
    var daemonPid: Int32 = 0

    var fresh: Bool { Date().timeIntervalSince1970 - updated < 8 }
    var pendingCount: Int { sessions.filter { $0.pending }.count }

    static func read() -> EffectiveState? {
        guard let data = fm.contents(atPath: signalEffectiveStateFile),
              let d = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
        var e = EffectiveState()
        e.state = d["state"] as? String ?? "idle"
        e.mode = d["mode"] as? String ?? "smart"
        e.attention = d["attention"] as? Bool ?? false
        e.visual = EffectiveVisual(d["visual"] as? [String: Any] ?? [:])
        e.updated = d["updated"] as? Double ?? 0
        e.daemonPid = Int32(truncatingIfNeeded: d["pid"] as? Int ?? 0)
        if let ch = d["channels"] as? [String: Any] {
            if let s = ch["screen"] as? [String: Any] {
                e.screen = ScreenSettings(
                    active: s["active"] as? Bool ?? false,
                    edge: s["edge"] as? String ?? "top",
                    thickness: s["thickness"] as? Double ?? 8,
                    intensity: s["intensity"] as? Double ?? 0.75,
                    displays: s["displays"] as? String ?? "main"
                )
            }
            e.menuBarState = (ch["menuBar"] as? [String: Any])?["state"] as? Bool ?? true
            e.keyboardReason = (ch["keyboard"] as? [String: Any])?["reason"] as? String ?? ""
        }
        if let lid = d["lid"] as? [String: Any] {
            e.lidClosed = lid["closed"] as? Bool ?? false
            e.keyboardVisible = lid["keyboardVisible"] as? Bool ?? true
            e.lidSource = lid["source"] as? String ?? "iokit"
        }
        e.sessions = (d["sessions"] as? [[String: Any]] ?? []).map { s in
            EffectiveSession(
                id: s["id"] as? String ?? "",
                source: s["source"] as? String ?? "other",
                project: s["project"] as? String ?? "",
                state: s["state"] as? String ?? "idle",
                since: s["since"] as? Double ?? 0,
                acked: s["acked"] as? Bool ?? false,
                expired: s["expired"] as? Bool ?? false,
                stale: s["stale"] as? Bool ?? false,
                pending: s["pending"] as? Bool ?? false
            )
        }
        return e
    }
}

// Watches the state directory (atomic renames of effective.json) with a 1s safety poll.
final class EffectiveStateWatcher {
    private var source: DispatchSourceFileSystemObject?
    private var timer: Timer?
    private var lastMtime: Date?
    private(set) var current: EffectiveState?
    var onChange: ((EffectiveState?) -> Void)?

    func start() {
        try? fm.createDirectory(atPath: stateDir, withIntermediateDirectories: true)
        let fd = open(stateDir, O_EVTONLY)
        if fd >= 0 {
            let src = DispatchSource.makeFileSystemObjectSource(fileDescriptor: fd, eventMask: [.write, .rename, .delete], queue: .main)
            src.setEventHandler { [weak self] in self?.reload(force: false) }
            src.setCancelHandler { close(fd) }
            src.resume()
            source = src
        }
        timer = Timer.scheduledTimer(withTimeInterval: 1.0, repeats: true) { [weak self] _ in self?.reload(force: false) }
        reload(force: true)
    }

    func reload(force: Bool) {
        let attrs = try? fm.attributesOfItem(atPath: signalEffectiveStateFile)
        let m = attrs?[.modificationDate] as? Date
        // Heartbeats also matter for staleness, so re-notify at least once a second.
        if !force, m == lastMtime, let c = current, c.fresh { return }
        lastMtime = m
        current = EffectiveState.read()
        onChange?(current)
    }
}

// ---- On-screen edge glow ----

private func glowColor(_ name: String) -> NSColor {
    switch name {
    case "amber": return .systemOrange
    case "green": return .systemGreen
    case "blue": return .systemBlue
    default: return .white
    }
}

final class GlowWindow: NSWindow {
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
}

final class GlowView: NSView {
    let gradient = CAGradientLayer()
    var edge = "top" { didSet { updateDirection() } }

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layer = CALayer()
        layer?.addSublayer(gradient)
        gradient.frame = bounds
        updateDirection()
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func layout() {
        super.layout()
        CATransaction.begin(); CATransaction.setDisableActions(true)
        gradient.frame = bounds
        CATransaction.commit()
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        let scale = window?.backingScaleFactor ?? 2
        layer?.contentsScale = scale
        gradient.contentsScale = scale
    }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    private func updateDirection() {
        // Layer space is not flipped: (0,0) is bottom-left. The bright side faces the screen edge.
        switch edge {
        case "bottom": gradient.startPoint = CGPoint(x: 0.5, y: 0); gradient.endPoint = CGPoint(x: 0.5, y: 1)
        case "left": gradient.startPoint = CGPoint(x: 0, y: 0.5); gradient.endPoint = CGPoint(x: 1, y: 0.5)
        case "right": gradient.startPoint = CGPoint(x: 1, y: 0.5); gradient.endPoint = CGPoint(x: 0, y: 0.5)
        default: gradient.startPoint = CGPoint(x: 0.5, y: 1); gradient.endPoint = CGPoint(x: 0.5, y: 0)
        }
    }

    func setColor(_ color: NSColor) {
        let c = color.usingColorSpace(.sRGB) ?? color
        gradient.colors = [c.withAlphaComponent(1).cgColor, c.withAlphaComponent(0.55).cgColor, c.withAlphaComponent(0).cgColor]
        gradient.locations = [0, 0.35, 1]
    }
}

final class EdgeGlowController {
    private var windows: [GlowWindow] = []
    private var layoutKey = ""
    private var visualKey = ""
    private var shown = false
    private var testUntil: Date?

    init() {
        NotificationCenter.default.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification, object: nil, queue: .main
        ) { [weak self] _ in
            appLog("screen parameters changed (\(NSScreen.screens.count) screens); rebuilding glow")
            self?.layoutKey = ""
            self?.refreshLast()
        }
    }

    private var last: (EffectiveVisual, ScreenSettings, Bool)?

    private func refreshLast() {
        guard let last else { return }
        apply(visual: last.0, screen: last.1, wanted: last.2)
    }

    func update(_ state: EffectiveState?) {
        if let until = testUntil, Date() < until { return }
        testUntil = nil
        guard let state, state.fresh, state.state != "paused" else {
            apply(visual: EffectiveVisual(), screen: state?.screen ?? ScreenSettings(), wanted: false)
            return
        }
        apply(visual: state.visual, screen: state.screen, wanted: state.screen.active && !state.visual.isNone)
    }

    // Local preview from Profile Settings; independent of the daemon and of lid state.
    func test(_ visual: EffectiveVisual, screen: ScreenSettings, seconds: Double) {
        testUntil = Date().addingTimeInterval(seconds)
        apply(visual: visual, screen: screen, wanted: true)
        DispatchQueue.main.asyncAfter(deadline: .now() + seconds + 0.05) { [weak self] in
            guard let self, let until = self.testUntil, Date() >= until else { return }
            self.testUntil = nil
            self.apply(visual: EffectiveVisual(), screen: screen, wanted: false)
        }
    }

    private func targetScreens(_ displays: String) -> [NSScreen] {
        let screens = NSScreen.screens
        if displays == "all" { return screens }
        return screens.first.map { [$0] } ?? []
    }

    private func frames(for screen: NSScreen, edge: String, thickness: CGFloat) -> [(String, NSRect)] {
        let f = screen.frame
        let t = max(2, min(thickness, min(f.width, f.height) / 4))
        let top = ("top", NSRect(x: f.minX, y: f.maxY - t, width: f.width, height: t))
        let bottom = ("bottom", NSRect(x: f.minX, y: f.minY, width: f.width, height: t))
        let left = ("left", NSRect(x: f.minX, y: f.minY, width: t, height: f.height))
        let right = ("right", NSRect(x: f.maxX - t, y: f.minY, width: t, height: f.height))
        switch edge {
        case "bottom": return [bottom]
        case "left": return [left]
        case "right": return [right]
        case "all": return [top, bottom, left, right]
        default: return [top]
        }
    }

    private func rebuild(_ screen: ScreenSettings) {
        for w in windows { w.orderOut(nil); w.close() }
        windows.removeAll()
        shown = false
        for s in targetScreens(screen.displays) {
            for (edge, frame) in frames(for: s, edge: screen.edge, thickness: CGFloat(screen.thickness)) {
                let w = GlowWindow(contentRect: frame, styleMask: [.borderless], backing: .buffered, defer: false)
                w.isOpaque = false
                w.backgroundColor = .clear
                w.hasShadow = false
                w.ignoresMouseEvents = true
                w.isReleasedWhenClosed = false
                w.animationBehavior = .none
                w.level = .statusBar
                w.collectionBehavior = [.canJoinAllSpaces, .stationary, .fullScreenAuxiliary, .ignoresCycle]
                let view = GlowView(frame: NSRect(origin: .zero, size: frame.size))
                view.edge = edge
                w.contentView = view
                w.setFrame(frame, display: false)
                windows.append(w)
            }
        }
        let desc = NSScreen.screens.map { "\(Int($0.frame.width))x\(Int($0.frame.height))@\($0.backingScaleFactor)" }.joined(separator: ",")
        appLog("glow windows built: \(windows.count) (edge=\(screen.edge) displays=\(screen.displays) screens=\(desc))")
        visualKey = ""
    }

    // Diagnostics (`phosignal ui snapshot`): render each glow window's layers to PNG and report
    // what is on screen. The app can always read its own layers; no Screen Recording permission.
    // Presentation values only advance while the run loop turns, so sample with a timer.
    func snapshot(to dir: String, completion: @escaping ([String]) -> Void) {
        var samples: [[String]] = Array(repeating: [], count: windows.count)
        var ticks = 0
        Timer.scheduledTimer(withTimeInterval: 0.1, repeats: true) { [weak self] timer in
            guard let self else { timer.invalidate(); return }
            for (i, w) in self.windows.enumerated() where i < samples.count {
                if let view = w.contentView as? GlowView {
                    samples[i].append(String(format: "%.2f", view.gradient.presentation()?.opacity ?? view.gradient.opacity))
                }
            }
            ticks += 1
            if ticks >= 36 {
                timer.invalidate()
                completion(self.describe(to: dir, samples: samples))
            }
        }
    }

    private func describe(to dir: String, samples allSamples: [[String]]) -> [String] {
        var lines: [String] = []
        for (i, w) in windows.enumerated() {
            guard let view = w.contentView as? GlowView else { continue }
            let scale = w.backingScaleFactor
            let width = Int(view.bounds.width * scale), height = Int(view.bounds.height * scale)
            let samples = i < allSamples.count ? allSamples[i] : []
            if width > 0, height > 0,
               let ctx = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                                   space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                   bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) {
                ctx.scaleBy(x: scale, y: scale)
                let saved = view.gradient.opacity
                view.gradient.opacity = 1
                view.gradient.render(in: ctx)
                view.gradient.opacity = saved
                if let img = ctx.makeImage() {
                    let rep = NSBitmapImageRep(cgImage: img)
                    let path = dir + "/glow-\(i).png"
                    try? rep.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: path))
                    func px(_ x: Int, _ y: Int) -> String {
                        guard let c = rep.colorAt(x: x, y: y) else { return "?" }
                        return String(format: "rgba(%.2f,%.2f,%.2f,%.2f)", c.redComponent, c.greenComponent, c.blueComponent, c.alphaComponent)
                    }
                    let midX = rep.pixelsWide / 2
                    lines.append("glow window \(i) edge=\(view.edge) frame=\(NSStringFromRect(w.frame)) level=\(w.level.rawValue) visible=\(w.isVisible) occluded=\(!w.occlusionState.contains(.visible)) ignoresMouse=\(w.ignoresMouseEvents) canBecomeKey=\(w.canBecomeKey) image=\(path) \(rep.pixelsWide)x\(rep.pixelsHigh) row0=\(px(midX, 0)) rowMid=\(px(midX, rep.pixelsHigh / 2)) rowLast=\(px(midX, rep.pixelsHigh - 1)) opacity samples=\(samples.joined(separator: ","))")
                }
            }
        }
        if windows.isEmpty || !shown { lines.append("glow: not shown (\(windows.count) window(s) built)") }
        return lines
    }

    private func animation(for v: EffectiveVisual, intensity: Double) -> (Double, CAAnimation?) {
        let peak = max(0.05, min(1, intensity * v.screenScale))
        switch v.pattern {
        case "group":
            let cycle = max(0.1, Double(v.flashes) * (v.on + v.off) + v.pause)
            // Discrete keyframes: values[i] holds from keyTimes[i] to keyTimes[i+1] (one more key time).
            var values: [Double] = []
            var times: [Double] = [0]
            var t = 0.0
            for i in 0..<max(1, v.flashes) {
                values.append(peak); t += v.on; times.append(t / cycle)
                values.append(peak * 0.06); t += v.off + (i == max(1, v.flashes) - 1 ? v.pause : 0)
                times.append(min(1, t / cycle))
            }
            times[times.count - 1] = 1
            let a = CAKeyframeAnimation(keyPath: "opacity")
            a.values = values
            a.keyTimes = times.map { NSNumber(value: min(1, $0)) }
            a.calculationMode = .discrete
            a.duration = cycle
            a.repeatCount = .infinity
            return (peak, a)
        case "breathe":
            if v.curve == "steady" { return (peak, nil) }
            let lo = peak * max(0.12, min(0.9, v.lo))
            let hi = peak * max(0.35, v.hi)
            let a = CABasicAnimation(keyPath: "opacity")
            a.fromValue = lo
            a.toValue = hi
            a.duration = max(0.3, v.period / 2)
            a.autoreverses = true
            a.repeatCount = .infinity
            a.timingFunction = CAMediaTimingFunction(name: v.curve == "triangle" ? .linear : .easeInEaseOut)
            return (hi, a)
        default:
            return (0, nil)
        }
    }

    private func apply(visual: EffectiveVisual, screen: ScreenSettings, wanted: Bool) {
        last = (visual, screen, wanted)
        guard wanted, !visual.isNone else {
            if shown {
                for w in windows { w.orderOut(nil) }
                shown = false
                appLog("glow hidden")
            }
            return
        }
        let lk = "\(screen.edge)|\(screen.thickness)|\(screen.displays)|" +
            NSScreen.screens.map { "\($0.frame)\($0.backingScaleFactor)" }.joined()
        if lk != layoutKey || windows.isEmpty {
            layoutKey = lk
            rebuild(screen)
        }
        let vk = "\(visual)|\(screen.intensity)"
        if vk != visualKey {
            visualKey = vk
            let (base, anim) = animation(for: visual, intensity: screen.intensity)
            for w in windows {
                guard let view = w.contentView as? GlowView else { continue }
                view.setColor(glowColor(visual.color))
                view.gradient.removeAllAnimations()
                view.gradient.opacity = Float(base)
                if let anim { view.gradient.add(anim, forKey: "glow") }
            }
            appLog("glow \(visual.kind) pattern=\(visual.pattern) color=\(visual.color)")
        }
        if !shown {
            // The login agent starts the app with `open -gj` (hidden); a hidden app's windows never appear.
            if NSApp.isHidden { NSApp.unhideWithoutActivation() }
            for w in windows { w.orderFrontRegardless() }
            shown = true
            appLog("glow shown on \(windows.count) window(s)")
            DispatchQueue.main.asyncAfter(deadline: .now() + 1) { [weak self] in
                guard let self, self.shown else { return }
                let visible = self.windows.filter { $0.isVisible && $0.occlusionState.contains(.visible) }.count
                appLog("glow check: \(visible)/\(self.windows.count) window(s) visible, app hidden=\(NSApp.isHidden)")
            }
        }
    }
}

// ---- Popover UI ----

final class CardHitButton: NSButton {
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}

final class ModeButton: NSControl {
    let modeID: String
    private let iconView = NSImageView()
    private let titleField = NSTextField(labelWithString: "")
    private let subtitleField = NSTextField(wrappingLabelWithString: "")
    private let checkView = NSImageView()
    private let hitButton = CardHitButton(title: "", target: nil, action: nil)
    private var selectedState = false

    init(mode: SignalMode, target: AnyObject?, action: Selector?) {
        modeID = mode.id
        super.init(frame: .zero)

        self.target = target
        self.action = action
        focusRingType = .none
        wantsLayer = true
        translatesAutoresizingMaskIntoConstraints = false
        heightAnchor.constraint(equalToConstant: 58).isActive = true

        layer?.cornerRadius = 9
        layer?.cornerCurve = .continuous
        layer?.borderWidth = 1

        iconView.image = systemImage(mode.symbol, size: 15, weight: .semibold)
        iconView.imageScaling = .scaleProportionallyDown
        iconView.translatesAutoresizingMaskIntoConstraints = false

        titleField.stringValue = mode.name
        titleField.font = NSFont.systemFont(ofSize: 12.5, weight: .semibold)
        titleField.textColor = .labelColor
        titleField.lineBreakMode = .byClipping
        titleField.maximumNumberOfLines = 1

        subtitleField.stringValue = mode.subtitle
        subtitleField.font = NSFont.systemFont(ofSize: 9.5)
        subtitleField.textColor = .secondaryLabelColor
        subtitleField.maximumNumberOfLines = 2
        subtitleField.lineBreakMode = .byTruncatingTail
        subtitleField.cell?.wraps = true
        subtitleField.cell?.truncatesLastVisibleLine = true
        subtitleField.cell?.isScrollable = false
        subtitleField.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        let textStack = NSStackView(views: [titleField, subtitleField])
        textStack.orientation = .vertical
        textStack.alignment = .leading
        textStack.spacing = 2
        textStack.translatesAutoresizingMaskIntoConstraints = false

        checkView.image = systemImage("checkmark.circle.fill", size: 13, weight: .semibold)
        checkView.imageScaling = .scaleProportionallyDown
        checkView.translatesAutoresizingMaskIntoConstraints = false

        hitButton.isBordered = false
        hitButton.focusRingType = .none
        hitButton.setButtonType(.momentaryChange)
        hitButton.target = self
        hitButton.action = #selector(hitPressed(_:))
        hitButton.translatesAutoresizingMaskIntoConstraints = false
        hitButton.toolTip = mode.subtitle

        addSubview(iconView)
        addSubview(textStack)
        addSubview(checkView)
        addSubview(hitButton, positioned: .above, relativeTo: nil)

        NSLayoutConstraint.activate([
            iconView.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 10),
            iconView.topAnchor.constraint(equalTo: topAnchor, constant: 9),
            iconView.widthAnchor.constraint(equalToConstant: 18),
            iconView.heightAnchor.constraint(equalToConstant: 18),

            textStack.leadingAnchor.constraint(equalTo: iconView.trailingAnchor, constant: 7),
            textStack.topAnchor.constraint(equalTo: topAnchor, constant: 8),
            textStack.bottomAnchor.constraint(lessThanOrEqualTo: bottomAnchor, constant: -6),
            textStack.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -8),
            subtitleField.widthAnchor.constraint(equalTo: textStack.widthAnchor),

            checkView.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -8),
            checkView.topAnchor.constraint(equalTo: topAnchor, constant: 8),
            checkView.widthAnchor.constraint(equalToConstant: 14),
            checkView.heightAnchor.constraint(equalToConstant: 14),

            hitButton.leadingAnchor.constraint(equalTo: leadingAnchor),
            hitButton.trailingAnchor.constraint(equalTo: trailingAnchor),
            hitButton.topAnchor.constraint(equalTo: topAnchor),
            hitButton.bottomAnchor.constraint(equalTo: bottomAnchor)
        ])

        setAccessibilityRole(.button)
        setAccessibilityLabel(mode.name)
        setAccessibilityHelp(mode.subtitle)
        updateSelected(false)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    @objc private func hitPressed(_ sender: NSButton) {
        appLog("mode card click: \(modeID)")
        _ = sendAction(action, to: target)
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        updateCardColors()
    }

    private func updateCardColors() {
        let accent = NSColor.controlAccentColor
        let base = selectedState
            ? accent.withAlphaComponent(0.24)
            : NSColor.labelColor.withAlphaComponent(0.035)
        let border = selectedState
            ? accent.withAlphaComponent(0.38)
            : NSColor.separatorColor.withAlphaComponent(0.16)

        layer?.backgroundColor = base.cgColor
        layer?.borderColor = border.cgColor
    }

    func updateSelected(_ selected: Bool) {
        selectedState = selected
        iconView.contentTintColor = selected ? .controlAccentColor : .secondaryLabelColor
        checkView.contentTintColor = .controlAccentColor
        checkView.isHidden = !selected
        updateCardColors()
    }
}

final class DebugPanelController: NSViewController {
    private var overrideLabel = label("", size: 11, weight: .medium, color: .secondaryLabelColor)
    private var rawButtons: [NSButton] = []
    private var timer: Timer?

    override func loadView() {
        let root = NSView(frame: NSRect(x: 0, y: 0, width: 470, height: 475))
        view = root

        let stack = NSStackView()
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 12
        stack.edgeInsets = NSEdgeInsets(top: 18, left: 18, bottom: 18, right: 18)
        stack.translatesAutoresizingMaskIntoConstraints = false
        root.addSubview(stack)

        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            stack.topAnchor.constraint(equalTo: root.topAnchor),
            stack.bottomAnchor.constraint(equalTo: root.bottomAnchor)
        ])

        stack.addArrangedSubview(label("Diagnostics & raw LED states", size: 17, weight: .semibold))
        let explain = wrappingLabel(
            "These controls temporarily override the active profile for low-level MagSafe visual testing. Selecting any normal profile clears the override.",
            size: 11,
            color: .secondaryLabelColor,
            lines: 3
        )
        stack.addArrangedSubview(explain)
        explain.widthAnchor.constraint(equalTo: stack.widthAnchor, constant: -36).isActive = true

        stack.addArrangedSubview(overrideLabel)

        let grid = NSGridView()
        grid.columnSpacing = 8
        grid.rowSpacing = 8
        for rowStart in stride(from: 0, to: rawStyles.count, by: 3) {
            var row: [NSView] = []
            for offset in 0..<3 {
                let index = rowStart + offset
                if index < rawStyles.count {
                    let raw = rawStyles[index]
                    let b = NSButton(title: raw.name, target: self, action: #selector(rawStylePressed(_:)))
                    b.bezelStyle = .rounded
                    b.controlSize = .regular
                    b.identifier = NSUserInterfaceItemIdentifier(raw.id)
                    b.widthAnchor.constraint(equalToConstant: 136).isActive = true
                    b.heightAnchor.constraint(equalToConstant: 34).isActive = true
                    rawButtons.append(b)
                    row.append(b)
                } else {
                    let empty = NSView()
                    empty.widthAnchor.constraint(equalToConstant: 136).isActive = true
                    row.append(empty)
                }
            }
            grid.addRow(with: row)
        }
        stack.addArrangedSubview(grid)

        let clear = NSButton(title: "Clear raw LED override", target: self, action: #selector(clearOverride))
        clear.bezelStyle = .rounded
        stack.addArrangedSubview(clear)

        stack.addArrangedSubview(separator())

        stack.addArrangedSubview(label("Event previews", size: 13, weight: .semibold))
        let previewRow = NSStackView()
        previewRow.orientation = .horizontal
        previewRow.spacing = 8
        previewRow.addArrangedSubview(actionButton("Attention", "exclamationmark.bubble.fill", #selector(previewApproval)))
        previewRow.addArrangedSubview(actionButton("Done", "checkmark.circle.fill", #selector(previewDone)))
        previewRow.addArrangedSubview(actionButton("4s active preview", "keyboard", #selector(previewWork)))
        stack.addArrangedSubview(previewRow)

        stack.addArrangedSubview(separator())

        let tools = NSStackView()
        tools.orientation = .horizontal
        tools.spacing = 8
        tools.addArrangedSubview(actionButton("State folder", "folder", #selector(openStateDir)))
        tools.addArrangedSubview(actionButton("Daemon log", "doc.text", #selector(openDaemonLog)))
        tools.addArrangedSubview(actionButton("UI log", "doc.text.magnifyingglass", #selector(openUILog)))
        stack.addArrangedSubview(tools)
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        refresh()
        timer = Timer.scheduledTimer(withTimeInterval: 1.0, repeats: true) { [weak self] _ in self?.refresh() }
    }

    deinit { timer?.invalidate() }

    private func separator() -> NSBox {
        let b = NSBox()
        b.boxType = .separator
        b.widthAnchor.constraint(equalToConstant: 434).isActive = true
        return b
    }

    private func actionButton(_ title: String, _ symbol: String, _ action: Selector) -> NSButton {
        let b = NSButton(title: title, target: self, action: action)
        b.bezelStyle = .rounded
        b.image = systemImage(symbol, size: 12, weight: .medium)
        b.imagePosition = .imageLeading
        return b
    }

    func refresh() {
        let overridden = fm.fileExists(atPath: rawOverrideFile)
        let raw = ((try? String(contentsOfFile: styleFile, encoding: .utf8)) ?? "adaptive")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        overrideLabel.stringValue = overridden ? "Debug override: \(raw)" : "No debug override"
        for b in rawButtons {
            let selected = overridden && b.identifier?.rawValue == raw
            b.state = selected ? .on : .off
        }
    }

    @objc private func rawStylePressed(_ sender: NSButton) {
        guard let id = sender.identifier?.rawValue else { return }
        _ = run(cliBin, ["style", id])
        refresh()
    }

    @objc private func clearOverride() {
        _ = run(cliBin, ["style", "clear"])
        refresh()
    }

    @objc private func previewApproval() {
        fm.createFile(atPath: pulseFile, contents: Data())
    }

    @objc private func previewDone() {
        fm.createFile(atPath: doneFile, contents: Data())
    }

    @objc private func previewWork() {
        _ = run(cliBin, ["test", "4"], wait: false)
    }

    @objc private func openStateDir() {
        NSWorkspace.shared.open(URL(fileURLWithPath: stateDir))
    }

    @objc private func openDaemonLog() {
        NSWorkspace.shared.open(URL(fileURLWithPath: daemonLog))
    }

    @objc private func openUILog() {
        NSWorkspace.shared.open(URL(fileURLWithPath: uiLog))
    }
}

final class SessionRowView: NSStackView {
    init(_ s: EffectiveSession, now: Double) {
        super.init(frame: .zero)
        orientation = .horizontal
        alignment = .centerY
        spacing = 8
        translatesAutoresizingMaskIntoConstraints = false

        // Fixed column widths (sum 378 + 3×8 spacing = 402, the list's inner width) keep rows aligned.
        let source = label(sourceName(s.source), size: 11, weight: .medium)
        source.widthAnchor.constraint(equalToConstant: 80).isActive = true
        let project = label(s.project.isEmpty ? "—" : s.project, size: 11, color: .secondaryLabelColor)
        project.widthAnchor.constraint(equalToConstant: 138).isActive = true
        project.toolTip = s.project

        let (text, color, weight) = SessionRowView.describe(s)
        let state = label(text, size: 11, weight: weight, color: color)
        state.alignment = .right
        state.widthAnchor.constraint(equalToConstant: 118).isActive = true
        let age = label(ageText(now - s.since), size: 10.5, color: .tertiaryLabelColor)
        age.alignment = .right
        age.widthAnchor.constraint(equalToConstant: 42).isActive = true

        addArrangedSubview(source)
        addArrangedSubview(project)
        addArrangedSubview(state)
        addArrangedSubview(age)
        heightAnchor.constraint(equalToConstant: 18).isActive = true
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    static func describe(_ s: EffectiveSession) -> (String, NSColor, NSFont.Weight) {
        switch s.state {
        case "approval":
            return s.acked ? ("Approval · seen", .secondaryLabelColor, .regular) : ("Needs approval", .systemOrange, .semibold)
        case "done":
            if s.acked { return ("Done · seen", .secondaryLabelColor, .regular) }
            if s.expired { return ("Done · timed out", .secondaryLabelColor, .regular) }
            return ("Done · waiting", .systemGreen, .semibold)
        case "working":
            return ("Working", .labelColor, .regular)
        default:
            return (s.stale ? "Idle (no activity)" : "Idle", .tertiaryLabelColor, .regular)
        }
    }

    static func sortKey(_ s: EffectiveSession) -> Int {
        if s.pending { return s.state == "approval" ? 0 : 1 }
        switch s.state {
        case "working": return 2
        case "approval", "done": return 3
        default: return 4
        }
    }
}

private let screenModeOptions: [(id: String, name: String)] = [
    ("auto", "Auto"), ("always", "Always"), ("off", "Off")
]

final class PanelController: NSViewController {
    private var statusIcon = NSImageView()
    private var statusTitle = label("Idle", size: 17, weight: .semibold)
    private var statusSubtitle = label("Waiting for agents", size: 11.5, color: .secondaryLabelColor)
    private var batteryLabel = label("—", size: 17, weight: .semibold)
    private var batterySub = label("Battery", size: 10.5, color: .secondaryLabelColor)
    private var enabledSwitch = NSSwitch()
    private var keyboardSwitch = NSSwitch()
    private var magsafeSwitch = NSSwitch()
    private var screenPopup = NSPopUpButton()
    private var visibilityLabel = label("", size: 10.5, color: .secondaryLabelColor)
    private var sessionsHeader = label("Sessions", size: 12.5, weight: .semibold)
    private var sessionsSummary = label("", size: 10.5, color: .secondaryLabelColor)
    private var ackButton = NSButton()
    private var sessionsStack = NSStackView()
    private var currentModeLabel = label("", size: 10.5, color: .secondaryLabelColor)
    private var modeDetailLabel = wrappingLabel("", size: 10.5, color: .secondaryLabelColor, lines: 1)
    private var accessibilityLabel = label("", size: 10.5, color: .secondaryLabelColor)
    private var loginSwitch = NSSwitch()
    private var modeButtons: [ModeButton] = []
    private var timer: Timer?
    private var batteryPercent = 0
    private var batteryCharged = false
    private var batteryOnAC = false
    private var selectedMode = "smart"
    private var lastBatteryRefresh = Date.distantPast
    private var lastDaemonHealthRefresh = Date.distantPast
    private var launchctlRunning = true
    private var lastSessionsKey = ""

    var effective: EffectiveState?
    var onStatusChange: ((EffectiveState?, Bool, Bool) -> Void)?
    var onDebugRequested: (() -> Void)?
    var onSettingsRequested: ((String) -> Void)?
    var onAccessibilityRequested: (() -> Void)?
    var onAcknowledge: (() -> Void)?

    static let maxSessionRows = 6

    override func loadView() {
        let root = NSView()
        root.translatesAutoresizingMaskIntoConstraints = false
        view = root

        let content = NSStackView()
        content.orientation = .vertical
        content.alignment = .leading
        content.spacing = 9
        content.edgeInsets = NSEdgeInsets(top: 15, left: 16, bottom: 13, right: 16)
        content.translatesAutoresizingMaskIntoConstraints = false
        root.addSubview(content)

        NSLayoutConstraint.activate([
            content.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            content.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            content.topAnchor.constraint(equalTo: root.topAnchor),
            content.bottomAnchor.constraint(equalTo: root.bottomAnchor),
            root.widthAnchor.constraint(equalToConstant: 452)
        ])

        func fullWidth(_ v: NSView) {
            content.addArrangedSubview(v)
            v.widthAnchor.constraint(equalTo: content.widthAnchor, constant: -32).isActive = true
        }

        fullWidth(makeHeader())

        // Master switch
        let masterRow = NSStackView()
        masterRow.orientation = .horizontal
        masterRow.alignment = .centerY
        masterRow.spacing = 10
        let masterText = NSStackView()
        masterText.orientation = .vertical
        masterText.alignment = .leading
        masterText.spacing = 2
        masterText.addArrangedSubview(label("PhoSignal", size: 13.5, weight: .semibold))
        masterText.addArrangedSubview(label("Physical + on-screen status for ChatGPT / Codex / Claude Code", size: 10.5, color: .secondaryLabelColor))
        enabledSwitch.target = self
        enabledSwitch.action = #selector(toggleEnabled)
        masterRow.addArrangedSubview(masterText)
        masterRow.addArrangedSubview(NSView())
        masterRow.addArrangedSubview(enabledSwitch)
        fullWidth(masterRow)

        // Sessions
        let sessionsTop = NSStackView()
        sessionsTop.orientation = .horizontal
        sessionsTop.alignment = .firstBaseline
        sessionsTop.spacing = 8
        sessionsTop.addArrangedSubview(sessionsHeader)
        sessionsTop.addArrangedSubview(sessionsSummary)
        sessionsTop.addArrangedSubview(NSView())
        ackButton = NSButton(title: "Acknowledge all", target: self, action: #selector(acknowledgeAll))
        ackButton.bezelStyle = .rounded
        ackButton.controlSize = .small
        ackButton.image = systemImage("checkmark", size: 10, weight: .semibold)
        ackButton.imagePosition = .imageLeading
        sessionsTop.addArrangedSubview(ackButton)
        fullWidth(sessionsTop)

        sessionsStack.orientation = .vertical
        sessionsStack.alignment = .leading
        sessionsStack.spacing = 3
        sessionsStack.translatesAutoresizingMaskIntoConstraints = false
        let sessionsBox = NSView()
        sessionsBox.translatesAutoresizingMaskIntoConstraints = false
        sessionsBox.wantsLayer = true
        sessionsBox.layer?.cornerRadius = 8
        sessionsBox.layer?.backgroundColor = NSColor.labelColor.withAlphaComponent(0.035).cgColor
        sessionsBox.addSubview(sessionsStack)
        NSLayoutConstraint.activate([
            sessionsStack.leadingAnchor.constraint(equalTo: sessionsBox.leadingAnchor, constant: 9),
            sessionsStack.trailingAnchor.constraint(equalTo: sessionsBox.trailingAnchor, constant: -9),
            sessionsStack.topAnchor.constraint(equalTo: sessionsBox.topAnchor, constant: 7),
            sessionsBox.heightAnchor.constraint(equalToConstant: CGFloat(PanelController.maxSessionRows) * 21 + 12)
        ])
        fullWidth(sessionsBox)

        content.addArrangedSubview(separator())

        // Outputs
        let outputRow = NSStackView()
        outputRow.orientation = .horizontal
        outputRow.alignment = .centerY
        outputRow.spacing = 6
        outputRow.addArrangedSubview(label("Outputs", size: 11.5, weight: .semibold))
        outputRow.addArrangedSubview(NSView())

        keyboardSwitch.controlSize = .small
        keyboardSwitch.target = self
        keyboardSwitch.action = #selector(toggleKeyboardOutput)
        keyboardSwitch.toolTip = "Disable keyboard control while source detection continues."
        keyboardSwitch.setAccessibilityLabel("Keyboard output")
        outputRow.addArrangedSubview(label("Keyboard", size: 10.5, color: .secondaryLabelColor))
        outputRow.addArrangedSubview(keyboardSwitch)

        magsafeSwitch.controlSize = .small
        magsafeSwitch.target = self
        magsafeSwitch.action = #selector(toggleMagsafeOutput)
        magsafeSwitch.toolTip = "Return MagSafe immediately to the system charge indicator."
        magsafeSwitch.setAccessibilityLabel("MagSafe output")
        outputRow.addArrangedSubview(label("MagSafe", size: 10.5, color: .secondaryLabelColor))
        outputRow.addArrangedSubview(magsafeSwitch)

        screenPopup.controlSize = .small
        screenPopup.font = NSFont.systemFont(ofSize: 10.5)
        screenPopup.addItems(withTitles: screenModeOptions.map { $0.name })
        screenPopup.target = self
        screenPopup.action = #selector(screenModeChanged)
        screenPopup.toolTip = "On-screen glow. Auto shows it only while the keyboard cannot be seen (lid closed)."
        screenPopup.setAccessibilityLabel("Screen output")
        outputRow.addArrangedSubview(label("Screen", size: 10.5, color: .secondaryLabelColor))
        outputRow.addArrangedSubview(screenPopup)
        fullWidth(outputRow)

        fullWidth(visibilityLabel)

        let chatgptRow = NSStackView()
        chatgptRow.orientation = .horizontal
        chatgptRow.alignment = .centerY
        chatgptRow.spacing = 8
        chatgptRow.addArrangedSubview(label("ChatGPT Desktop", size: 10.5, weight: .semibold))
        chatgptRow.addArrangedSubview(NSView())
        chatgptRow.addArrangedSubview(accessibilityLabel)
        let accessibilityButton = NSButton(title: "Accessibility…", target: self, action: #selector(requestAccessibility))
        accessibilityButton.bezelStyle = .rounded
        accessibilityButton.controlSize = .small
        chatgptRow.addArrangedSubview(accessibilityButton)
        fullWidth(chatgptRow)

        content.addArrangedSubview(separator())

        // Profiles
        let modeHeader = NSStackView()
        modeHeader.orientation = .horizontal
        modeHeader.alignment = .firstBaseline
        modeHeader.addArrangedSubview(label("Profiles", size: 13.5, weight: .semibold))
        modeHeader.addArrangedSubview(NSView())
        modeHeader.addArrangedSubview(currentModeLabel)
        fullWidth(modeHeader)
        fullWidth(modeDetailLabel)

        let grid = NSGridView()
        grid.columnSpacing = 6
        grid.rowSpacing = 6
        grid.translatesAutoresizingMaskIntoConstraints = false
        var row: [NSView] = []
        for mode in signalModes {
            let b = ModeButton(mode: mode, target: self, action: #selector(modePressed(_:)))
            b.widthAnchor.constraint(equalToConstant: 207).isActive = true
            modeButtons.append(b)
            row.append(b)
            if row.count == 2 { grid.addRow(with: row); row = [] }
        }
        if !row.isEmpty { row.append(NSView()); grid.addRow(with: row) }
        content.addArrangedSubview(grid)

        content.addArrangedSubview(separator())

        let bottom = NSStackView()
        bottom.orientation = .horizontal
        bottom.alignment = .centerY
        bottom.spacing = 10
        loginSwitch.target = self
        loginSwitch.action = #selector(toggleLogin)
        loginSwitch.controlSize = .small

        let settings = NSButton(title: "Profile Settings…", target: self, action: #selector(openSettings))
        settings.bezelStyle = .rounded
        settings.image = systemImage("slider.horizontal.3", size: 12, weight: .medium)
        settings.imagePosition = .imageLeading
        settings.controlSize = .small

        let debug = NSButton(title: "Diagnostics…", target: self, action: #selector(openDebug))
        debug.bezelStyle = .rounded
        debug.image = systemImage("wrench.and.screwdriver", size: 12, weight: .medium)
        debug.imagePosition = .imageLeading
        debug.controlSize = .small

        bottom.addArrangedSubview(label("Launch at Login", size: 11))
        bottom.addArrangedSubview(loginSwitch)
        bottom.addArrangedSubview(NSView())
        bottom.addArrangedSubview(settings)
        bottom.addArrangedSubview(debug)
        fullWidth(bottom)
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        refresh()
        timer = Timer.scheduledTimer(withTimeInterval: 1.0, repeats: true) { [weak self] _ in self?.refresh() }
    }

    deinit { timer?.invalidate() }

    private func makeHeader() -> NSView {
        let row = NSStackView()
        row.orientation = .horizontal
        row.alignment = .centerY
        row.spacing = 12

        statusIcon.image = systemImage("lightbulb.min", size: 24, weight: .semibold)
        statusIcon.symbolConfiguration = NSImage.SymbolConfiguration(pointSize: 24, weight: .semibold)
        statusIcon.contentTintColor = .secondaryLabelColor
        statusIcon.translatesAutoresizingMaskIntoConstraints = false
        statusIcon.widthAnchor.constraint(equalToConstant: 40).isActive = true
        statusIcon.heightAnchor.constraint(equalToConstant: 40).isActive = true

        let text = NSStackView()
        text.orientation = .vertical
        text.alignment = .leading
        text.spacing = 2
        text.addArrangedSubview(statusTitle)
        text.addArrangedSubview(statusSubtitle)
        statusSubtitle.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        let battery = NSStackView()
        battery.orientation = .vertical
        battery.alignment = .trailing
        battery.spacing = 2
        battery.addArrangedSubview(batteryLabel)
        battery.addArrangedSubview(batterySub)

        row.addArrangedSubview(statusIcon)
        row.addArrangedSubview(text)
        row.addArrangedSubview(NSView())
        row.addArrangedSubview(battery)
        return row
    }

    private func separator() -> NSBox {
        let b = NSBox()
        b.boxType = .separator
        return b
    }

    private func refreshBattery(force: Bool = false) {
        let now = Date()
        guard force || now.timeIntervalSince(lastBatteryRefresh) >= 8 else { return }
        lastBatteryRefresh = now
        let out = run("/usr/bin/pmset", ["-g", "batt"])
        if let r = out.range(of: #"([0-9]+)%"#, options: .regularExpression) {
            batteryPercent = Int(out[r].dropLast()) ?? batteryPercent
        }
        batteryCharged = out.localizedCaseInsensitiveContains("; charged;")
        batteryOnAC = out.localizedCaseInsensitiveContains("AC Power")
    }

    // The daemon heartbeat in effective.json is the primary health signal; launchctl is a fallback.
    private var daemonHealthy: Bool {
        if let e = effective, e.fresh { return true }
        let now = Date()
        if now.timeIntervalSince(lastDaemonHealthRefresh) >= 5 {
            lastDaemonHealthRefresh = now
            let service = "gui/\(getuid())/io.github.hanpuli.phosignal.daemon"
            launchctlRunning = run("/bin/launchctl", ["print", service]).contains("state = running")
        }
        // Running but not publishing (e.g. an older daemon) still counts as running.
        return launchctlRunning && effective == nil
    }

    private func rebuildSessions(_ sessions: [EffectiveSession], now: Double) {
        let sorted = sessions.sorted {
            let a = SessionRowView.sortKey($0), b = SessionRowView.sortKey($1)
            return a != b ? a < b : $0.since > $1.since
        }
        let key = sorted.map { "\($0.id)|\($0.state)|\($0.acked)|\($0.expired)|\(Int((now - $0.since) / 10))" }.joined(separator: ",")
        guard key != lastSessionsKey else { return }
        lastSessionsKey = key
        for v in sessionsStack.arrangedSubviews { sessionsStack.removeArrangedSubview(v); v.removeFromSuperview() }
        if sorted.isEmpty {
            sessionsStack.addArrangedSubview(label("No agent sessions", size: 11, color: .tertiaryLabelColor))
            return
        }
        let limit = PanelController.maxSessionRows
        let shown = sorted.count > limit ? Array(sorted.prefix(limit - 1)) : sorted
        for s in shown {
            sessionsStack.addArrangedSubview(SessionRowView(s, now: now))
        }
        if sorted.count > limit {
            let rest = sorted.count - shown.count
            sessionsStack.addArrangedSubview(label("+ \(rest) more (phosignal sessions)", size: 10.5, color: .tertiaryLabelColor))
        }
    }

    func refresh() {
        let enabled = !fm.fileExists(atPath: offFile)
        enabledSwitch.state = enabled ? .on : .off
        let keyboardEnabled = !fm.fileExists(atPath: keyboardOffFile)
        let magsafeEnabled = !fm.fileExists(atPath: magsafeOffFile)
        keyboardSwitch.state = keyboardEnabled ? .on : .off
        magsafeSwitch.state = magsafeEnabled ? .on : .off
        let outputs = SignalProfiles.load().outputs
        screenPopup.selectItem(at: screenModeOptions.firstIndex(where: { $0.id == outputs.screen }) ?? 0)

        if let raw = try? String(contentsOfFile: modeFile, encoding: .utf8)
            .trimmingCharacters(in: .whitespacesAndNewlines),
           signalModes.contains(where: { $0.id == raw }) {
            selectedMode = raw
        } else {
            selectedMode = "smart"
        }

        refreshBattery()
        let healthy = daemonHealthy
        let e = effective
        let now = Date().timeIntervalSince1970
        let sessions = (e?.fresh ?? false) ? (e?.sessions ?? []) : []
        let overall = e?.state ?? "idle"
        let working = sessions.filter { $0.state == "working" }.count
        let approvals = sessions.filter { $0.state == "approval" && $0.pending }.count
        let dones = sessions.filter { $0.state == "done" && $0.pending }.count
        rebuildSessions(sessions, now: now)

        var parts: [String] = []
        if approvals > 0 { parts.append("\(approvals) need\(approvals == 1 ? "s" : "") approval") }
        if dones > 0 { parts.append("\(dones) done") }
        if working > 0 { parts.append("\(working) working") }
        sessionsSummary.stringValue = parts.joined(separator: " · ")
        ackButton.isEnabled = approvals + dones > 0

        let outputNotes = [keyboardEnabled ? nil : "Keyboard off", magsafeEnabled ? nil : "MagSafe off"].compactMap { $0 }
        if !healthy {
            statusTitle.stringValue = "Daemon error"
            statusSubtitle.stringValue = "PhoSignal daemon is not running; outputs unavailable"
            statusIcon.image = systemImage("exclamationmark.triangle.fill", size: 24, weight: .semibold)
            statusIcon.contentTintColor = .systemOrange
        } else if !enabled {
            statusTitle.stringValue = "Paused"
            statusSubtitle.stringValue = "Source detection continues; outputs are paused"
            statusIcon.image = systemImage("lightbulb.slash.fill", size: 24, weight: .semibold)
            statusIcon.contentTintColor = .secondaryLabelColor
        } else {
            let (title, symbol, color): (String, String, NSColor) = {
                switch overall {
                case "approval": return ("Needs approval", "exclamationmark.bubble.fill", .systemOrange)
                case "done": return ("Done · waiting for you", "checkmark.circle.fill", .systemGreen)
                case "working": return ("Working", "lightbulb.max.fill", .controlAccentColor)
                default: return ("Idle", "lightbulb.min", .secondaryLabelColor)
                }
            }()
            statusTitle.stringValue = title
            let sources = Array(Set(sessions.filter { $0.state != "idle" }.map { sourceName($0.source) })).sorted()
            statusSubtitle.stringValue = ([sources.isEmpty ? "Waiting for ChatGPT, Codex or Claude Code" : sources.joined(separator: " · ")] + outputNotes)
                .joined(separator: " · ")
            statusIcon.image = systemImage(symbol, size: 24, weight: .semibold)
            statusIcon.contentTintColor = color
        }

        if let e, e.fresh {
            let lid = e.lidClosed ? "Lid closed" : "Lid open"
            let kb = e.keyboardVisible ? "keyboard visible" : "keyboard hidden"
            let screenText: String
            switch outputs.screen {
            case "always": screenText = "glow always on"
            case "off": screenText = "glow off"
            default: screenText = e.keyboardVisible ? "glow waits for lid close" : "glow active"
            }
            visibilityLabel.stringValue = "\(lid)\(e.lidSource == "override" ? " (debug override)" : "") · \(kb) · \(screenText)"
        } else {
            visibilityLabel.stringValue = "Waiting for daemon state…"
        }

        batteryLabel.stringValue = "\(batteryPercent)%"
        batterySub.stringValue = (batteryOnAC ? "⚡︎ " : "") + (batteryCharged ? "Fully charged" : (batteryOnAC ? "On AC power" : "On battery"))

        let selectedProfile = signalModes.first(where: { $0.id == selectedMode }) ?? signalModes[0]
        modeDetailLabel.stringValue = modeSummary(selectedMode)
        let hasDebugOverride = fm.fileExists(atPath: rawOverrideFile)
        currentModeLabel.stringValue = hasDebugOverride ? "\(selectedProfile.name) · debug override" : selectedProfile.name
        currentModeLabel.textColor = hasDebugOverride ? .systemOrange : .secondaryLabelColor

        let trusted = AXIsProcessTrusted()
        accessibilityLabel.stringValue = trusted ? "Granted" : "Permission required"
        accessibilityLabel.textColor = trusted ? .systemGreen : .systemOrange

        loginSwitch.state = fm.fileExists(atPath: loginPlist) ? .on : .off
        for b in modeButtons { b.updateSelected(b.modeID == selectedMode) }
        onStatusChange?(e, enabled, healthy)
    }

    @objc private func acknowledgeAll() {
        onAcknowledge?()
    }

    @objc private func toggleEnabled() {
        _ = run(cliBin, [enabledSwitch.state == .on ? "on" : "off"])
        refresh()
    }

    @objc private func modePressed(_ sender: ModeButton) {
        appLog("modePressed action: \(sender.modeID)")
        let output = run(cliBin, ["mode", sender.modeID])
            .trimmingCharacters(in: .whitespacesAndNewlines)
        appLog("modePressed backend: \(output)")
        selectedMode = sender.modeID
        refresh()
        if sender.modeID == "custom" { onSettingsRequested?("custom") }
    }

    @objc private func toggleKeyboardOutput() {
        let state = keyboardSwitch.state == .on ? "on" : "off"
        let output = run(cliBin, ["output", "keyboard", state])
            .trimmingCharacters(in: .whitespacesAndNewlines)
        appLog("keyboard output: \(output)")
        refresh()
    }

    @objc private func toggleMagsafeOutput() {
        let state = magsafeSwitch.state == .on ? "on" : "off"
        let output = run(cliBin, ["output", "magsafe", state])
            .trimmingCharacters(in: .whitespacesAndNewlines)
        appLog("magsafe output: \(output)")
        refresh()
    }

    @objc private func screenModeChanged() {
        let i = max(0, min(screenPopup.indexOfSelectedItem, screenModeOptions.count - 1))
        let id = screenModeOptions[i].id
        do {
            var store = SignalProfiles.load()
            store.outputs.screen = id
            let saved = try SignalProfiles.save(store)
            appLog("screen output → \(id) revision=\(saved.revision)")
        } catch {
            appLog("screen output save FAILED: \(error)")
        }
        refresh()
    }

    @objc private func requestAccessibility() {
        onAccessibilityRequested?()
    }

    @objc private func openSettings() {
        onSettingsRequested?(selectedMode)
    }

    @objc private func openDebug() {
        onDebugRequested?()
    }

    @objc private func toggleLogin() {
        let service = "gui/\(getuid())/io.github.hanpuli.phosignal.ui"
        if loginSwitch.state == .on {
            let plist = """
            <?xml version="1.0" encoding="UTF-8"?>
            <!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
            <plist version="1.0"><dict>
              <key>Label</key><string>io.github.hanpuli.phosignal.ui</string>
              <key>ProgramArguments</key><array>
                <string>/usr/bin/open</string><string>-gj</string><string>/Applications/PhoSignal.app</string>
              </array>
              <key>RunAtLoad</key><true/>
            </dict></plist>
            """
            do {
                try plist.write(toFile: loginPlist, atomically: true, encoding: .utf8)
                _ = run("/bin/launchctl", ["bootout", service])
                let output = run("/bin/launchctl", ["bootstrap", "gui/\(getuid())", loginPlist])
                appLog("login bootstrap: \(output)")
            } catch {
                appLog("login plist write failed: \(error)")
            }
        } else {
            _ = run("/bin/launchctl", ["bootout", service])
            try? fm.removeItem(atPath: loginPlist)
        }
        refresh()
    }
}

// ---- Menu-bar icon ----

final class StatusIconController {
    private let item: NSStatusItem
    private var blinkTimer: Timer?
    private var key = ""
    private var dim = false

    init(item: NSStatusItem) { self.item = item }

    func update(_ e: EffectiveState?, enabled: Bool, healthy: Bool) {
        guard let button = item.button else { return }
        let state = (e?.fresh ?? false) ? (e?.state ?? "idle") : "idle"
        let coloured = e?.menuBarState ?? true
        let newKey = "\(state)|\(enabled)|\(healthy)|\(coloured)|\(e?.pendingCount ?? 0)"
        guard newKey != key else { return }
        key = newKey
        stopBlink()
        button.alphaValue = 1

        if !healthy {
            button.image = templateSystemImage("exclamationmark.triangle.fill", size: 15, weight: .semibold)
            button.toolTip = "PhoSignal · Daemon error"
            return
        }
        if !enabled {
            button.image = templateSystemImage("lightbulb.slash.fill", size: 15, weight: .semibold)
            button.toolTip = "PhoSignal · Paused"
            return
        }
        let pending = e?.pendingCount ?? 0
        switch state {
        case "approval":
            button.image = coloured
                ? colouredSystemImage("exclamationmark.bubble.fill", color: .systemOrange)
                : templateSystemImage("exclamationmark.bubble.fill", size: 15, weight: .semibold)
            button.toolTip = "PhoSignal · Needs approval (\(pending) waiting) — click to acknowledge"
            if coloured { startBlink(on: 0.45, off: 0.3) }
        case "done":
            button.image = coloured
                ? colouredSystemImage("checkmark.circle.fill", color: .systemGreen)
                : templateSystemImage("checkmark.circle.fill", size: 15, weight: .semibold)
            button.toolTip = "PhoSignal · Done, waiting for you (\(pending)) — click to acknowledge"
            if coloured { startBlink(on: 1.6, off: 0.6) }
        case "working":
            button.image = templateSystemImage("lightbulb.max.fill", size: 15, weight: .semibold)
            button.toolTip = "PhoSignal · Working"
        default:
            button.image = templateSystemImage("lightbulb.min", size: 15, weight: .semibold)
            button.toolTip = "PhoSignal · Idle"
        }
        appLog("menu bar icon → \(state) (pending \(pending))")
    }

    private var activity: NSObjectProtocol?

    private func startBlink(on: Double, off: Double) {
        dim = false
        // Without this, App Nap stretches the blink timer while no PhoSignal window is visible.
        if activity == nil {
            activity = ProcessInfo.processInfo.beginActivity(
                options: [.userInitiatedAllowingIdleSystemSleep], reason: "PhoSignal attention indicator")
        }
        func schedule(_ interval: Double) {
            blinkTimer = Timer.scheduledTimer(withTimeInterval: interval, repeats: false) { [weak self] _ in
                guard let self, let button = self.item.button else { return }
                self.dim.toggle()
                button.alphaValue = self.dim ? 0.35 : 1
                schedule(self.dim ? off : on)
            }
        }
        schedule(on)
    }

    private func stopBlink() {
        blinkTimer?.invalidate()
        blinkTimer = nil
        if let activity {
            ProcessInfo.processInfo.endActivity(activity)
            self.activity = nil
        }
        item.button?.alphaValue = 1
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    private let statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
    private lazy var statusIcon = StatusIconController(item: statusItem)
    private let popover = NSPopover()
    private let panel = PanelController()
    private let watcher = EffectiveStateWatcher()
    let glow = EdgeGlowController()
    private var debugWindow: NSWindowController?
    private var settingsWindow: NSWindowController?
    private var settingsController: ProfileSettingsController?
    private var chatgptWatcher: Process?
    private var terminating = false

    func applicationDidFinishLaunching(_ notification: Notification) {
        appLog("applicationDidFinishLaunching")
        appLog("accessibility trusted=\(AXIsProcessTrusted())")
        DistributedNotificationCenter.default().addObserver(
            self,
            selector: #selector(handleAccessibilityRequest(_:)),
            name: Notification.Name("io.github.hanpuli.phosignal.requestAccessibility"),
            object: nil
        )
        DistributedNotificationCenter.default().addObserver(
            self,
            selector: #selector(handleShowRequest(_:)),
            name: Notification.Name("io.github.hanpuli.phosignal.show"),
            object: nil
        )
        DistributedNotificationCenter.default().addObserver(
            self,
            selector: #selector(handleSnapshotRequest(_:)),
            name: Notification.Name("io.github.hanpuli.phosignal.snapshot"),
            object: nil
        )

        popover.behavior = .transient
        popover.animates = true
        popover.contentViewController = panel
        panel.view.layoutSubtreeIfNeeded()
        popover.contentSize = NSSize(width: 452, height: max(300, panel.view.fittingSize.height))

        panel.onStatusChange = { [weak self] e, enabled, healthy in
            self?.statusIcon.update(e, enabled: enabled, healthy: healthy)
        }
        panel.onDebugRequested = { [weak self] in self?.showDebugWindow() }
        panel.onSettingsRequested = { [weak self] mode in self?.showSettingsWindow(mode: mode) }
        panel.onAccessibilityRequested = { [weak self] in self?.requestAccessibility() }
        panel.onAcknowledge = { [weak self] in self?.acknowledge(reason: "acknowledge all") }

        if let button = statusItem.button {
            button.image = templateSystemImage("lightbulb.min", size: 15, weight: .semibold)
            button.contentTintColor = nil
            button.target = self
            button.action = #selector(togglePopover)
            button.toolTip = "PhoSignal"
        }

        watcher.onChange = { [weak self] state in
            guard let self else { return }
            self.panel.effective = state
            self.glow.update(state)
            if self.popover.isShown || self.statusIconNeedsRefresh(state) { self.panel.refresh() }
        }
        watcher.start()

        NSApp.applicationIconImage = systemImage("lightbulb.max.fill", size: 128, weight: .semibold)
        if NSApp.isHidden { NSApp.unhideWithoutActivation() }
        startChatGPTWatcher()
        panel.refresh()
    }

    private var lastIconState = ""
    private func statusIconNeedsRefresh(_ state: EffectiveState?) -> Bool {
        let key = "\(state?.state ?? "-")|\(state?.fresh ?? false)|\(state?.pendingCount ?? 0)"
        defer { lastIconState = key }
        return key != lastIconState
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        showPopover()
        return false
    }

    func applicationWillTerminate(_ notification: Notification) {
        terminating = true
        DistributedNotificationCenter.default().removeObserver(self)
        chatgptWatcher?.terminate()
    }

    // Opening the popover (or clicking the icon) means the user has looked: acknowledge approval/done.
    private func acknowledge(reason: String) {
        let pending = watcher.current?.pendingCount ?? 0
        signalWriteAck()
        appLog("acknowledged (\(reason)); pending was \(pending)")
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.7) { [weak self] in self?.watcher.reload(force: true) }
    }

    @objc private func handleAccessibilityRequest(_ notification: Notification) {
        appLog("received accessibility request")
        requestAccessibility()
    }

    @objc private func handleShowRequest(_ notification: Notification) {
        showPopover()
    }

    @objc private func handleSnapshotRequest(_ notification: Notification) {
        let dir = stateDir + "/debug"
        try? fm.createDirectory(atPath: dir, withIntermediateDirectories: true)
        // Sample the icon's blink alpha alongside the glow.
        var alphas: [String] = []
        let alphaTimer = Timer.scheduledTimer(withTimeInterval: 0.1, repeats: true) { [weak self] _ in
            alphas.append(String(format: "%.2f", self?.statusItem.button?.alphaValue ?? -1))
        }
        glow.snapshot(to: dir) { [weak self] glowLines in
            alphaTimer.invalidate()
            self?.writeSnapshot(dir: dir, lines: glowLines, alphas: alphas)
        }
    }

    private func writeSnapshot(dir: String, lines glowLines: [String], alphas: [String]) {
        var lines = glowLines
        if let button = statusItem.button, let image = button.image {
            let path = dir + "/menubar-icon.png"
            var colour = "template"
            if let tiff = image.tiffRepresentation, let rep = NSBitmapImageRep(data: tiff) {
                try? rep.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: path))
                if !image.isTemplate {
                    var r = 0.0, g = 0.0, b = 0.0, n = 0.0
                    for y in 0..<rep.pixelsHigh { for x in 0..<rep.pixelsWide {
                        if let c = rep.colorAt(x: x, y: y)?.usingColorSpace(.sRGB), c.alphaComponent > 0.5 {
                            r += c.redComponent; g += c.greenComponent; b += c.blueComponent; n += 1
                        }
                    } }
                    if n > 0 { colour = String(format: "rgb(%.2f,%.2f,%.2f)", r / n, g / n, b / n) }
                }
            }
            lines.append("menu bar icon: \(button.toolTip ?? "") template=\(image.isTemplate) colour=\(colour) alpha samples=\(alphas.joined(separator: ",")) image=\(path)")
        }
        // Popover layout (rendered offscreen; layer backgrounds are not drawn by cacheDisplay).
        let pv = panel.view
        if pv.bounds.isEmpty { pv.setFrameSize(pv.fittingSize) }
        pv.layoutSubtreeIfNeeded()
        if let rep = pv.bitmapImageRepForCachingDisplay(in: pv.bounds) {
            pv.cacheDisplay(in: pv.bounds, to: rep)
            let path = dir + "/popover.png"
            try? rep.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: path))
            lines.append("popover: \(Int(pv.bounds.width))x\(Int(pv.bounds.height)) (fitting \(Int(pv.fittingSize.height))) image=\(path)")
        }
        let report = lines.joined(separator: "\n") + "\n"
        try? report.write(toFile: dir + "/snapshot.txt", atomically: true, encoding: .utf8)
        appLog("snapshot written (\(lines.count) line(s))")
    }

    private func startChatGPTWatcher() {
        guard !terminating else { return }
        if let current = chatgptWatcher, current.isRunning { return }

        let watcherPath = Bundle.main.bundleURL
            .appendingPathComponent("Contents/Helpers/chatgpt-status-watch").path
        guard fm.isExecutableFile(atPath: watcherPath) else {
            appLog("ChatGPT watcher missing: \(watcherPath)")
            return
        }

        let process = Process()
        let stdout = freshNullHandle()
        let stderr = freshNullHandle()
        process.executableURL = URL(fileURLWithPath: watcherPath)
        var env = ProcessInfo.processInfo.environment
        env["PHOSIGNAL_STATE_DIR"] = stateDir
        process.environment = env
        process.standardOutput = stdout
        process.standardError = stderr
        process.terminationHandler = { [weak self] ended in
            DispatchQueue.main.asyncAfter(deadline: .now() + 2) {
                guard let self, !self.terminating else { return }
                // Only restart for the watcher we still own; a deliberate restart has already replaced it.
                // (Unconditionally restarting here used to leave two watchers running.)
                guard self.chatgptWatcher == nil || self.chatgptWatcher === ended else { return }
                self.chatgptWatcher = nil
                self.startChatGPTWatcher()
            }
        }
        do {
            try process.run()
            try? stdout?.close()
            try? stderr?.close()
            chatgptWatcher = process
            appLog("ChatGPT watcher started pid=\(process.processIdentifier)")
        } catch {
            try? stdout?.close()
            try? stderr?.close()
            appLog("ChatGPT watcher failed: \(error)")
        }
    }

    private func requestAccessibility() {
        appLog("accessibility requested; trusted=\(AXIsProcessTrusted())")
        let key = kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String
        _ = AXIsProcessTrustedWithOptions([key: true] as CFDictionary)
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak self] in
            guard let self else { return }
            if let watcher = self.chatgptWatcher, watcher.isRunning {
                self.chatgptWatcher = nil
                watcher.terminate()
            }
            self.startChatGPTWatcher()
            appLog("accessibility after request: trusted=\(AXIsProcessTrusted())")
            self.panel.refresh()
        }
    }

    private func showSettingsWindow(mode: String) {
        if let existing = settingsWindow, let vc = settingsController {
            vc.selectMode(mode)
            existing.showWindow(nil)
            existing.window?.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
            return
        }

        let vc = ProfileSettingsController(mode: mode)
        vc.onTestGlow = { [weak self] visual, screen in self?.glow.test(visual, screen: screen, seconds: 5) }
        let window = NSWindow(contentViewController: vc)
        window.title = "PhoSignal · Profile Settings"
        window.styleMask = [.titled, .closable, .miniaturizable]
        window.setContentSize(NSSize(width: 700, height: 720))
        window.minSize = NSSize(width: 700, height: 720)
        window.isReleasedWhenClosed = false
        window.center()

        let controller = NSWindowController(window: window)
        settingsController = vc
        settingsWindow = controller
        controller.showWindow(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    private func showDebugWindow() {
        if let existing = debugWindow {
            existing.showWindow(nil)
            existing.window?.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
            return
        }

        let vc = DebugPanelController()
        let window = NSWindow(contentViewController: vc)
        window.title = "PhoSignal · Diagnostics"
        window.styleMask = [.titled, .closable]
        window.setContentSize(NSSize(width: 470, height: 475))
        window.isReleasedWhenClosed = false
        window.center()

        let controller = NSWindowController(window: window)
        debugWindow = controller
        controller.showWindow(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    private func showPopover() {
        guard let button = statusItem.button else { return }
        if (watcher.current?.pendingCount ?? 0) > 0 { acknowledge(reason: "popover opened") }
        NSApp.activate(ignoringOtherApps: true)
        panel.refresh()
        panel.view.layoutSubtreeIfNeeded()
        popover.contentSize = NSSize(width: 452, height: max(300, panel.view.fittingSize.height))
        popover.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
    }

    @objc private func togglePopover() {
        if popover.isShown {
            popover.performClose(nil)
        } else {
            showPopover()
        }
    }
}

let app = NSApplication.shared
app.setActivationPolicy(.accessory)
let delegate = AppDelegate()
app.delegate = delegate
app.run()
