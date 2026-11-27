import AppKit
import AVFoundation
import CoreAudio
import IOKit
import IOKit.hid
import ScreenCaptureKit
import Vision
import SceneKit

// MARK: - Input
// Trackpad layout (normalizedPosition, origin bottom-left), made for steering with the LEFT hand and pedals with the RIGHT:
//   left half   -> steering slider: the middle of the half is straight ahead, 0.2 of the pad either side is full lock
//   right half  -> ONE vertical pedal slider: slide UP to accelerate, DOWN to brake; the middle band coasts (regen)
// A finger keeps the half it first landed in until it lifts.
let steerCentre: Float = 0.25, steerReach: Float = 0.2, steerDead: Float = 0.15   // x of straight ahead, x travel to full lock, dead zone (fraction of reach)
let coastLo: Float = 0.42, coastHi: Float = 0.58, pedalReach: Float = 0.32       // coast band, and finger travel from its edge to a full pedal

// one finger -> (steer, throttle, brake); zone 0 = a steering finger, 1 = a pedal finger
func padInput(_ x: Float, _ y: Float, zone: Int) -> (steer: Float, throttle: Float, brake: Float) {
    if zone == 0 {
        let d = (x - steerCentre) / steerReach, m = min(max(abs(d) - steerDead, 0) / (1 - steerDead), 1)
        return (d < 0 ? -m : m, 0, 0)
    }
    return (0, clamp((y - coastHi) / pedalReach), clamp((coastLo - y) / pedalReach))
}
let flags = Set(CommandLine.arguments)
let demo = flags.contains("--demo")                         // headless: autopilot, hand-stepped sim, writes /tmp/ghat*.png
let auto = demo || flags.contains("--auto") || flags.contains("--settingsshot") || flags.contains("--settingstest") || flags.contains("--walltest") || flags.contains("--traffictest") || flags.contains("--incidenttest") || flags.contains("--dusttest") || flags.contains("--eqtest") || flags.contains("--striptest")   // autopilot only (live render loop); also the quiet settings-page snapshot / test
if flags.contains("--songtest") {   // song titles as the players give them -> what the HUDs show
    var ok = true
    for (a, b) in [("(2) Kannazhaga - YouTube Music", "Kannazhaga"), ("Why This Kolaveri Di (Official Video) | 3 | Dhanush - YouTube", "Why This Kolaveri Di"),
                   ("கண்ணழகா | Kannazhaga | 3 - YouTube", "Kannazhaga"), ("Kannazhaga - Anirudh Ravichander", "Kannazhaga - Anirudh Ravichander"), ("Vaathi Coming [4K]", "Vaathi Coming")] {
        let r = NowPlaying.tidy(a); ok = ok && r == b; print("\(r == b ? "ok  " : "FAIL") \(a) -> \(r)")
    }
    exit(ok ? 0 : 1)
}
let fakeMusic = flags.contains("--fakemusic")   // test aid: a synthetic Indian-style track (kick, dhol, tabla, hi-hats, a drone) instead of the system audio
let vibeForce: Float? = CommandLine.arguments.compactMap { $0.hasPrefix("--vibe=") ? Float($0.dropFirst(7)) : nil }.first          // test aid: hold the dust's bass shiver at this level (0...1)
let dustScale: Float = CommandLine.arguments.compactMap { $0.hasPrefix("--dustscale=") ? Float($0.dropFirst(12)) : nil }.first ?? 1   // test aid: make every mote this many times bigger, to see them in a screenshot
let boostForce: Float? = CommandLine.arguments.compactMap { $0.hasPrefix("--moonboost=") ? Float($0.dropFirst(12)) : nil }.first   // test aid: hold the moon's hit flash at this level (0...1)
let apCap: Float = CommandLine.arguments.compactMap { $0.hasPrefix("--apcap=") ? Float($0.dropFirst(8)) : nil }.first ?? 34   // test aid: the autopilot's top speed in m/s (36 = 130 km/h)
let gaugeAid: Float? = CommandLine.arguments.compactMap { $0.hasPrefix("--gauge=") ? Float($0.dropFirst(8)) : nil }.first   // test aid: the speed (m/s) the shoulder rails' gauge reads, whatever the car is doing
let ripForce = flags.contains("--ripples=on")   // test aid: drop a ring on the sea every ~0.8 s whether or not there is music
let meteorAid: Float = CommandLine.arguments.compactMap { $0.hasPrefix("--meteorat=") ? Float($0.dropFirst(11)) : nil }.first ?? -1   // test aid: freeze the shooting-star clock (seconds; phase 0.45 of every 13 is mid-flight)
let vizForce: Float? = CommandLine.arguments.compactMap { $0.hasPrefix("--vizlevel=") ? Float($0.dropFirst(11)) : nil }.first   // test aid: hold the visualiser bars at a music-like shape this tall (0...1)
let auroraForce: Float? = CommandLine.arguments.compactMap { $0.hasPrefix("--aurora=") ? Float($0.dropFirst(9)) : nil }.first   // test aid: hold all three northern-light curtains at this music level (0...1), music or not
let musicTrace = flags.contains("--musictrace")   // test aid: print how late the music reaches the game
let overlay = flags.contains("--overlay")                   // test window on every Space, never grabs the cursor
let nohdr = flags.contains("--nohdr"), nomsaa = flags.contains("--nomsaa"), debug = flags.contains("--debug"), parked = flags.contains("--parked")

final class Input {
    var steer: Float = 0, throttle: Float = 0, brake: Float = 0, speed: Float = 0, alt: Float = 0
    var kSteer: Float = 0, kThr: Float = auto ? 0.7 : 0, kBrk: Float = 0   // keyboard fallback
    var boost = false   // Shift held: full throttle, more power, a higher top speed
    var fingers: [(x: Float, y: Float, zone: Int)] = []
    var lid: Float = 0, fov: Float = 70, regen = 2, regenKW: Float = 0, touching = false   // for the HUD; touching = any finger on the pad (read by the haptics)
}
let input = Input()

// MARK: - Settings
// One table drives everything: the defaults, what is saved, and the rows of the settings page (Esc). Options marked `road` shape the
// world itself, so they take effect on the next road (closing the page starts one if any of them changed).
enum O: String, CaseIterable {
    case vehicle, steer, regen, haptics
    case fovAuto, fov, speedFov, shake, blur
    case headOn, headGain, headSmooth, headFlipX, headFlipY
    case skyline, meteors, motes
    case light, eqThr, viz, aurora, dustShake
    case bloom, retro, aa, fps, draw, vol, horns, sync
    case traffic, road, craters, walkers, incidents, strays, manners
    case theme, tunnels, skyways, bridges, pylons, gates, sea
}
enum Kind { case toggle, slider(Double, Double, Double), choice([String]) }   // slider: min, max, step (0 = smooth)
struct Spec { var sec: String, title: String, kind: Kind, def: Double, road = false, fmt = "%.1f", mul = 1.0 }
func spec(_ o: O) -> Spec {
    let amount = ["None", "Few", "Normal", "Many"]
    switch o {
    case .vehicle: return Spec(sec: "DRIVING", title: "Vehicle (V)", kind: .choice(["Car", "Bike"]), def: 0)
    case .steer: return Spec(sec: "DRIVING", title: "Steering sensitivity", kind: .slider(0.6, 1.6, 0.05), def: 1, fmt: "%.2f×")
    case .regen: return Spec(sec: "DRIVING", title: "Regen braking (0 to 4)", kind: .slider(0, 4, 1), def: 2, fmt: "%.0f")
    case .haptics: return Spec(sec: "DRIVING", title: "Trackpad haptics", kind: .toggle, def: 1)
    case .fovAuto: return Spec(sec: "CAMERA", title: "Hinge sets the field of view", kind: .toggle, def: 1)
    case .fov: return Spec(sec: "CAMERA", title: "Field of view", kind: .slider(50, 110, 1), def: 75, fmt: "%.0f°")
    case .speedFov: return Spec(sec: "CAMERA", title: "Speed stretch", kind: .slider(0, 2, 0.1), def: 1, fmt: "%.1f×")
    case .shake: return Spec(sec: "CAMERA", title: "Camera shake", kind: .slider(0, 1.5, 0.1), def: 1, fmt: "%.1f×")
    case .blur: return Spec(sec: "CAMERA", title: "Motion blur at speed", kind: .slider(0, 1.5, 0.1), def: 1.2, fmt: "%.1f×")
    case .headOn: return Spec(sec: "HEAD TRACKING", title: "Head tracking (FaceTime camera)", kind: .toggle, def: 0)
    case .headGain: return Spec(sec: "HEAD TRACKING", title: "Strength", kind: .slider(0.4, 2, 0.1), def: 1, fmt: "%.1f×")
    case .headSmooth: return Spec(sec: "HEAD TRACKING", title: "Smoothing", kind: .slider(0.6, 2, 0.1), def: 1, fmt: "%.1f×")
    case .headFlipX: return Spec(sec: "HEAD TRACKING", title: "Flip left / right", kind: .toggle, def: 0)
    case .headFlipY: return Spec(sec: "HEAD TRACKING", title: "Flip up / down", kind: .toggle, def: 0)
    case .light: return Spec(sec: "MUSIC LIGHTS", title: "Flash the sky to the music", kind: .toggle, def: 1)
    case .eqThr: return Spec(sec: "MUSIC LIGHTS", title: "Flash threshold (loud hits only)", kind: .slider(0.3, 0.9, 0.05), def: 0.75, fmt: "%.0f%%", mul: 100)
    case .viz: return Spec(sec: "MUSIC LIGHTS", title: "Drone-show equaliser", kind: .choice(["Off", "Short", "Tall"]), def: 1)
    case .aurora: return Spec(sec: "MUSIC LIGHTS", title: "Northern lights", kind: .choice(["Off", "Soft", "Vivid"]), def: 2)
    case .dustShake: return Spec(sec: "MUSIC LIGHTS", title: "Dust shakes on bass", kind: .slider(0, 2, 0.1), def: 1, fmt: "%.1f×")
    case .bloom: return Spec(sec: "SCREEN & SOUND", title: "Neon glow", kind: .slider(0, 2, 0.1), def: 1, fmt: "%.1f×")
    case .retro: return Spec(sec: "SCREEN & SOUND", title: "Retro film look", kind: .slider(0, 1.5, 0.1), def: 1, fmt: "%.1f×")
    case .aa: return Spec(sec: "SCREEN & SOUND", title: "Edge smoothing", kind: .choice(["Off", "2×", "4×"]), def: 2)
    case .fps: return Spec(sec: "SCREEN & SOUND", title: "Frame rate", kind: .choice(["60", "120"]), def: 1)
    case .draw: return Spec(sec: "SCREEN & SOUND", title: "Draw distance", kind: .choice(["Near", "Normal", "Far"]), def: 1)
    case .vol: return Spec(sec: "SCREEN & SOUND", title: "Sound volume", kind: .slider(0, 1, 0.05), def: 1, fmt: "%.0f%%", mul: 100)
    case .horns: return Spec(sec: "SCREEN & SOUND", title: "Traffic horns", kind: .toggle, def: 1)
    case .sync: return Spec(sec: "SCREEN & SOUND", title: "Music lights later by (Bluetooth)", kind: .slider(0, 300, 10), def: 0, fmt: "%.0f ms")
    case .traffic: return Spec(sec: "ROAD & TRAFFIC", title: "Traffic", kind: .choice(["None", "Light", "Normal", "Heavy"]), def: 2)
    case .road: return Spec(sec: "ROAD & TRAFFIC", title: "Road style", kind: .choice(["Relaxed", "Mountain", "Switchback"]), def: 1, road: true)
    case .craters: return Spec(sec: "ROAD & TRAFFIC", title: "Craters", kind: .choice(amount), def: 2, road: true)
    case .walkers: return Spec(sec: "ROAD & TRAFFIC", title: "Glitch people crossing", kind: .choice(amount), def: 2, road: true)
    case .incidents: return Spec(sec: "ROAD & TRAFFIC", title: "Crashes & road fights", kind: .choice(amount), def: 2, road: true)
    case .strays: return Spec(sec: "ROAD & TRAFFIC", title: "Cows, dogs & elephants", kind: .choice(amount), def: 2, road: true)
    case .manners: return Spec(sec: "ROAD & TRAFFIC", title: "Driving manners", kind: .choice(["Orderly", "Indian", "Wild"]), def: 1)
    case .theme: return Spec(sec: "SCENERY", title: "Colour zones", kind: .choice(["Cycle", "Dusk", "Midnight", "Ember"]), def: 0, road: true)
    case .tunnels: return Spec(sec: "SCENERY", title: "Tunnels & galleries", kind: .toggle, def: 1, road: true)
    case .skyways: return Spec(sec: "SCENERY", title: "Open skyways", kind: .toggle, def: 1, road: true)
    case .bridges: return Spec(sec: "SCENERY", title: "Cable bridges over ravines", kind: .toggle, def: 1, road: true)
    case .pylons: return Spec(sec: "SCENERY", title: "Power lines on the hills", kind: .toggle, def: 1, road: true)
    case .gates: return Spec(sec: "SCENERY", title: "Neon gates & road signs", kind: .toggle, def: 1, road: true)
    case .sea: return Spec(sec: "SCENERY", title: "Ocean far below the road", kind: .toggle, def: 1)
    case .skyline: return Spec(sec: "SKY & AIR", title: "Distant town lights", kind: .toggle, def: 1)
    case .meteors: return Spec(sec: "SKY & AIR", title: "Shooting stars", kind: .toggle, def: 1)
    case .motes: return Spec(sec: "SKY & AIR", title: "Drifting lights", kind: .choice(["Off", "Few", "Normal", "Many"]), def: 2)
    }
}
let isTest = CommandLine.arguments.dropFirst().contains { $0.hasSuffix("test") || ["--roadinfo", "--demo", "--auto", "--settingsshot"].contains($0) }   // test runs never read or write your saved settings
final class Prefs {
    private var v: [O: Double] = [:]
    let store: UserDefaults?   // nil = memory only
    init(store: UserDefaults?) {
        self.store = store
        let saved = store?.dictionary(forKey: "ghatPrefs") as? [String: Double] ?? [:]
        for o in O.allCases { v[o] = saved[o.rawValue] ?? spec(o).def }
        for a in CommandLine.arguments where a.hasPrefix("--set=") {   // test aid: --set=theme=2,bloom=0.5
            for kv in a.dropFirst(6).split(separator: ",") {
                let p = kv.split(separator: "=")
                if p.count == 2, let o = O(rawValue: String(p[0])), let x = Double(p[1]) { v[o] = x }
            }
        }
    }
    subscript(_ o: O) -> Double {
        get { v[o] ?? 0 }
        set { v[o] = newValue; store?.set(Dictionary(uniqueKeysWithValues: v.map { ($0.key.rawValue, $0.value) }), forKey: "ghatPrefs") }
    }
    func f(_ o: O) -> Float { Float(self[o]) }
    func on(_ o: O) -> Bool { self[o] >= 0.5 }
    func i(_ o: O) -> Int { Int(self[o].rounded()) }
}
let prefs = Prefs(store: isTest ? nil : .standard)

func clamp(_ v: Float, _ lo: Float = 0, _ hi: Float = 1) -> Float { max(lo, min(hi, v)) }
func wrap(_ a: Float) -> Float { atan2(sin(a), cos(a)) }

var captured = false, settingsOpen = false
var helpUntil = 0.0   // the how-to-drive card is up until then: the first seconds of a launch, or after the ? key
var toast = "", toastUntil = 0.0   // a line of news across the top of the screen (a key changed something), and when it goes away
func say(_ s: String, for secs: Double = 1.8) { toast = s; toastUntil = ProcessInfo.processInfo.systemUptime + secs }
func capture(_ on: Bool) {
    guard on != captured, !overlay, !(on && settingsOpen) else { return }
    captured = on
    CGAssociateMouseAndMouseCursorPosition(on ? 0 : 1)
    on ? NSCursor.hide() : NSCursor.unhide()
}

final class GameView: SCNView {
    var zones: [Int: Int] = [:]
    var held = Set<UInt16>()
    override var acceptsFirstResponder: Bool { true }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()   // SCNView starts its render loop here; skipping this gives a blank view
        allowedTouchTypes = [.indirect]
        wantsRestingTouches = true
        window?.makeFirstResponder(self)
    }

    func handle(_ e: NSEvent) {
        if settingsOpen { return }   // the trackpad is a plain pointer while the settings page is up
        var live = Set<Int>(), s: Float = 0, t: Float = 0, b: Float = 0
        input.fingers = []
        for tc in e.touches(matching: .touching, in: self) {
            let id = tc.identity.hash
            live.insert(id)
            let x = Float(tc.normalizedPosition.x), y = Float(tc.normalizedPosition.y)
            if zones[id] == nil { zones[id] = x < 0.5 ? 0 : 1 }
            let z = zones[id]!
            input.fingers.append((x, y, z))
            let p = padInput(x, y, zone: z)
            if z == 0 { if abs(p.steer) >= abs(s) { s = p.steer } } else { t = max(t, p.throttle); b = max(b, p.brake) }
        }
        zones = zones.filter { live.contains($0.key) }
        input.touching = !input.fingers.isEmpty
        input.steer = s; input.throttle = t; input.brake = b
    }
    override func touchesBegan(with e: NSEvent) { handle(e) }
    override func touchesMoved(with e: NSEvent) { handle(e) }
    override func touchesEnded(with e: NSEvent) { handle(e) }
    override func touchesCancelled(with e: NSEvent) { handle(e) }

    func keys() {
        input.kThr = held.contains(126) || held.contains(13) ? 1 : 0
        input.kBrk = held.contains(125) || held.contains(1) ? 1 : 0
        input.kSteer = (held.contains(124) || held.contains(2) ? 1 : 0) - (held.contains(123) || held.contains(0) ? 1 : 0)
    }
    override func keyDown(with e: NSEvent) {
        if e.isARepeat || settingsOpen { return }   // Esc (the settings page) is caught by the key monitor in the App section
        switch e.keyCode {
        case 3: window?.toggleFullScreen(nil)
        case 9: flip(.vehicle)                     // V: car or bike
        case 15: game.needsReset = true            // R: restart the run
        case 11: game.flashRequested = true        // B: flash the disco beams now
        case 17: flip(.headOn)                     // T: head tracking on/off
        case 16: flip(.headFlipX)                  // Y: flip left/right if the view turns the wrong way
        case 32: flip(.headFlipY)                  // U: flip up/down
        case 27: nudge(.eqThr, -0.05)              // - : more sensitive (quieter hits flash)
        case 24: nudge(.eqThr, 0.05)               // = : less sensitive (only the loudest hits flash)
        case 4: flip(.haptics); Haptics.bump(.levelChange)   // H: trackpad haptics on/off (a click confirms 'on')
        case 33, 12: game.regenDelta = -1          // [ or Q: less regen
        case 30, 14: game.regenDelta = 1           // ] or E: more regen
        case 49: game.hornAsked = true             // Space: your horn (traffic just ahead in your lane pulls over)
        case 44: let now = ProcessInfo.processInfo.systemUptime; helpUntil = now < helpUntil ? 0 : now + 60   // ? (the / key): the how-to-drive card
        default: held.insert(e.keyCode); keys()
        }
    }
    override func keyUp(with e: NSEvent) { held.remove(e.keyCode); keys() }
    override func flagsChanged(with e: NSEvent) { input.boost = !settingsOpen && e.modifierFlags.contains(.shift) }   // Shift (a modifier: no keyDown): boost
}

// MARK: - Mac sensors
// Lid angle: Apple's SPU hinge sensor, read as a HID feature report (same method as P53Ghost). Works without root.
final class LidSensor {
    var dev: IOHIDDevice?; var mgr: IOHIDManager!
    init() {
        mgr = IOHIDManagerCreate(kCFAllocatorDefault, 0)
        let m: [String: Int] = [kIOHIDVendorIDKey: 0x05AC, kIOHIDProductIDKey: 0x8104, kIOHIDPrimaryUsagePageKey: 0x20, kIOHIDPrimaryUsageKey: 0x8A]
        IOHIDManagerSetDeviceMatching(mgr, m as CFDictionary)
        IOHIDManagerOpen(mgr, 0)
        if let d = (IOHIDManagerCopyDevices(mgr) as? Set<IOHIDDevice>)?.first { IOHIDDeviceOpen(d, 0); dev = d }
    }
    func angle() -> Float? {
        guard let dev else { return nil }
        var r = [UInt8](repeating: 0, count: 8); var len = 8
        guard IOHIDDeviceGetReport(dev, kIOHIDReportTypeFeature, 1, &r, &len) == kIOReturnSuccess, len >= 3 else { return nil }
        return Float(UInt16(r[2]) << 8 | UInt16(r[1]))
    }
}

var fakeSeed: UInt32 = 7, fakeClock: Float = 0
func fakeNoise() -> Float { fakeSeed = fakeSeed &* 1664525 &+ 1013904223; return Float(fakeSeed >> 8) / Float(1 << 24) * 2 - 1 }
func fakeMusicSample(_ t: Float) -> Float {   // 120 bpm: a kick on every beat, a dhol off the beat, tabla runs, hi-hats in sixteenths, a drone underneath
    let b1 = t.truncatingRemainder(dividingBy: 0.5), b2 = (t + 0.25).truncatingRemainder(dividingBy: 0.75), b3 = t.truncatingRemainder(dividingBy: 0.19), b4 = t.truncatingRemainder(dividingBy: 0.125)
    let kick = 0.7 * min(1, b1 / 0.003) * exp(-b1 / 0.07) * sin(2 * .pi * (55 + 40 * exp(-b1 / 0.03)) * b1)
    let dhol = 0.35 * min(1, b2 / 0.003) * exp(-b2 / 0.05) * sin(2 * .pi * 160 * b2)
    let tabla = 0.3 * exp(-b3 / 0.05) * (sin(2 * .pi * 380 * t) + 0.5 * sin(2 * .pi * 760 * t))
    let hat = fakeNoise() * (Int(t / 0.125) % 4 == 2 ? 0.5 : 0.18) * exp(-b4 / 0.012)
    return kick + dhol + tabla + hat + 0.08 * (sin(2 * .pi * 220 * t) + 0.7 * sin(2 * .pi * 330 * t) + 0.3 * sin(2 * .pi * 1320 * t))
}

// MARK: - Haptics
// The Force Touch trackpad's Taptic Engine gives a "fake click" when the car hits something. macOS only plays it while a finger is on the pad
// (you are always steering or on the pedal), and has just three patterns, so strength is faked with repeats.
// A governor keeps any session, however long or rough, from hammering the actuator: a bucket of 6 bumps that refills at one per second. Bursts (a
// crash is 3 bumps) play in full, but a long rumble along the verge thins to a tick a second: never more than 3,600 an hour, and normal driving a few hundred.
struct HapticGovernor {
    var tokens = 6.0, stamp = 0.0
    mutating func allow(_ n: Int, at now: Double) -> Int {
        tokens = min(6, tokens + max(0, now - stamp)); stamp = now
        let k = min(n, Int(tokens)); tokens -= Double(k); return k
    }
}
enum Haptics {
    static var on = true
    private static var gov = HapticGovernor()   // only touched on the main queue
    static func bump(_ pattern: NSHapticFeedbackManager.FeedbackPattern, _ count: Int = 1, gap: Double = 0.05) {
        guard on, input.touching else { return }
        DispatchQueue.main.async {
            for k in 0..<gov.allow(count, at: ProcessInfo.processInfo.systemUptime) {
                DispatchQueue.main.asyncAfter(deadline: .now() + gap * Double(k)) { NSHapticFeedbackManager.defaultPerformer.perform(pattern, performanceTime: .now) }
            }
        }
    }
}

// MARK: - Head tracking: a gentle VR-style sway of the camera from your head, via the FaceTime camera
// Deliberately NOT raw tracking: every channel gets a dead zone, a slowly drifting neutral posture (15 s), two cascaded low-passes (~0.55 s of
// glide, no overshoot), a soft limit and a speed limit, so the view just leans and turns a little with you. Losing your face eases back to centre.
struct HeadChannel {
    static var glide: Float = 1   // the settings page scales the glide time (1 = ~0.55 s)
    var base: Float = 0, a: Float = 0, b: Float = 0, out: Float = 0, primed = false
    mutating func feed(_ raw: Float, present: Bool, dt: Float, dead: Float, gain: Float, limit: Float, maxRate: Float) -> Float {
        var target: Float = 0
        if present {
            if !primed { base = raw; primed = true }
            base += (raw - base) * (1 - exp(-dt / 15))                       // neutral posture follows wherever you settle
            var rel = raw - base
            rel = abs(rel) < dead ? 0 : rel - (rel > 0 ? dead : -dead)       // dead zone with a soft edge
            target = limit * tanh(gain * rel / limit)                        // soft limit
        }
        let tau = 0.28 * HeadChannel.glide
        a += (target - a) * (1 - exp(-dt / tau)); b += (a - b) * (1 - exp(-dt / tau))
        let lim = maxRate * dt; out += max(-lim, min(lim, b - out))          // never faster than maxRate
        return out
    }
}

final class HeadTracker: NSObject, AVCaptureVideoDataOutputSampleBufferDelegate {
    enum State { case off, denied, on }
    let session = AVCaptureSession(), queue = DispatchQueue(label: "head.camera")
    var state = State.off, enabled = true, invYaw = false, invPitch = false, allowed = true, configured = false   // allowed: test copies stay off the camera unless asked
    var rawYaw: Float = 0, rawPitch: Float = 0, rawX: Float = 0, rawY: Float = 0, rawZ: Float = 0, seen = -10.0   // written on the camera queue
    var cYaw = HeadChannel(), cPitch = HeadChannel(), cX = HeadChannel(), cY = HeadChannel(), cZ = HeadChannel()
    var yaw: Float = 0, pitch: Float = 0, lx: Float = 0, ly: Float = 0, lz: Float = 0                               // smoothed output
    // yaw/pitch in radians (+ = turn right / look up), lx/ly/lz in metres (+ = right / up / forward)

    init(enabled: Bool) {
        allowed = enabled
        super.init()
        set(prefs.on(.headOn))
    }

    func set(_ on: Bool) {   // the camera only runs while head tracking is on, so its light goes off with it
        enabled = on
        if on { begin() } else if state == .on { queue.async { self.session.stopRunning() }; state = .off }
    }

    func begin() {
        guard allowed, state != .on else { return }
        switch AVCaptureDevice.authorizationStatus(for: .video) {
        case .authorized: start()
        case .notDetermined: AVCaptureDevice.requestAccess(for: .video) { ok in DispatchQueue.main.async { if ok { self.start() } else { self.state = .denied } } }
        default: state = .denied
        }
    }

    func recentre() { cYaw.primed = false; cPitch.primed = false; cX.primed = false; cY.primed = false; cZ.primed = false }   // call this posture "straight ahead"

    func start() {
        if !configured {
            guard let dev = AVCaptureDevice.DiscoverySession(deviceTypes: [.builtInWideAngleCamera], mediaType: .video, position: .unspecified).devices.first,
                  let input = try? AVCaptureDeviceInput(device: dev) else { return }
            session.beginConfiguration()
            session.sessionPreset = .vga640x480   // small and quick: all we need is where your face is
            if session.canAddInput(input) { session.addInput(input) }
            let out = AVCaptureVideoDataOutput(); out.alwaysDiscardsLateVideoFrames = true
            out.setSampleBufferDelegate(self, queue: queue)
            if session.canAddOutput(out) { session.addOutput(out) }
            session.commitConfiguration()
            configured = true
        }
        queue.async { self.session.startRunning() }
        state = .on
    }

    func captureOutput(_ output: AVCaptureOutput, didOutput sb: CMSampleBuffer, from connection: AVCaptureConnection) {
        guard let pb = CMSampleBufferGetImageBuffer(sb) else { return }
        let req = VNDetectFaceLandmarksRequest()
        try? VNImageRequestHandler(cvPixelBuffer: pb, orientation: .up, options: [:]).perform([req])
        guard let face = (req.results as? [VNFaceObservation])?.max(by: { $0.boundingBox.width < $1.boundingBox.width }), let lm = face.landmarks else { return }
        func centre(_ r: VNFaceLandmarkRegion2D?) -> CGPoint? {
            guard let r, r.pointCount > 0 else { return nil }
            let p = r.normalizedPoints, n = CGFloat(p.count)
            return CGPoint(x: p.reduce(0) { $0 + $1.x } / n, y: p.reduce(0) { $0 + $1.y } / n)
        }
        guard let le = centre(lm.leftEye), let re = centre(lm.rightEye), let nose = centre(lm.nose) else { return }
        let eyeDist = max(abs(Float(le.x - re.x)), 0.05), eyeMidX = Float(le.x + re.x) / 2, eyeMidY = Float(le.y + re.y) / 2
        // The camera image is not mirrored, so the user's RIGHT is the image's LEFT. Nose shifted to image-left of the eyes = turned to your right.
        let yawRatio = (Float(nose.x) - eyeMidX) / eyeDist, pitchRatio = (eyeMidY - Float(nose.y)) / eyeDist
        rawYaw = -asin(max(-0.95, min(0.95, yawRatio / 0.6)))
        rawPitch = -pitchRatio * 0.5                                  // chin up: the nose rides closer to the eyes in the image
        let w = Float(face.boundingBox.width), cx = Float(face.boundingBox.midX), cy = Float(face.boundingBox.midY)
        rawX = -(cx - 0.5) * 0.16 / max(w, 0.05)                      // metres, using a ~16 cm face as the ruler; image-left = your right
        rawY = (cy - 0.5) * 0.16 / max(w, 0.05)
        rawZ = 0.5 * (1 - 0.15 / max(w, 0.05))                        // leaning in makes the face bigger
        seen = ProcessInfo.processInfo.systemUptime
    }

    func update(_ dt: Float, now: Double) {
        let present = enabled && state == .on && now - seen < 0.8, g = prefs.f(.headGain)
        yaw = cYaw.feed(invYaw ? -rawYaw : rawYaw, present: present, dt: dt, dead: 0.02, gain: 0.8 * g, limit: 0.20, maxRate: 0.5)
        pitch = cPitch.feed(invPitch ? -rawPitch : rawPitch, present: present, dt: dt, dead: 0.02, gain: 0.7 * g, limit: 0.12, maxRate: 0.35)
        lx = cX.feed(rawX, present: present, dt: dt, dead: 0.012, gain: 0.9 * g, limit: 0.10, maxRate: 0.25)
        ly = cY.feed(rawY, present: present, dt: dt, dead: 0.012, gain: 0.9 * g, limit: 0.05, maxRate: 0.15)
        lz = cZ.feed(rawZ, present: present, dt: dt, dead: 0.012, gain: 0.9 * g, limit: 0.08, maxRate: 0.2)
    }

    var status: String {
        if !enabled { return "HEAD off" }
        switch state {
        case .off: return "HEAD n/a"
        case .denied: return "HEAD: allow the camera"
        case .on: return ProcessInfo.processInfo.systemUptime - seen < 0.8 ? String(format: "HEAD %+.0f° %+.0f°", yaw * 180 / Float.pi, pitch * 180 / Float.pi) : "HEAD: no face"
        }
    }
}

// MARK: - Music: the disco beams flash on a beat drop
// The microphone hears the music coming out of the speakers, so it works with any player. Only the bass matters: two cascaded one-pole
// low-passes at ~140 Hz, measured as RMS over ~20 ms. A "drop" = the bass falls away for a while (a breakdown), then comes back hard.
struct DropDetector {
    var fast = 0.0, mid = 0.0, slow = 0.0, preLull = 0.0, lullFor = 0.0, lullStart = 0.0, lastDrop = -100.0, t = 0.0
    var inLull = false, floor = 0.01   // floor: ignore room noise (music through the speakers reads 0.03-0.12)
    mutating func feed(_ level: Double, dt: Double) -> Bool {
        t += dt
        fast += (level - fast) * (1 - exp(-dt / 0.12)); mid += (level - mid) * (1 - exp(-dt / 1.5)); slow += (level - slow) * (1 - exp(-dt / 12))
        if !inLull {
            if slow > floor && mid < 0.35 * slow { lullFor += dt; if lullFor > 1 { inLull = true; preLull = slow; lullStart = t } } else { lullFor = 0 }
            return false
        }
        if mid > 0.8 * preLull || t - lullStart > 45 { inLull = false; lullFor = 0; return false }   // faded back in slowly, or the music just stopped
        if fast > 0.7 * preLull && fast > 2.5 * mid && fast > floor && t - lastDrop > 15 { inLull = false; lullFor = 0; lastDrop = t; return true }
        return false
    }
}

// The analyser. Sixteen band-pass filters, half an octave apart from 50 Hz to 14 kHz, run over the music sample by sample, so nothing waits for a
// window to fill. Three groups of them watch for HITS: LOW (kick, dhol), MID (tabla, voice, harmonium) and HIGH (hi-hats, shakers, bells, claps),
// because Indian music lives as much in the treble as in the bass. A hit is a sudden rise in a group's level within the last 40 ms, so a quick run
// of tabla or hi-hat notes registers note by note, while a held chord or a steady drone never does.
func zeroed(_ n: Int) -> UnsafeMutablePointer<Float> { let p = UnsafeMutablePointer<Float>.allocate(capacity: n); p.initialize(repeating: 0, count: n); return p }
final class BandBank {
    let b0, a1, a2, z1, z2, z3, z4, env, w: UnsafeMutablePointer<Float>   // band-pass coefficients, the state of its two stages, the fast level of each band, and its display weight
    let decay: Float
    init(sampleRate sr: Float) {
        b0 = zeroed(16); a1 = zeroed(16); a2 = zeroed(16); z1 = zeroed(16); z2 = zeroed(16); z3 = zeroed(16); z4 = zeroed(16); env = zeroed(16); w = zeroed(16)
        decay = exp(-1 / (sr * 0.012))   // a band's level falls away over ~12 ms
        for k in 0..<16 {
            let f = min(50 * pow(280, Float(k) / 15), sr * 0.45), w0 = 2 * Float.pi * f / sr, al = sin(w0) / (2 * 2.4), a0 = 1 + al
            b0[k] = al / a0; a1[k] = -2 * cos(w0) / a0; a2[k] = (1 - al) / a0
            w[k] = pow(f / 200, 0.4)   // music falls away toward the treble, so the display lifts it to read flat
        }
    }
    deinit { for p in [b0, a1, a2, z1, z2, z3, z4, env, w] { p.deallocate() } }
    func feed(_ x: Float) {
        for k in 0..<16 {
            let y1 = b0[k] * x + z1[k]                  // two band-pass stages in a row: steep skirts, so a loud kick does not leak into the treble
            z1[k] = z2[k] - a1[k] * y1
            z2[k] = -b0[k] * x - a2[k] * y1
            let y = b0[k] * y1 + z3[k]
            z3[k] = z4[k] - a1[k] * y
            z4[k] = -b0[k] * y1 - a2[k] * y
            env[k] = max(abs(y), env[k] * decay)
        }
    }
}

// One group's hit detector, stepped every 5 ms: the group's level against the loudest it has been lately (0...1), and how much it rose in the last 40 ms.
struct HitBand {
    var pk: Float = 0, fluxAvg: Float = 0, avg: Float = 0, out: Float = 0, level: Float = 0, last: Float = -1, clock: Float = 0, pos = 0
    var ring = [Float](repeating: 0, count: 16)
    mutating func feed(_ x: Float, dt: Float, thr: Float, floor: Float, fade: Float) -> Bool {
        clock += dt
        pk = max(x, pk * exp(-dt / 6))                          // the loudest it has been recently, forgotten over ~6 s
        level = pk > floor ? min(1, x / pk) : 0
        let back = ring[(pos + 8) % 16]                         // its level 8 steps (40 ms) ago
        ring[pos] = level; pos = (pos + 15) % 16
        let flux = max(0, level - back)                         // how much it has risen since
        fluxAvg += (flux - fluxAvg) * (1 - exp(-dt / 0.4))     // how much it usually rises: dense rhythms raise the bar a little
        let ratio = x / max(avg, floor)                         // against its average over the last quarter second: steady noise and held notes sit near 1
        avg += (x - avg) * (1 - exp(-dt / 0.25))
        out *= exp(-dt / fade)
        guard flux > max(0.12, 2.2 * fluxAvg), ratio > 1.8, level > thr, clock - last > 0.05 else { return false }   // 50 ms apart at the quickest
        out = max(out, min(1, 0.4 + flux * 1.3)); last = clock
        return true
    }
}

final class MusicListener: NSObject, SCStreamOutput, SCStreamDelegate {
    enum State { case off, denied, on }
    enum Source { case none, tap, system, mic }
    struct Frame { var b: Float = 0, m: Float = 0, t: Float = 0, seed: Float = 0, spec = SIMD16<Float>() }   // one 5 ms step of what the analyser found: the three flashes, the hit number, the 16 band levels
    let engine = AVAudioEngine()
    var det = DropDetector(), state = State.off, source = Source.none, level: Float = 0
    var dc: Float = 0, lp1: Float = 0, lp2: Float = 0   // the bass low-pass (35-140 Hz) the drop detector listens through
    var bank = BandBank(sampleRate: 48000), bankRate: Float = 48000, sub = 0
    var lowBand = HitBand(), midBand = HitBand(), highBand = HitBand()
    var eqBass: Float = 0, eqMid: Float = 0, eqTreble: Float = 0, hitSeed: Float = 0   // flashes (0...1, fading) for kick/dhol, tabla/voice and hi-hats/bells; a number that changes with every hit
    var hitsLow = 0, hitsMid = 0, hitsHigh = 0   // how many hits each group has found (for the tests)
    var lvLow: Float = 0, lvMid: Float = 0, lvHigh: Float = 0, maxB: Float = 0, maxT: Float = 0, onB = 0, onT = 0, nBuf = 0, thr: Float = 0.75   // thr: how loud (vs the recent peak) a hit must be to flash
    let spec = zeroed(16), mono = zeroed(8192)   // the 16 band levels (0...1) for the horizon visualiser, written here and read by the renderer; a mono mix of each chunk
    var gRef: Float = 0.001, stream: SCStream?
    var tapID = AudioObjectID(kAudioObjectUnknown), aggID = AudioObjectID(kAudioObjectUnknown), tapProc: AudioDeviceIOProcID?, tapHeard = false, tapStart = 0.0
    let ring: UnsafeMutablePointer<Frame> = { let p = UnsafeMutablePointer<Frame>.allocate(capacity: 128); p.initialize(repeating: Frame(), count: 128); return p }()   // the last 640 ms of analysis
    var ringAt = 0, outLatency: Float = 0, trim: Float = 0   // trim: extra delay you set yourself (settings)
    // Bluetooth speakers and headphones play the sound late, so the lights would be early: they wait for as long as the output says it lags (less what the capture itself takes).
    var delay: Float { max(0, outLatency - (source == .tap ? 0.035 : 0.06)) + trim }
    func frame() -> Frame { ring[(ringAt - 1 - min(Int(delay / 0.005), 126)) & 127] }   // what the visuals should show now
    var onDrop: () -> Void = {}
    var lastAgeMs = 0.0, lastBufMs = 0.0, lastCall = 0.0, traceN = 0, traceHot = false

    init(enabled: Bool) {
        super.init()
        guard enabled else { return }
        if !startTap() { Task { await startSystem() } }
    }

    // First choice: a Core Audio tap on everything the other apps play (macOS 14.2+). It is the sound before the volume knob, so it works at any volume
    // and with headphones; it comes in slices of about 5 ms that arrive ~25 ms after they are mixed (ScreenCaptureKit's 20 ms chunks take about twice
    // that, and come after the volume knob), the game's own sounds are left out, and macOS asks for "System Audio Recording Only", not for the screen.
    func startTap() -> Bool {
        guard #available(macOS 14.2, *) else { return false }
        let sys = AudioObjectID(kAudioObjectSystemObject)
        func get<T>(_ obj: AudioObjectID, _ sel: AudioObjectPropertySelector, _ v: inout T, _ scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal) -> Bool {
            var a = AudioObjectPropertyAddress(mSelector: sel, mScope: scope, mElement: kAudioObjectPropertyElementMain), size = UInt32(MemoryLayout<T>.size)
            return AudioObjectGetPropertyData(obj, &a, 0, nil, &size, &v) == noErr
        }
        var out = AudioDeviceID(0), cf: Unmanaged<CFString>?
        guard get(sys, kAudioHardwarePropertyDefaultOutputDevice, &out), out != 0, get(out, kAudioDevicePropertyDeviceUID, &cf), let uid = cf?.takeRetainedValue() as String? else { return false }
        var me = AudioObjectID(kAudioObjectUnknown), pid = getpid(), size = UInt32(MemoryLayout<AudioObjectID>.size)
        var pa = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyTranslatePIDToProcessObject, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        AudioObjectGetPropertyData(sys, &pa, UInt32(MemoryLayout<pid_t>.size), &pid, &size, &me)
        let desc = CATapDescription(stereoGlobalTapButExcludeProcesses: me != kAudioObjectUnknown ? [me] : [])
        desc.uuid = UUID(); desc.isPrivate = true; desc.muteBehavior = .unmuted; desc.name = "Ghat Roads music"
        guard AudioHardwareCreateProcessTap(desc, &tapID) == noErr else { return false }
        let agg: [String: Any] = [kAudioAggregateDeviceNameKey: "Ghat Roads music", kAudioAggregateDeviceUIDKey: UUID().uuidString, kAudioAggregateDeviceMainSubDeviceKey: uid,
                                  kAudioAggregateDeviceIsPrivateKey: true, kAudioAggregateDeviceIsStackedKey: false, kAudioAggregateDeviceTapAutoStartKey: true,
                                  kAudioAggregateDeviceSubDeviceListKey: [[kAudioSubDeviceUIDKey: uid]],
                                  kAudioAggregateDeviceTapListKey: [[kAudioSubTapDriftCompensationKey: true, kAudioSubTapUIDKey: desc.uuid.uuidString]]]
        var fmt = AudioStreamBasicDescription()
        guard AudioHardwareCreateAggregateDevice(agg as CFDictionary, &aggID) == noErr, get(tapID, kAudioTapPropertyFormat, &fmt), fmt.mSampleRate > 0 else { stopTap(); return false }
        var frames: UInt32 = 256, ba = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyBufferFrameSize, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        AudioObjectSetPropertyData(aggID, &ba, 0, nil, UInt32(MemoryLayout<UInt32>.size), &frames)   // 5 ms slices (it keeps its own size if it will not take this one)
        let sr = Float(fmt.mSampleRate), chans = max(Int(fmt.mChannelsPerFrame), 1), planar = fmt.mFormatFlags & kAudioFormatFlagIsNonInterleaved != 0
        let made = AudioDeviceCreateIOProcIDWithBlock(&tapProc, aggID, DispatchQueue(label: "music.tap", qos: .userInteractive)) { [self] _, inData, _, _, _ in
            let bufs = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: inData))
            guard let first = bufs.first, let p = first.mData?.assumingMemoryBound(to: Float.self) else { return }
            let ch = planar ? 1 : chans, n = min(Int(first.mDataByteSize) / MemoryLayout<Float>.size / ch, 8192)
            if planar, bufs.count >= 2, let q = bufs[1].mData?.assumingMemoryBound(to: Float.self) { for i in 0..<n { mono[i] = 0.5 * (p[i] + q[i]) } }
            else if ch >= 2 { for i in 0..<n { mono[i] = 0.5 * (p[i * ch] + p[i * ch + 1]) } }
            else { for i in 0..<n { mono[i] = p[i] } }
            if !tapHeard { for i in 0..<n where mono[i] != 0 { tapHeard = true; break } }
            process(mono, n, 1, sr, gate: false)
        }
        guard made == noErr, let proc = tapProc, AudioDeviceStart(aggID, proc) == noErr else { stopTap(); return false }
        // how late the sound itself comes out of this output (a few ms for the built-in speakers, a tenth of a second or more over Bluetooth)
        var lat: UInt32 = 0, safety: UInt32 = 0, buf: UInt32 = 0
        _ = get(out, kAudioDevicePropertyLatency, &lat, kAudioObjectPropertyScopeOutput); _ = get(out, kAudioDevicePropertySafetyOffset, &safety, kAudioObjectPropertyScopeOutput); _ = get(out, kAudioDevicePropertyBufferFrameSize, &buf)
        outLatency = Float(lat + safety + buf) / sr
        det.floor = 0.0015; source = .tap; state = .on; tapHeard = false; tapStart = ProcessInfo.processInfo.systemUptime
        if debug { print(String(format: "music: live tap on %@, %.0f Hz, output is %.0f ms late, lights wait %.0f ms", uid, sr, outLatency * 1000, delay * 1000)); fflush(stdout) }
        if !watching {   // another output is chosen (headphones in, AirPods on): tap that one instead
            watching = true
            var da = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyDefaultOutputDevice, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
            AudioObjectAddPropertyListenerBlock(sys, &da, DispatchQueue.main) { [self] _, _ in
                guard source == .tap || source == .none else { return }
                stopTap(); source = .none; state = .off
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { if self.source == .none && !self.startTap() { Task { await self.startSystem() } } }
            }
        }
        return true
    }
    var watching = false
    func stopTap() {
        if let proc = tapProc { AudioDeviceStop(aggID, proc); AudioDeviceDestroyIOProcID(aggID, proc); tapProc = nil }
        if aggID != kAudioObjectUnknown { AudioHardwareDestroyAggregateDevice(aggID); aggID = AudioObjectID(kAudioObjectUnknown) }
        if tapID != kAudioObjectUnknown, #available(macOS 14.2, *) { AudioHardwareDestroyProcessTap(tapID); tapID = AudioObjectID(kAudioObjectUnknown) }
    }

    // Where the music comes from: first choice is the system's own digital audio (ScreenCaptureKit: exactly what is playing, before the volume
    // knob, 20 ms chunks, and the game's own sound excluded), so it works at any volume and with headphones. If that is not allowed it falls back
    // to the microphone hearing the speakers.
    func startSystem() async {
        do {
            let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
            guard let display = content.displays.first else { throw NSError(domain: "music", code: 1) }
            let cfg = SCStreamConfiguration()
            cfg.capturesAudio = true; cfg.excludesCurrentProcessAudio = true; cfg.sampleRate = 48000; cfg.channelCount = 2
            cfg.width = 2; cfg.height = 2; cfg.minimumFrameInterval = CMTime(value: 1, timescale: 1)   // we only want the audio
            let st = SCStream(filter: SCContentFilter(display: display, excludingWindows: []), configuration: cfg, delegate: self)
            try st.addStreamOutput(self, type: .audio, sampleHandlerQueue: DispatchQueue(label: "music.system", qos: .userInteractive))
            try await st.startCapture()
            stream = st; det.floor = 0.0015; source = .system; state = .on; retries = 0   // digital levels are clean: a much lower floor than the mic
        } catch {
            if debug { print("system audio unavailable (\(error)); trying the mic"); fflush(stdout) }
            DispatchQueue.main.async { self.startMicIfAllowed() }
        }
    }

    func stream(_ s: SCStream, didOutputSampleBuffer sb: CMSampleBuffer, of type: SCStreamOutputType) {
        guard type == .audio, sb.isValid, let desc = sb.formatDescription?.audioStreamBasicDescription else { return }
        if musicTrace {   // test aid: how old is the audio when it reaches us, and how big are the chunks?
            let now = CMClockGetTime(CMClockGetHostTimeClock()).seconds, pts = sb.presentationTimeStamp.seconds, dur = sb.duration.seconds
            lastAgeMs = (now - (pts + dur)) * 1000; lastBufMs = dur * 1000; traceN += 1
            if traceN % 50 == 1 { print(String(format: "TRACE chunk %.1f ms, delivered %.1f ms after its last sample, %.1f ms since the previous chunk", lastBufMs, lastAgeMs, (now - lastCall) * 1000)); fflush(stdout) }
            lastCall = now
        }
        try? sb.withAudioBufferList { abl, _ in
            let bufs = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: abl.unsafePointer))
            guard let first = bufs.first, let p = first.mData?.assumingMemoryBound(to: Float.self) else { return }
            let ch = max(Int(first.mNumberChannels), 1), n = min(Int(first.mDataByteSize) / MemoryLayout<Float>.size / ch, 8192)
            if bufs.count >= 2, let q = bufs[1].mData?.assumingMemoryBound(to: Float.self) { for i in 0..<n { mono[i] = 0.5 * (p[i] + q[i]) } }   // planar stereo: a hit panned to one side still counts
            else if ch >= 2 { for i in 0..<n { mono[i] = 0.5 * (p[i * ch] + p[i * ch + 1]) } }
            else { for i in 0..<n { mono[i] = p[i] } }
            process(mono, n, 1, Float(desc.mSampleRate), gate: false)
        }
    }
    var retries = 0
    func stream(_ s: SCStream, didStopWithError error: Error) {
        state = .off; source = .none; stream = nil
        if debug { print("system audio stopped (\(error))"); fflush(stdout) }
        DispatchQueue.main.async {
            guard self.source == .none, self.stream == nil else { return }   // the system tells us more than once; one answer is enough
            if self.retries < 3 { self.retries += 1; DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { Task { if self.source == .none && self.stream == nil { await self.startSystem() } } } }
            else { self.startMicIfAllowed() }
        }
    }

    func startMicIfAllowed() {
        guard source != .mic else { return }
        switch AVCaptureDevice.authorizationStatus(for: .audio) {
        case .authorized: startMic()
        case .notDetermined: AVCaptureDevice.requestAccess(for: .audio) { ok in DispatchQueue.main.async { if ok { self.startMic() } else { self.state = .denied } } }
        default: state = .denied
        }
    }
    func startMic() {
        guard source != .mic, !engine.isRunning else { return }   // a second tap on the same input throws and takes the game down
        let input = engine.inputNode, fmt = input.outputFormat(forBus: 0)
        guard fmt.sampleRate > 0, fmt.channelCount > 0 else { return }
        input.removeTap(onBus: 0)
        let sr = Float(fmt.sampleRate)
        input.installTap(onBus: 0, bufferSize: 1024, format: fmt) { [self] buf, _ in
            guard let ch = buf.floatChannelData?[0] else { return }
            process(ch, Int(buf.frameLength), 1, sr, gate: true)
        }
        do { try engine.start(); det.floor = 0.01; source = .mic; state = .on } catch { state = .off }
    }

    // Every sample goes through the filter bank; every 5 ms the groups are stepped and the display levels updated. The old bass low-pass (a high-pass at
    // 35 Hz first, so a constant DC offset cannot swamp it, then two one-pole low-passes at 140 Hz) still feeds the drop detector, which wants a slow bass level.
    func process(_ p: UnsafePointer<Float>, _ n: Int, _ step: Int, _ sr: Float, gate: Bool) {
        if sr != bankRate { bank = BandBank(sampleRate: sr); bankRate = sr; sub = 0 }
        let a = 1 - exp(-2 * Float.pi * 140 / sr), hp = 1 - exp(-2 * Float.pi * 35 / sr)
        let nSub = max(1, Int(sr * 0.005)), dtSub = Float(nSub) / sr, mic = source == .mic
        let mute = gate && (game.snd.thump > 0.02 || game.snd.zap > 0.02 || game.snd.honking || game.snd.rumbling)   // via the mic, the game's own thuds and horns would be heard too
        var sum: Float = 0
        for i in 0..<n {
            let x = p[i * step]
            dc += hp * (x - dc); lp1 += a * (x - dc - lp1); lp2 += a * (lp1 - lp2); sum += lp2 * lp2
            bank.feed(x)
            sub += 1
            if sub >= nSub { sub = 0; if !mute { analyse(dtSub, mic) } }
        }
        level = (sum / Float(max(n, 1))).squareRoot()
        if mute { return }
        maxB = max(maxB, eqBass); maxT = max(maxT, eqTreble)
        nBuf += 1; if eqBass > 0.34 { onB += 1 }; if eqTreble > 0.34 { onT += 1 }   // duty cycle, for tuning (--debug)
        if musicTrace && eqBass > 0.34 && !traceHot { traceHot = true; print(String(format: "TRACE bass hit %.2f: chunk %.1f ms, %.1f ms old, host %.3f", eqBass, lastBufMs, lastAgeMs, CMClockGetTime(CMClockGetHostTimeClock()).seconds)); fflush(stdout) } else if eqBass < 0.1 { traceHot = false }
        if det.feed(Double(level), dt: Double(Float(n) / sr)) { onDrop() }
    }

    func analyse(_ dt: Float, _ mic: Bool) {
        let e = bank.env, m: Float = mic ? 6 : 1
        var xl: Float = 0, xm: Float = 0, xh: Float = 0
        for k in 0...3 { xl += e[k] * e[k] }
        for k in 4...10 { xm += e[k] * e[k] }
        for k in 11...15 { xh += e[k] * e[k] }
        let f1 = lowBand.feed(xl.squareRoot(), dt: dt, thr: thr * 0.55, floor: 0.0008 * m, fade: 0.14)
        let f2 = midBand.feed(xm.squareRoot(), dt: dt, thr: thr * 0.45, floor: 0.0006 * m, fade: 0.11)
        let f3 = highBand.feed(xh.squareRoot(), dt: dt, thr: thr * 0.45, floor: 0.0004 * m, fade: 0.09)
        eqBass = lowBand.out; eqMid = midBand.out; eqTreble = highBand.out
        lvLow = lowBand.level; lvMid = midBand.level; lvHigh = highBand.level
        if f1 { hitsLow += 1 }; if f2 { hitsMid += 1 }; if f3 { hitsHigh += 1 }
        if f1 || f2 || f3 { hitSeed = (hitSeed + 0.618034).truncatingRemainder(dividingBy: 97) }
        defer { var fr = Frame(b: eqBass, m: eqMid, t: eqTreble, seed: hitSeed); for k in 0..<16 { fr.spec[k] = spec[k] }; ring[ringAt & 127] = fr; ringAt &+= 1 }
        var top: Float = 0
        for k in 0..<16 { top = max(top, e[k] * bank.w[k]) }
        gRef = max(top, gRef * exp(-dt / 8))                    // the loudest the music has been lately, forgotten over ~8 s
        let ref = max(gRef, 0.0008 * m), fall = exp(-dt / 0.10)
        for k in 0..<16 {
            let db = 20 * log10(max(e[k] * bank.w[k], 1e-7) / ref)
            spec[k] = max(max(0, min(1, (db + 36) / 36)), spec[k] * fall)   // 36 dB of range, instant rise, ~100 ms fall
        }
    }

    var status: String {
        switch state {
        case .off: return "MUSIC n/a"
        case .denied: return "MUSIC: allow the mic to sync"
        case .on:
            func bar(_ v: Float) -> String { let k = max(0, min(4, Int(v * 4.99))); return String(repeating: "▮", count: k) + String(repeating: "▯", count: 4 - k) }
            if source == .tap && !tapHeard && ProcessInfo.processInfo.systemUptime - tapStart > 6 { return "MUSIC: silence so far · if a song is playing, allow System Audio Recording for Ghat Roads (System Settings › Privacy & Security)" }
            return "MUSIC (\(source == .tap ? "live" : source == .system ? "digital" : "mic")) BASS \(bar(lvLow)) MID \(bar(lvMid)) TREBLE \(bar(lvHigh)) EQ≥\(Int(thr * 100))%"
        }
    }
}

// MARK: - HUD (a mirror of the trackpad so you can see what your fingers are doing)
final class HUD: NSView {
    override func hitTest(_ p: NSPoint) -> NSView? { nil }
    override func draw(_ r: NSRect) {
        if let g = NSGraphicsContext.current?.cgContext {   // the HUD project's displays and the moving parts of the cockpit or the visor (HUDLayout.swift)
            g.saveGState(); g.translateBy(x: 0, y: bounds.height); g.scaleBy(x: 1, y: -1)
            HudLayout.draw(g, bounds.width, bounds.height, game.hudState()); g.restoreGState()
        }
        let box = NSRect(x: 24, y: 24, width: 260, height: 170)
        func R(_ x0: CGFloat, _ y0: CGFloat, _ x1: CGFloat, _ y1: CGFloat) -> NSRect {   // pad space (0...1) -> HUD box
            NSRect(x: box.minX + x0 * box.width, y: box.minY + y0 * box.height, width: (x1 - x0) * box.width, height: (y1 - y0) * box.height)
        }
        func label(_ t: String, _ r: NSRect, top: Bool = false) {
            (t as NSString).draw(at: NSPoint(x: r.minX + 8, y: top ? r.maxY - 16 : r.minY + 6), withAttributes: [.font: NSFont.systemFont(ofSize: 10, weight: .bold), .foregroundColor: NSColor(white: 1, alpha: 0.45)])
        }
        func fill(_ rect: NSRect, _ c: NSColor) { c.setFill(); NSBezierPath(rect: rect).fill() }
        NSColor(white: 0, alpha: 0.35).setFill(); NSBezierPath(roundedRect: box, xRadius: 14, yRadius: 14).fill()
        let hi = CGFloat(coastHi), lo = CGFloat(coastLo), reach = CGFloat(pedalReach)
        fill(R(0, 0, 0.5, 1), NSColor.systemBlue.withAlphaComponent(0.18))            // steering half
        fill(R(0.5, hi, 1, 1), NSColor.systemGreen.withAlphaComponent(0.15))          // accelerate
        fill(R(0.5, lo, 1, hi), NSColor(white: 1, alpha: 0.06))                       // coast
        fill(R(0.5, 0, 1, lo), NSColor.systemRed.withAlphaComponent(0.15))            // brake
        let sx = CGFloat(steerCentre) + CGFloat(input.steer) * CGFloat(steerReach)
        fill(R(sx - 0.01, 0, sx + 0.01, 1), .systemBlue)
        fill(R(0.5, hi, 1, hi + reach * CGFloat(input.throttle)), NSColor.systemGreen.withAlphaComponent(0.7))
        fill(R(0.5, lo - reach * CGFloat(input.brake), 1, lo), NSColor.systemRed.withAlphaComponent(0.7))
        ("Esc settings · R new road · F full screen · Shift boost · [ ] regen · Space horn · ? help" as NSString).draw(at: NSPoint(x: box.minX + 2, y: box.maxY + 6), withAttributes: [.font: NSFont.systemFont(ofSize: 10, weight: .medium), .foregroundColor: NSColor(white: 1, alpha: 0.4)])
        label("STEER  ◀ ▶", R(0, 0, 0.5, 1)); label("ACCEL  ▲", R(0.5, hi, 1, 1), top: true); label("COAST", R(0.5, lo, 1, hi)); label("BRAKE  ▼", R(0.5, 0, 1, lo))
        NSColor.white.setFill()
        for f in input.fingers {
            let c = R(CGFloat(f.x), CGFloat(f.y), CGFloat(f.x), CGFloat(f.y)).origin
            NSBezierPath(ovalIn: NSRect(x: c.x - 9, y: c.y - 9, width: 18, height: 18)).fill()
        }
        let rk = input.regenKW, live = rk > 2   // the motor is braking right now: the pips light up and the power it wins back shows under them
        ("REGEN \(input.regen)" as NSString).draw(at: NSPoint(x: 304, y: 74), withAttributes: [.font: NSFont.systemFont(ofSize: 10, weight: .bold), .foregroundColor: live ? NSColor.systemTeal : NSColor(white: 1, alpha: 0.5)])
        for i in 0..<4 {
            (i < input.regen ? (live ? NSColor(red: 0.55, green: 1, blue: 0.95, alpha: 1) : NSColor.systemTeal) : NSColor(white: 1, alpha: 0.15)).setFill()
            NSBezierPath(roundedRect: NSRect(x: 304 + CGFloat(i) * 16, y: 52, width: 12, height: 18), xRadius: 3, yRadius: 3).fill()
        }
        if live { ("⚡ \(Int(rk)) kW back" as NSString).draw(at: NSPoint(x: 304, y: 30), withAttributes: [.font: NSFont.monospacedDigitSystemFont(ofSize: 13, weight: .bold), .foregroundColor: NSColor.systemTeal]) }
        let hinge = input.lid > 0 ? "HINGE \(Int(input.lid))° → FOV \(Int(input.fov))°" : "HINGE n/a"
        ("\(hinge) · \(music.status) · \(head.status) · HAPTICS \(Haptics.on ? "on" : "off") · ALT \(Int(input.alt)) m · \(ghat.name) · ROAD #\(worldSeed)" as NSString).draw(at: NSPoint(x: box.minX + 2, y: box.maxY + 20), withAttributes: [.font: NSFont.systemFont(ofSize: 10, weight: .medium), .foregroundColor: NSColor(white: 1, alpha: 0.4)])
        let msg = ProcessInfo.processInfo.systemUptime < toastUntil ? toast : ""
        if !msg.isEmpty {
            let para = NSMutableParagraphStyle(); para.alignment = .center
            let w = bounds.width - 120, box2 = NSRect(x: 60, y: bounds.maxY - 110, width: w, height: 44)
            NSColor(white: 0, alpha: 0.55).setFill(); NSBezierPath(roundedRect: box2, xRadius: 12, yRadius: 12).fill()
            (msg as NSString).draw(in: box2.insetBy(dx: 12, dy: 11), withAttributes: [.font: NSFont.systemFont(ofSize: 16, weight: .bold), .foregroundColor: NSColor.systemTeal, .paragraphStyle: para])
        }
        let now = ProcessInfo.processInfo.systemUptime
        if input.speed > 9 && helpUntil > now + 1.5 && helpUntil < now + 30 { helpUntil = now + 1.5 }   // you are driving: the launch card has done its job
        if now < helpUntil {   // how to drive, in one card
            let w: CGFloat = 640, h: CGFloat = 347, card = NSRect(x: bounds.midX - w / 2, y: bounds.midY - h / 2 + 40, width: w, height: h)
            let path = NSBezierPath(roundedRect: card, xRadius: 18, yRadius: 18)
            NSColor(red: 0.03, green: 0.03, blue: 0.075, alpha: 0.9).setFill(); path.fill()
            NSColor(red: 0, green: 0.85, blue: 1, alpha: 0.6).setStroke(); path.lineWidth = 1.2; path.stroke()
            let mid = NSMutableParagraphStyle(); mid.alignment = .center
            ("GHAT ROADS" as NSString).draw(in: NSRect(x: card.minX, y: card.maxY - 56, width: w, height: 36), withAttributes: [.font: NSFont.systemFont(ofSize: 28, weight: .heavy), .foregroundColor: NSColor.white, .kern: 6.0, .paragraphStyle: mid])
            ("மலைப்பாதை  ·  ചുരം  ·  ಘಾಟಿ ರಸ್ತೆ  ·  ఘాట్ రోడ్డు" as NSString).draw(in: NSRect(x: card.minX, y: card.maxY - 86, width: w, height: 24), withAttributes: [.font: NSFont.systemFont(ofSize: 14, weight: .medium), .foregroundColor: NSColor(red: 1, green: 0.72, blue: 0.02, alpha: 1), .paragraphStyle: mid])
            let rows: [(String, String)] = [("STEER", "left half of the trackpad: slide left and right      (or  ← →  /  A D)"),
                                            ("GO · STOP", "right half: slide up to go, down to brake      (or  ↑ ↓  /  W S)"),
                                            ("BOOST", "hold Shift : full throttle, extra power, a higher top speed"),
                                            ("REGEN", "[  ]  or  Q  E : how hard the motor brakes when you lift"),
                                            ("HORN", "Space : traffic ahead in your lane moves over"),
                                            ("ROAD", "R : a new ghat    V : car or bike    F : full screen    Esc : settings    ? : this card"),
                                            ("MUSIC", "play a song in any app: the sky, the moon and the lights move to it")]
            for (k, r) in rows.enumerated() {
                let y = card.maxY - 122 - CGFloat(k) * 29
                (r.0 as NSString).draw(at: NSPoint(x: card.minX + 28, y: y), withAttributes: [.font: NSFont.systemFont(ofSize: 11, weight: .bold), .foregroundColor: NSColor(red: 0, green: 0.85, blue: 1, alpha: 1), .kern: 1.5])
                (r.1 as NSString).draw(at: NSPoint(x: card.minX + 124, y: y - 1), withAttributes: [.font: NSFont.systemFont(ofSize: 13, weight: .medium), .foregroundColor: NSColor(white: 1, alpha: 0.86)])
            }
        }
        if !NSApp.isActive && !auto && !overlay {   // started from somewhere that cannot hand it the focus: the trackpad only drives while this is the active app
            let para = NSMutableParagraphStyle(); para.alignment = .center
            let b = NSRect(x: bounds.midX - 250, y: bounds.midY - 30, width: 500, height: 60)
            NSColor(white: 0, alpha: 0.72).setFill(); NSBezierPath(roundedRect: b, xRadius: 14, yRadius: 14).fill()
            ("Click this window to take control" as NSString).draw(in: b.insetBy(dx: 12, dy: 16), withAttributes: [.font: NSFont.systemFont(ofSize: 20, weight: .bold), .foregroundColor: NSColor.systemTeal, .paragraphStyle: para])
        }
    }
}

// MARK: - Settings page (Esc or ⌘,)
// Every row of the table above, plus the actions that used to be keys. The game pauses behind it and the cursor comes back.
final class FlippedView: NSView { override var isFlipped: Bool { true } }

func flip(_ o: O) { prefs[o] = prefs.on(o) ? 0 : 1; applyPref(o) }
func nudge(_ o: O, _ d: Double) { if case .slider(let lo, let hi, _) = spec(o).kind { prefs[o] = min(hi, max(lo, prefs[o] + d)); applyPref(o) } }

// push one option into the running game (options the game reads every frame need nothing here)
func applyPref(_ o: O) {
    switch o {
    case .haptics: Haptics.on = prefs.on(.haptics)
    case .vehicle: game.setBike(prefs.i(.vehicle) == 1)
    case .regen: game.regen = prefs.i(.regen); input.regen = game.regen
    case .headOn: head.set(prefs.on(.headOn))
    case .headFlipX: head.invYaw = prefs.on(.headFlipX)
    case .headFlipY: head.invPitch = prefs.on(.headFlipY)
    case .headSmooth: HeadChannel.glide = prefs.f(.headSmooth)
    case .eqThr: music.thr = prefs.f(.eqThr)
    case .sync: music.trim = prefs.f(.sync) / 1000
    case .bloom: game.cam.camera!.bloomIntensity = CGFloat(1.3 * prefs.f(.bloom))
    case .retro: game.cam.camera!.vignettingIntensity = CGFloat(0.6 * prefs.f(.retro)); game.cam.camera!.grainIntensity = CGFloat(0.06 * prefs.f(.retro))
    case .aa: view.antialiasingMode = nomsaa ? .none : [SCNAntialiasingMode.none, .multisampling2X, .multisampling4X][min(prefs.i(.aa), 2)]
    case .fps: view.preferredFramesPerSecond = prefs.i(.fps) == 0 ? 60 : 120
    case .vol: game.snd.engine.mainMixerNode.outputVolume = auto ? 0 : prefs.f(.vol)
    default: break
    }
}

final class SettingsPage: NSView {
    enum Item { case header(NSTextField), row(O); var isHeader: Bool { if case .header = self { return true }; return false } }
    let cyan = NSColor(red: 0, green: 0.85, blue: 1, alpha: 1)
    let scroll = NSScrollView(), doc = FlippedView(), keys = NSTextField(wrappingLabelWithString: "")
    var items: [Item] = [], controls: [O: NSControl] = [:], labels: [O: NSTextField] = [:], values: [O: NSTextField] = [:]
    var buttons: [NSButton] = [], roadChanged = false
    var onClose: () -> Void = {}
    override var isFlipped: Bool { true }
    override var acceptsFirstResponder: Bool { true }

    func text(_ s: String, _ size: CGFloat, _ w: NSFont.Weight, _ c: NSColor) -> NSTextField {
        let t = NSTextField(labelWithString: s); t.font = .systemFont(ofSize: size, weight: w); t.textColor = c; return t
    }

    override init(frame: NSRect) {
        super.init(frame: frame)
        appearance = NSAppearance(named: .darkAqua); autoresizingMask = [.width, .height]
        var sec = ""
        for (n, o) in O.allCases.enumerated() {
            let s = spec(o)
            if s.sec != sec {
                sec = s.sec
                let h = text("", 11, .bold, cyan)
                h.attributedStringValue = NSAttributedString(string: sec, attributes: [.font: NSFont.systemFont(ofSize: 11, weight: .bold), .foregroundColor: cyan.withAlphaComponent(0.85), .kern: 2.0])
                doc.addSubview(h); items.append(.header(h))
            }
            let l = text(s.title + (s.road ? "  ↻" : ""), 13, .medium, NSColor(white: 0.9, alpha: 1)); doc.addSubview(l); labels[o] = l
            let v = text("", 12, .medium, cyan); v.alignment = .right; v.font = .monospacedDigitSystemFont(ofSize: 12, weight: .medium); doc.addSubview(v); values[o] = v
            let c: NSControl
            switch s.kind {
            case .slider(let lo, let hi, _):
                let sl = NSSlider(value: s.def, minValue: lo, maxValue: hi, target: self, action: #selector(changed(_:)))
                sl.trackFillColor = cyan; sl.isContinuous = true; c = sl
            case .toggle, .choice:
                var names = ["Off", "On"]
                if case .choice(let n) = s.kind { names = n }
                let sg = NSSegmentedControl(labels: names, trackingMode: .selectOne, target: self, action: #selector(changed(_:)))
                sg.segmentDistribution = .fillEqually; sg.selectedSegmentBezelColor = NSColor(red: 0, green: 0.5, blue: 0.68, alpha: 1); c = sg
            }
            c.tag = n; doc.addSubview(c); controls[o] = c; items.append(.row(o))
        }
        scroll.documentView = doc; scroll.drawsBackground = false; scroll.hasVerticalScroller = true; scroll.autohidesScrollers = true
        scroll.scrollerStyle = .overlay; scroll.borderType = .noBorder
        addSubview(scroll)
        let actions: [(String, Selector)] = [("New road", #selector(newRoad)), ("Re-centre head", #selector(recentre)), 
                                             ("Flash lights", #selector(flash)), ("Defaults", #selector(restoreDefaults)), ("Done", #selector(done))]
        for (t, sel) in actions {
            let b = NSButton(title: t, target: self, action: sel); b.bezelStyle = .rounded; addSubview(b); buttons.append(b)
        }
        buttons.last!.keyEquivalent = "\r"; buttons.last!.bezelColor = NSColor(red: 0, green: 0.5, blue: 0.68, alpha: 1)
        keys.stringValue = "Keys in the game:  R new road · Shift boost · [ ] or Q E regen · Space horn · T head tracking · Y U flip head left-right / up-down · B flash the sky · H haptics · - = flash level · F fullscreen"
        keys.font = .systemFont(ofSize: 11); keys.textColor = NSColor(white: 1, alpha: 0.38)
        addSubview(keys)
        needsLayout = true
    }
    required init?(coder: NSCoder) { fatalError() }

    var panel: NSRect {
        let w = min(bounds.width - 40, 1200), h = min(bounds.height - 40, 820)
        return NSRect(x: (bounds.width - w) / 2, y: (bounds.height - h) / 2, width: w, height: h)
    }
    override func setFrameSize(_ s: NSSize) { super.setFrameSize(s); needsLayout = true }
    override func layout() {
        super.layout()
        let p = panel, cols = p.width >= 1000 ? 2 : 1   // a wide window shows the sections in two columns, so it all fits without scrolling
        scroll.frame = NSRect(x: p.minX + 14, y: p.minY + 74, width: p.width - 28, height: p.height - 74 - 98)
        let W = max(scroll.contentSize.width, 520), colW = (W - CGFloat(cols - 1) * 28) / CGFloat(cols), rowH: CGFloat = 23, headH: CGFloat = 24
        var secs: [[Item]] = []
        for it in items { if it.isHeader { secs.append([]) }; secs[secs.count - 1].append(it) }
        func tall(_ s: ArraySlice<[Item]>) -> CGFloat { s.reduce(0) { $0 + $1.reduce(0) { $0 + ($1.isHeader ? headH : rowH) } } }
        var split = secs.count, best = CGFloat.greatestFiniteMagnitude
        if cols == 2 { for k in 1..<secs.count { let m = max(tall(secs[..<k]), tall(secs[k...])); if m < best { best = m; split = k } } }
        var ys: [CGFloat] = [4, 4]
        for (n, sec) in secs.enumerated() {
            let c = n < split ? 0 : 1, x0 = CGFloat(c) * (colW + 28), labelW: CGFloat = colW > 600 ? 290 : 250
            for it in sec {
                switch it {
                case .header(let h): ys[c] += 10; h.frame = NSRect(x: x0 + 8, y: ys[c], width: 300, height: 16); ys[c] += headH - 10
                case .row(let o):
                    let y = ys[c], cx = x0 + labelW + 14
                    labels[o]!.frame = NSRect(x: x0 + 8, y: y + 3, width: labelW, height: 18)
                    let ctl = controls[o]!, segs = (ctl as? NSSegmentedControl)?.segmentCount ?? 0
                    ctl.frame = NSRect(x: cx, y: y + 1, width: ctl is NSSlider ? x0 + colW - cx - 84 : min(CGFloat(segs) * 78, x0 + colW - cx - 8), height: 22)
                    values[o]!.frame = NSRect(x: x0 + colW - 76, y: y + 4, width: 72, height: 16)
                    ys[c] += rowH
                }
            }
        }
        doc.frame = NSRect(x: 0, y: 0, width: W, height: max(ys[0], ys[1]) + 8)
        keys.frame = NSRect(x: p.minX + 22, y: p.maxY - 92, width: p.width - 44, height: 34)
        var x = p.minX + 22
        for b in buttons.dropLast(2) { b.sizeToFit(); b.frame.origin = NSPoint(x: x, y: p.maxY - 48); x += b.frame.width + 8 }
        var rx = p.maxX - 22
        for b in buttons.suffix(2).reversed() { b.sizeToFit(); rx -= b.frame.width; b.frame.origin = NSPoint(x: rx, y: p.maxY - 48); rx -= 8 }
    }
    override func draw(_ r: NSRect) {
        NSColor(white: 0, alpha: 0.72).setFill(); NSBezierPath(rect: bounds).fill()
        let p = panel, path = NSBezierPath(roundedRect: p, xRadius: 18, yRadius: 18)
        NSColor(red: 0.03, green: 0.03, blue: 0.075, alpha: 0.97).setFill(); path.fill()
        cyan.withAlphaComponent(0.55).setStroke(); path.lineWidth = 1.2; path.stroke()
        ("SETTINGS" as NSString).draw(at: NSPoint(x: p.minX + 24, y: p.minY + 20), withAttributes: [.font: NSFont.systemFont(ofSize: 22, weight: .heavy), .foregroundColor: NSColor.white, .kern: 3.0])
        ("Esc closes · changes apply at once · ↻ shapes the road itself, so a new road starts when you close this page" as NSString)
            .draw(at: NSPoint(x: p.minX + 24, y: p.minY + 52), withAttributes: [.font: NSFont.systemFont(ofSize: 11), .foregroundColor: NSColor(white: 1, alpha: 0.45)])
        NSColor(white: 1, alpha: 0.08).setFill(); NSBezierPath(rect: NSRect(x: p.minX + 22, y: p.minY + 72, width: p.width - 44, height: 1)).fill()
        NSBezierPath(rect: NSRect(x: p.minX + 22, y: p.maxY - 98, width: p.width - 44, height: 1)).fill()
    }

    func sync() {   // read every control from the saved values (when the page opens)
        for o in O.allCases {
            if let sl = controls[o] as? NSSlider { sl.doubleValue = prefs[o] }
            else if let sg = controls[o] as? NSSegmentedControl { sg.selectedSegment = min(prefs.i(o), sg.segmentCount - 1) }
        }
        roadChanged = false; refresh()
    }
    func refresh() {   // value read-outs, and grey out what the current choices make pointless
        for o in O.allCases {
            let s = spec(o)
            if case .slider = s.kind { values[o]!.stringValue = String(format: s.fmt, prefs[o] * s.mul) }
            var on = true
            switch o {
            case .fov: on = !prefs.on(.fovAuto)
            case .headGain, .headSmooth, .headFlipX, .headFlipY: on = prefs.on(.headOn)
            case .eqThr: on = prefs.on(.light)
            default: break
            }
            let dim: CGFloat = on ? 1 : 0.35   // dimmed, not disabled (a disabled slider draws a ghost knob); it still remembers a value for later
            controls[o]!.alphaValue = dim; labels[o]!.alphaValue = dim; values[o]!.alphaValue = dim
        }
    }
    @objc func changed(_ c: NSControl) {
        let o = O.allCases[c.tag], s = spec(o)
        var x = 0.0
        if let sl = c as? NSSlider {
            x = sl.doubleValue
            if case .slider(_, _, let st) = s.kind, st > 0 { x = (x / st).rounded() * st; sl.doubleValue = x }
        } else if let sg = c as? NSSegmentedControl { x = Double(sg.selectedSegment) }
        prefs[o] = x; applyPref(o)
        if s.road { roadChanged = true }
        refresh()
    }
    @objc func newRoad() { roadChanged = false; game.needsReset = true; onClose() }
    @objc func recentre() { head.recentre() }
    @objc func flash() { onClose(); game.flashRequested = true }
    @objc func restoreDefaults() { for o in O.allCases { prefs[o] = spec(o).def; applyPref(o) }; sync(); roadChanged = true }
    @objc func done() { onClose() }
}

var page: SettingsPage!   // made once the window exists
func toggleSettings() {
    settingsOpen.toggle()
    if settingsOpen {
        input.steer = 0; input.throttle = 0; input.brake = 0; input.touching = false; input.fingers = []
        view.zones = [:]; view.held = []; view.keys()
        game.paused = true; page.frame = view.bounds; page.sync(); view.addSubview(page); capture(false); window.makeFirstResponder(page)
    } else {
        page.removeFromSuperview(); window.makeFirstResponder(view); game.paused = false; capture(true)
        if page.roadChanged { page.roadChanged = false; game.needsReset = true }   // road options only mean something on a new road
    }
}

// MARK: - World (procedural ghat road)
// Every run gets its own random road: the seed shifts the phases and periods of the bends and hills, the hairpin spacing and every
// hash-driven detail (trees, hazards, peaks, stars). `--seed=N` replays one; R in the game rolls a new one.
var worldSeed = CommandLine.arguments.compactMap { $0.hasPrefix("--seed=") ? Int($0.dropFirst(7)) : nil }.first ?? Int.random(in: 1...999_999)
func rand01(_ n: Int) -> Float { hash(n) }   // inside NSObject subclasses `hash` means the instance method
func hash(_ n: Int) -> Float {
    var x = UInt32(truncatingIfNeeded: n &+ worldSeed &* 1_000_003) &* 2654435761
    x ^= x >> 15; x = x &* 2246822519; x ^= x >> 13
    return Float(x & 0xFFFF) / 65535
}

// MARK: - road generator: a mountain pass
// The road zig-zags up a mountainside, over a pass and down the far side. Legs run east-west along the contours and are joined by true
// 180-degree hairpins; every hairpin steps the road one turn further NORTH, so a leg can never run back into the one before it (the old random
// generators looped onto themselves). Climbing and descending sections have the mountain wall on one side and the drop on the other, and the
// two swap sides at every hairpin (and again on the descent), as on a real ghat road.
struct RoadShape {
    var startEast = true, legLen: Float = 600, rollPh: [Float] = [0, 0], nhMul: Float = 1
    init() {   // reads worldSeed through hash()
        startEast = hash(9001) < 0.5
        let style = min(prefs.i(.road), 2)   // Relaxed / Mountain / Switchback: longer legs and fewer hairpins, or shorter legs and more
        legLen = (340 + 260 * hash(9004)) * [1.5, 1, 0.65][style]   // how far each leg runs between hairpins on this road
        nhMul = [0.75, 1, 1.3][style]
        rollPh = [hash(9002) * 2 * Float.pi, hash(9003) * 2 * Float.pi]
    }
}
var road = RoadShape()

// Every road is one of the ghat roads of South India: its name is on the HUD, the hairpin boards count the way its own do (where the real road numbers its
// bends), and the milestones give the hill town at its top, in the state's own script and in English, the way milestones there alternate.
struct Ghat { let name, native, state, town, townNative: String; let bends: Int }
let ghats: [Ghat] = [
    Ghat(name: "KALHATTI GHAT", native: "கல்லட்டி மலைப்பாதை", state: "Tamil Nadu", town: "OOTY", townNative: "ஊட்டி", bends: 36),
    Ghat(name: "KOLLI HILLS GHAT", native: "கொல்லிமலை மலைப்பாதை", state: "Tamil Nadu", town: "KOLLI HILLS", townNative: "கொல்லிமலை", bends: 70),
    Ghat(name: "VALPARAI GHAT", native: "வால்பாறை மலைப்பாதை", state: "Tamil Nadu", town: "VALPARAI", townNative: "வால்பாறை", bends: 40),
    Ghat(name: "DHIMBAM GHAT", native: "திம்பம் மலைப்பாதை", state: "Tamil Nadu", town: "DHIMBAM", townNative: "திம்பம்", bends: 27),
    Ghat(name: "YERCAUD GHAT", native: "ஏற்காடு மலைப்பாதை", state: "Tamil Nadu", town: "YERCAUD", townNative: "ஏற்காடு", bends: 20),
    Ghat(name: "THAMARASSERY CHURAM", native: "താമരശ്ശേരി ചുരം", state: "Kerala", town: "WAYANAD", townNative: "വയനാട്", bends: 9),
    Ghat(name: "PONMUDI GHAT", native: "പൊന്മുടി", state: "Kerala", town: "PONMUDI", townNative: "പൊന്മുടി", bends: 22),
    Ghat(name: "MUNNAR GAP ROAD", native: "മൂന്നാർ", state: "Kerala", town: "MUNNAR", townNative: "മൂന്നാർ", bends: 0),
    Ghat(name: "AGUMBE GHAT", native: "ಆಗುಂಬೆ ಘಾಟಿ", state: "Karnataka", town: "AGUMBE", townNative: "ಆಗುಂಬೆ", bends: 14),
    Ghat(name: "CHARMADI GHAT", native: "ಚಾರ್ಮಾಡಿ ಘಾಟಿ", state: "Karnataka", town: "CHARMADI", townNative: "ಚಾರ್ಮಾಡಿ", bends: 0),
    Ghat(name: "MADIKERI GHAT", native: "ಮಡಿಕೇರಿ ಘಾಟಿ", state: "Karnataka", town: "MADIKERI", townNative: "ಮಡಿಕೇರಿ", bends: 0),
    Ghat(name: "TIRUMALA GHAT ROAD", native: "తిరుమల ఘాట్ రోడ్డు", state: "Andhra Pradesh", town: "TIRUMALA", townNative: "తిరుమల", bends: 0),
    Ghat(name: "ARAKU GHAT ROAD", native: "అరకు ఘాట్ రోడ్డు", state: "Andhra Pradesh", town: "ARAKU", townNative: "అరకు", bends: 0),
    Ghat(name: "SRISAILAM GHAT ROAD", native: "శ్రీశైలం ఘాట్ రోడ్డు", state: "Andhra Pradesh · Telangana", town: "SRISAILAM", townNative: "శ్రీశైలం", bends: 0),
]
var ghat: Ghat { ghats[abs(worldSeed) % ghats.count] }
// What stands beside a ghat road in the south, as boards on the verge: a small line over a big one
let roadBoards = ["KUMBAKONAM\nDEGREE COFFEE", "HOTEL\nMEALS READY", "ILANEER\nTENDER COCONUT", "FILTER\nKAAPI", "KERALA\nPAROTTA", "GHAT RULE\nUPHILL FIRST", "SOUND HORN\nAT BENDS",
                  "DO NOT FEED\nMONKEYS", "PLASTIC FREE\nGHATS", "HOT\nBAJJI · VADA", "NENDRAN\nBANANA CHIPS", "GO SLOW\nWILDLIFE", "DAVANGERE\nBENNE DOSA", "ANDHRA\nMEALS", "HYDERABADI\nBIRYANI"]
func roll(_ s: Float) -> Float { 3 * sin(s / 90 + road.rollPh[0]) + 1.5 * sin(s / 37 + road.rollPh[1]) }   // small rolling bumps on top of the climb
let climbGrade: Float = 0.15   // extra metres gained per metre of progress up the mountain on the bends (steepest at a hairpin's apex)
let legGrade: Float = 0.05     // the steady grade along the whole climb or descent, straight legs included: the road never stops going up or down
let floorY: Float = -80        // the lowlands: roads never go below about -6 m; open sides drop to this level, the Tron grid lies on it
let baseAlt: Float = 560       // the road starts 560 m above sea level: the altitude readout and the PASS signs add this to the world's height
func smooth(_ a: Float, _ b: Float, _ x: Float) -> Float { let t = clamp((x - a) / (b - a)); return t * t * (3 - 2 * t) }

// Which side is uphill, and how strongly: a mountain wall on the uphill side, a drop on the downhill side, both easing flat at a hairpin's apex.
// On a pass or valley stretch (sigma 0) both sides are walls.
func terrainMode(_ p: Pt) -> (l: Float, r: Float, cap: Float) {
    let a = abs(p.sigma), u = p.sigma * sin(p.th), f = 1 - 2 * p.ridge * (1 - a)   // u > 0: the right-hand side is uphill; f < 0 on a skyway: a drop on both sides
    var l = ((1 - a) - u) * f, r = ((1 - a) + u) * f
    if p.gorge > 0 {   // under a bridge a hillside wall first tapers away, then both sides open into a deep ravine
        let taper = 1 - smooth(0, 0.6, p.gorge), fall = smooth(0.45, 1, p.gorge)
        l = (l > 0 ? l * taper : l) * (1 - fall) - 7 * fall; r = (r > 0 ? r * taper : r) * (1 - fall) - 7 * fall
    }
    return (l, r, 54 - 28 * a)
}
func sideH(_ o: Float, _ m: Float, _ cap: Float) -> Float {   // terrain height at lateral offset o: wall (m > 0) or drop (m < 0)
    let d = max(abs(o) - 4, 0)
    if m >= 0 { return min(0.5 * d + 0.028 * d * d, cap) * m }
    return -(0.3 * d + 0.02 * d * d) * (m > -1 ? -m : 1 + (-m - 1) * smooth(2, 9, d))   // a ravine (m < -1) keeps a gentle shoulder for two metres, so a car off the edge can drive back, then falls away
}
func plunge(_ m: Float) -> Float { 1 - smooth(0, 0.5, m) }   // how far a side's outer edge falls away to the lowlands (1 = all the way)

struct Pt { var x, y, z, th: Float; var sigma: Float = 0, ridge: Float = 0, gorge: Float = 0 }   // sigma: +1 climbing hairpins, -1 descending, 0 pass/valley; ridge: 1 on a skyway; gorge: 1 under a bridge

// Colour zones: the sky, the fog and the hill wires drift between three neon palettes every ~2.4 km (dusk first, then a seeded walk).
struct Pal { var horizon, mid, top, wire, tree: SIMD3<Float> }
let palettes: [Pal] = [
    Pal(horizon: [1.0, 0.22, 0.55], mid: [0.36, 0.06, 0.52], top: [0.015, 0.01, 0.09], wire: [0.75, 0.1, 1.0], tree: [1.0, 0.1, 0.8]),     // dusk: hot pink horizon, violet hills
    Pal(horizon: [0.03, 0.42, 1.0], mid: [0.02, 0.12, 0.5], top: [0.0, 0.01, 0.08], wire: [0.2, 0.55, 1.0], tree: [0.2, 0.85, 1.0]),        // midnight: electric blue
    Pal(horizon: [1.0, 0.4, 0.05], mid: [0.5, 0.06, 0.22], top: [0.03, 0.005, 0.07], wire: [1.0, 0.35, 0.08], tree: [1.0, 0.55, 0.1]),      // ember: orange glow, crimson hills
]
let zoneLen: Float = 2400
func zoneIdx(_ k: Int) -> Int {   // which palette zone k uses: dusk first, then never the same twice in a row
    var z = 0
    if k > 0 { for j in 1...k { let r = Int(hash(7000 + j) * 3) % 3; z = r == z ? (r + 1) % 3 : r } }
    return z
}
func mix3(_ a: SIMD3<Float>, _ b: SIMD3<Float>, _ t: Float) -> SIMD3<Float> { a + (b - a) * t }
func enc(_ c: SIMD3<Float>) -> SIMD3<Float> {   // linear -> sRGB: SceneKit linearises NSColors, so the fog colour must be the encoded twin of the sky's linear horizon
    func e(_ x: Float) -> Float { x <= 0.0031308 ? 12.92 * x : 1.055 * pow(x, 1 / 2.4) - 0.055 }
    return [e(c.x), e(c.y), e(c.z)]
}

func mat(_ c: NSColor?) -> SCNMaterial {
    let m = SCNMaterial(); m.lightingModel = .constant; m.isDoubleSided = true
    m.diffuse.contents = c ?? NSColor.white
    return m
}
let vertexMat = mat(nil)
func wire(_ c: NSColor) -> SCNMaterial { let m = mat(c); m.fillMode = .lines; return m }
let wireMat = wire(.white)   // vertex colours supply the colour
// Retrowave pulses: bright waves roll outward from the car along the cyan rails and orange dashes, and the terrain wires shimmer with them.
let railPulse = """
#pragma body
float dist = length(_surface.position);
float wave = 0.5 + 0.5 * sin(dist * 0.12 - scn_frame.time * 7.0);
float rail = step(0.55, _surface.diffuse.g) * step(_surface.diffuse.r, 0.15) * step(0.7, _surface.diffuse.b);
float dash = step(0.9, _surface.diffuse.r) * step(_surface.diffuse.b, 0.12) * step(0.3, _surface.diffuse.g);
_surface.diffuse.rgb *= 1.0 + (rail + dash) * 0.4 * pow(wave, 3.0);
"""
let wirePulse = """
#pragma body
float dist = length(_surface.position);
float wave = 0.5 + 0.5 * sin(dist * 0.07 - scn_frame.time * 4.0);
_surface.diffuse.rgb *= 0.8 + 0.4 * pow(wave, 2.0);
"""
let pulsesOn: Void = { vertexMat.shaderModifiers = [.surface: railPulse]; wireMat.shaderModifiers = [.surface: wirePulse] }()
// The shoulder rails are a speed gauge: each shows how fast the bend beside it may be taken (World.cornerSpeed, carried in the rail's red channel as m/s / 100). The shader
// compares that with your speed: blue while you are slower, through violet and pink to red once you are too fast for it, and back to blue the moment you slow down.
// The rail and dash pulses are the same as above.
let roadShader = """
#pragma arguments
float4 drive;
#pragma body
float dist = length(_surface.position);
float wave = 0.5 + 0.5 * sin(dist * 0.12 - scn_frame.time * 7.0);
float rail = step(0.9, _surface.diffuse.g) * step(0.9, _surface.diffuse.b);
float dash = step(0.9, _surface.diffuse.r) * step(_surface.diffuse.b, 0.12) * step(0.3, _surface.diffuse.g);
float danger = smoothstep(0.88, 1.18, drive.x / max(_surface.diffuse.r * 100.0, 8.0));
float3 gauge = mix(float3(0.0, 0.58, 1.0), float3(0.55, 0.2, 1.0), smoothstep(0.0, 0.4, danger));
gauge = mix(gauge, float3(1.0, 0.1, 0.65), smoothstep(0.35, 0.7, danger));
gauge = mix(gauge, float3(1.0, 0.04, 0.08), smoothstep(0.65, 1.0, danger));
_surface.diffuse.rgb = mix(_surface.diffuse.rgb, gauge, rail);
_surface.diffuse.rgb *= 1.0 + (rail + dash) * 0.4 * pow(wave, 3.0);
"""
func gaugeColor(_ danger: Float) -> SIMD3<Float> {   // the same blue - violet - pink - red as the rail shader's, for the hood rails
    var c = mix3([0, 0.58, 1], [0.55, 0.2, 1], smooth(0, 0.4, danger))
    c = mix3(c, [1, 0.1, 0.65], smooth(0.35, 0.7, danger)); return mix3(c, [1, 0.04, 0.08], smooth(0.65, 1, danger))
}
let roadMat: SCNMaterial = {   // the asphalt, rails and dashes of every chunk: vertex colours, constant light, the rail pulses and the rails' speed gauge
    let m = mat(nil); m.shaderModifiers = [.surface: roadShader]
    m.setValue(SCNVector4(0, 0, 0, 0), forKey: "drive")
    return m
}()
// A coconut palm in wire: a leaning trunk under a crown of drooping fronds with their leaflets. Palms stand in the valleys; the cones are the conifers of the heights.
let palmGeo: SCNGeometry = {
    var P: [SIMD3<Float>] = [], idx: [Int32] = []
    func line(_ a: SIMD3<Float>, _ b: SIMD3<Float>) { idx.append(Int32(P.count)); P.append(a); idx.append(Int32(P.count)); P.append(b) }
    func trunk(_ u: Float) -> SIMD3<Float> { [0.9 * u * u, 8.5 * u, 0] }
    for k in 0..<6 { let u = Float(k) / 6, w = SIMD3<Float>(0.14, 0, 0); line(trunk(u), trunk(u + 1.0 / 6)); line(trunk(u) + w, trunk(u + 1.0 / 6) + w); line(trunk(u), trunk(u) + w) }
    let top = trunk(1)
    for f in 0..<9 {
        let a = Float(f) / 9 * 2 * Float.pi + 0.3, dir = SIMD3<Float>(cos(a), 0, sin(a)), side = SIMD3<Float>(-dir.z, 0, dir.x) * 0.4
        func frond(_ u: Float) -> SIMD3<Float> { top + dir * (3.4 * u) + SIMD3<Float>(0, 1.5 * sin(u * 2.6) - 2.4 * u * u, 0) }
        for k in 0..<5 { line(frond(Float(k) / 5), frond(Float(k + 1) / 5)) }
        for k in 1...4 { let c = frond(Float(k) / 5); line(c, c + side - SIMD3<Float>(0, 0.4, 0)); line(c, c - side - SIMD3<Float>(0, 0.4, 0)) }
    }
    let g = SCNGeometry(sources: [gsrc(P, .vertex, 3)], elements: [SCNGeometryElement(indices: idx, primitiveType: .line)])
    g.materials = [wire(NSColor(red: 1, green: 0.1, blue: 0.8, alpha: 1))]
    return g
}()
let treeCone: SCNCone = { let g = SCNCone(topRadius: 0, bottomRadius: 1.8, height: 7); g.radialSegmentCount = 5; g.materials = [wire(NSColor(red: 1, green: 0.1, blue: 0.8, alpha: 1))]; return g }()

// Road hazards are a pure function of the path row, so the chunk builder and the collision test always agree.
// kind 0 = crater (launches the car, slows it, breaks traction), kind 1 = a glitching pedestrian who crosses the road (slows the car).
struct Hazard { let kind: Int; let r, x, z: Float }
let forceScene: Int? = CommandLine.arguments.compactMap { $0.hasPrefix("--scene=") ? Int($0.dropFirst(8)) : nil }.first   // test aid: every 300 m block gets this kind of scene (0 pile-up, 1 rollover, 2 off the edge, 3 breakdown, 4 fight, 5 cows, 6 herd, 7 dogs)
let hazardScale: Float = CommandLine.arguments.compactMap { $0.hasPrefix("--hazards=") ? Float($0.dropFirst(10)) : nil }.first ?? 1   // test aid
let potholeRate: Float = 0.006, glitchRate: Float = 0.004   // chance per 2 m row: ~1 crater / 330 m, ~1 pedestrian / 500 m

// A real-looking crater: an irregular raised lip with a glowing crest, an inner slope falling into a black floor, cracks running out
// into the tarmac and a few chunks of debris, plus a soft glow so it can be spotted from far away.
let craterGlowMat: SCNMaterial = {
    let m = mat(nil)
    m.diffuse.contents = NSImage(size: NSSize(width: 128, height: 128), flipped: false) { _ in
        NSGradient(colors: [NSColor(red: 1, green: 0.25, blue: 0.75, alpha: 0.5), NSColor(red: 0.8, green: 0.1, blue: 0.6, alpha: 0.18), .clear],
                   atLocations: [0, 0.5, 1], colorSpace: .sRGB)!
            .draw(fromCenter: NSPoint(x: 64, y: 64), radius: 0, toCenter: NSPoint(x: 64, y: 64), radius: 64, options: [])
        return true }
    m.blendMode = .add; m.writesToDepthBuffer = false
    return m
}()
let debrisMat = mat(NSColor(red: 0.6, green: 0.12, blue: 0.5, alpha: 1))

func craterNode(_ seed: Int, _ r: Float, _ at: SIMD3<Float>) -> SCNNode {
    let n = 32, p1 = hash(seed * 3 + 1) * 2 * Float.pi, p2 = hash(seed * 3 + 2) * 2 * Float.pi
    func outline(_ k: Int) -> Float {   // the rim is never a perfect circle
        let a = Float(k % n) / Float(n) * 2 * Float.pi
        return r * (1 + 0.14 * (0.6 * sin(3 * a + p1) + 0.4 * sin(5 * a + p2)))
    }
    // rings from the outside in: radius factor, height, colour (outer slope, glowing crest, inner slope, black floor)
    let rings: [(f: Float, h: Float, c: SIMD4<Float>)] = [(1.45, 0.00, [0.12, 0.02, 0.2, 1]), (1.12, 0.19, [1.0, 0.25, 0.75, 1]),
                                                           (0.90, 0.05, [0.5, 0.06, 0.4, 1]), (0.60, 0.02, [0, 0, 0, 1])]
    var P = [SIMD3<Float>](), C = [SIMD4<Float>]()
    func v(_ j: Int, _ k: Int) -> SIMD3<Float> {
        let a = Float(k % n) / Float(n) * 2 * Float.pi, f = rings[j].f * outline(k)
        return [cos(a) * f, rings[j].h, sin(a) * f]
    }
    for j in 0..<rings.count - 1 {
        for k in 0..<n {
            let a = v(j, k), b = v(j, k + 1), c = v(j + 1, k + 1), d = v(j + 1, k), ca = rings[j].c, cc = rings[j + 1].c
            P += [a, b, c, a, c, d]; C += [ca, ca, cc, ca, cc, cc]
        }
    }
    let centre: SIMD3<Float> = [0, 0.02, 0], floorC = rings[3].c
    for k in 0..<n { P += [centre, v(3, k), v(3, k + 1)]; C += [floorC, floorC, floorC] }
    let crackC: SIMD4<Float> = [0.7, 0.12, 0.55, 1]
    for c in 0..<4 {   // cracks: thin zig-zag strips running out from the rim into the road
        var a = hash(seed * 11 + c) * 2 * Float.pi, d = 1.35 * r
        var last: SIMD3<Float> = [cos(a) * d, 0.025, sin(a) * d]
        for s in 0..<3 {
            a += (hash(seed * 13 + c * 5 + s) - 0.5) * 0.5
            d += r * (0.5 + 0.6 * hash(seed * 17 + c * 7 + s))
            let next: SIMD3<Float> = [cos(a) * d, 0.025, sin(a) * d]
            let dir = normalize(next - last), side = SIMD3<Float>(-dir.z, 0, dir.x) * 0.035
            P += [last - side, last + side, next + side, last - side, next + side, next - side]
            C += [SIMD4<Float>](repeating: crackC, count: 6)
            last = next
        }
    }
    let N = [SIMD3<Float>](repeating: [0, 1, 0], count: P.count)
    let node = SCNNode(geometry: geometry(P, N, C)); node.position = vec(at)
    for k in 0..<6 {   // debris around the lip
        let a = hash(seed * 19 + k) * 2 * Float.pi, d = (1.3 + 0.7 * hash(seed * 23 + k)) * r, sz = CGFloat(0.07 + 0.12 * hash(seed * 29 + k))
        let rock = SCNNode(geometry: SCNBox(width: sz, height: sz * 0.7, length: sz * 1.3, chamferRadius: 0)); rock.geometry!.materials = [debrisMat]
        rock.position = SCNVector3(CGFloat(cos(a) * d), sz * 0.35, CGFloat(sin(a) * d)); rock.eulerAngles.y = CGFloat(hash(seed * 31 + k) * 3)
        node.addChildNode(rock)
    }
    let glow = SCNNode(geometry: SCNPlane(width: CGFloat(6.4 * r), height: CGFloat(6.4 * r))); glow.geometry!.materials = [craterGlowMat]
    glow.eulerAngles.x = -.pi / 2; glow.position.y = 0.04; node.addChildNode(glow)
    return node
}

// Glitching neon "programs" that cross the road on foot: they walk from one verge to the other, wait, and come back.
struct Walker { let node, torso, head, armL, armR, legL, legR: SCNNode; var dead: Float = -1 }
func makeWalker(_ c: NSColor) -> Walker {   // a glowing stick figure of round tubes: the torso and head hang on nodes of their own (the glitch tears them sideways), the arms and legs pivot at the shoulder and the hip
    let col = rgb(c), n = SCNNode()
    func part(_ f: (Buf) -> Void) -> SCNGeometry { let b = Buf(); f(b); return lifeGeo(b) }
    func limb(_ len: Float, _ r: Float, _ x: CGFloat, _ y: CGFloat) -> SCNNode {
        let pivot = SCNNode(geometry: part { $0.pill([0, 0, 0], [0, -len, 0], r, col) }); pivot.position = SCNVector3(x, y, 0); n.addChildNode(pivot); return pivot
    }
    let torso = SCNNode(geometry: part { $0.pill([0, -0.28, 0], [0, 0.28, 0], 0.1, col) }); torso.position = SCNVector3(0, 1.2, 0)
    let head = SCNNode(geometry: part { $0.ball([0, 0, 0], 0.15, [1, 1, 1]) }); head.position = SCNVector3(0, 1.75, 0)
    n.addChildNode(torso); n.addChildNode(head)
    return Walker(node: n, torso: torso, head: head, armL: limb(0.6, 0.045, -0.21, 1.46), armR: limb(0.6, 0.045, 0.21, 1.46), legL: limb(0.84, 0.06, -0.09, 0.9), legR: limb(0.84, 0.06, 0.09, 0.9))
}
let walkerColors: [NSColor] = [NSColor(red: 0, green: 0.95, blue: 1, alpha: 1), NSColor(red: 1, green: 0.3, blue: 0.85, alpha: 1), NSColor(red: 0.5, green: 1, blue: 0.3, alpha: 1)]

// where walker `i` is at time t: lateral offset from the road centre, whether it is walking, and which way it faces
func walkerPose(_ i: Int, _ t: Double) -> (o: Float, moving: Bool, face: Float) {
    let period = 12 + 6 * hash(i * 37 + 5), w: Float = 0.42
    let u = (Float(t.truncatingRemainder(dividingBy: 1000)) / period + hash(i * 41 + 9)).truncatingRemainder(dividingBy: 1)
    var f: Float = 0, moving = false, face: Float = 1
    if u < w { f = u / w; moving = true }
    else if u < 0.5 { f = 1 }
    else if u < 0.5 + w { f = 1 - (u - 0.5) / w; moving = true; face = -1 }
    else { f = 0; face = -1 }
    return (-5.6 + 11.2 * f, moving, face)
}

func vec(_ v: SIMD3<Float>) -> SCNVector3 { SCNVector3(CGFloat(v.x), CGFloat(v.y), CGFloat(v.z)) }

func gsrc<T>(_ a: [T], _ sem: SCNGeometrySource.Semantic, _ comps: Int) -> SCNGeometrySource {
    SCNGeometrySource(data: a.withUnsafeBytes { Data($0) }, semantic: sem, vectorCount: a.count, usesFloatComponents: true,
                      componentsPerVector: comps, bytesPerComponent: 4, dataOffset: 0, dataStride: MemoryLayout<T>.stride)
}
func geometry(_ P: [SIMD3<Float>], _ N: [SIMD3<Float>], _ C: [SIMD4<Float>], wire: Bool = false, material: SCNMaterial? = nil) -> SCNGeometry {
    let g = SCNGeometry(sources: [gsrc(P, .vertex, 3), gsrc(N, .normal, 3), gsrc(C, .color, 4)],
                        elements: [SCNGeometryElement(indices: (0..<P.count).map { Int32($0) }, primitiveType: .triangles)])
    g.materials = [material ?? (wire ? wireMat : vertexMat)]
    return g
}

final class World {
    let step: Float = 2, rows = 40
    // symmetric: where a side is open, its outer edge plunges (the |40 m| columns) to the valley floor, so the terrain never just stops
    let offs: [Float] = [-40, -34, -20, -10, -4.5, -4, -0.12, 0.12, 4, 4.5, 10, 20, 34, 40]
    var path = [Pt(x: 0, y: roll(0), z: 0, th: road.startEast ? Float.pi / 2 : -Float.pi / 2)]

    struct Seg { var s0, len, th0, dir, R, sigma, wig, per, ph: Float; var ridge: Float = 0 }   // dir 0 = a leg, +-1 = a hairpin turning that way; ridge 1 = a skyway
    var segs: [Seg] = [], phase = 0, sec = 0, inSec = 0, nh = 0, genBase: Float = 0, evalIdx = 0, zBase: Float = 0, sigS: Float = 0, ridgeS: Float = 0
    var segEnd: Float { segs.last.map { $0.s0 + $0.len } ?? 0 }
    // what this road was made with (the settings page's road options are read once per road)
    let theme = prefs.i(.theme), tunnelsOn = prefs.on(.tunnels), skywaysOn = prefs.on(.skyways), gatesOn = prefs.on(.gates), bridgesOn = prefs.on(.bridges), pylonsOn = prefs.on(.pylons)
    let craterMul: Float = [0, 0.5, 1, 2][min(prefs.i(.craters), 3)], walkerMul: Float = [0, 0.5, 1, 2][min(prefs.i(.walkers), 3)]
    let incidentMul: Float = [0, 0.5, 1, 2][min(prefs.i(.incidents), 3)], strayMul: Float = [0, 0.5, 1, 2][min(prefs.i(.strays), 3)]
    var strs: [(a: Int, b: Int, kind: Int)] = []           // tunnels (kind 1), galleries (kind 2) and bridges (kind 3) as row ranges [a, b)
    var hairpins: [(row: Int, no: Int, dir: Float)] = []   // where each numbered hairpin starts, and which way it turns (+1 = left)
    var bridges: [(a: Int, b: Int, towers: [Int])] = []    // cable-stayed bridges: deck rows [a, b) and the rows of their one or two pylons
    var plines: [(a: Int, b: Int, side: Float)] = []       // power lines along a hillside: a pylon every 50 rows from a to b, on the wall side (-1 left, +1 right)
    var summits: [Int] = []                                // rows of the PASS signs at the top of each climb
    func styleN(_ n: Int) -> Int { min(8, max(2, Int((Float(n) * road.nhMul).rounded()))) }
    func structure(_ i: Int) -> Int { for s in strs where i >= s.a && i < s.b { return s.kind }; return 0 }
    // a tunnel or gallery somewhere in the free stretch [from, from + room] of the leg just added (skipped if there is no room for a decent one)
    func addShelter(_ from: Float, _ room: Float, _ lo: Float, _ hi: Float, _ kind: Int, _ u: Float) {
        let len = min(lo + (hi - lo) * hash(sec * 53 + inSec * 3 + kind), room)
        guard len >= lo * 0.6 else { return }
        let a = from + (room - len) * u
        strs.append((a: Int(a / step), b: Int((a + len) / step), kind: kind))
    }
    // a cable-stayed bridge somewhere in the free stretch [from, from + room] of the leg just added (skipped if there is no room for a decent one)
    func addBridge(_ from: Float, _ room: Float, _ u: Float) {
        let len = min(200, room); guard len >= 100 else { return }
        let a = Int((from + (room - len) * u) / step), b = a + Int(len / step)
        bridges.append((a: a, b: b, towers: len >= 170 ? [a + (b - a) * 3 / 10, a + (b - a) * 7 / 10] : [(a + b) / 2]))
        strs.append((a: a, b: b, kind: 3))
    }
    // a line of pylons, one every 100 m, along the wall side of the leg just added
    func addLine(_ from: Float, _ room: Float, _ side: Float, _ u: Float, _ chance: Float) {
        guard pylonsOn, u < chance, room >= 220 else { return }
        let a = Int(from / step); plines.append((a: a, b: a + Int(room / step) / 50 * 50, side: side))
    }
    func gorgeAt(_ i: Int) -> Float {   // how deep the ravine under a bridge is at row i: full under the deck, easing in over 70 m and out over 60 m
        var g: Float = 0
        for br in bridges { g = max(g, smooth(Float(br.a - 34), Float(br.a + 8), Float(i)) * (1 - smooth(Float(br.b - 8), Float(br.b + 22), Float(i)))) }
        return g
    }
    func palette(at s: Float) -> Pal {
        if theme > 0 { return palettes[min(theme, 3) - 1] }
        let f = max(s, 0) / zoneLen, k = Int(f), u = smooth(0.7, 1, f - Float(k)), a = palettes[zoneIdx(k)], b = palettes[zoneIdx(k + 1)]
        return Pal(horizon: mix3(a.horizon, b.horizon, u), mid: mix3(a.mid, b.mid, u), top: mix3(a.top, b.top, u), wire: mix3(a.wire, b.wire, u), tree: mix3(a.tree, b.tree, u))
    }

    func addSeg() {
        let s0 = segEnd, th0 = segs.last.map { $0.th0 + $0.dir * Float.pi } ?? (road.startEast ? Float.pi / 2 : -Float.pi / 2)
        let climbSign: Float = sec % 2 == 1 ? 1 : -1
        func h(_ k: Int) -> Float { hash(sec * 101 + inSec * 7 + k) }
        if segs.isEmpty {   // a calm straight to start
            segs.append(Seg(s0: 0, len: 300, th0: th0, dir: 0, R: 0, sigma: 0, wig: 0, per: 80, ph: 0))
            sec = 1; inSec = 0; nh = styleN(3 + Int(4 * hash(sec * 11 + 1))); phase = 1; return
        }
        switch phase {
        case 0:   // over the pass / along a valley: gentle bends; mountains on both sides, or (a skyway) a drop on both
            let len = road.legLen * (0.8 + 0.5 * h(1)) + 150, ridge: Float = skywaysOn && h(11) < 0.5 ? 1 : 0
            segs.append(Seg(s0: s0, len: len, th0: th0, dir: 0, R: 0, sigma: 0, wig: 0.22, per: 70 + 30 * h(2), ph: h(3) * 2 * Float.pi, ridge: ridge))
            if sec % 2 == 1 { summits.append(Int((s0 + 70) / step)) }   // the top of a climb: a PASS sign
            if ridge == 0 && tunnelsOn && h(12) < 0.85 { addShelter(s0 + 130, len - 260, 170, 330, 1, h(13)) }   // a tunnel through the pass
            else if bridgesOn && h(16) < (ridge > 0 ? 0.85 : 0.5) { addBridge(s0 + 190, len - 340, h(17)) }     // or a bridge over a ravine, most often on a skyway
            if ridge == 0 { addLine(s0 + 40, len - 100, h(18) < 0.5 ? -1 : 1, h(19), 0.5) }
            sec += 1; inSec = 0
            nh = sec % 2 == 1 ? styleN(3 + Int(4 * h(4))) : max(2, nh + Int(3 * h(5)) - 1)   // a descent has about as many hairpins as the climb before it
            phase = 1
        case 1:   // a hairpin, always turning so the road steps further north
            let dir: Float = sin(th0) > 0 ? -1 : 1
            let last = climbSign > 0 ? inSec + 1 >= nh : genBase - (legGrade * Float.pi + climbGrade * 2) * 62 < 45 || inSec + 1 >= 9
            let R = (inSec == 0 || last ? 72 : 54) + 8 * h(6)   // the hairpins beside a pass leg are wider: more room for its bends
            segs.append(Seg(s0: s0, len: Float.pi * R, th0: th0, dir: dir, R: R, sigma: climbSign, wig: 0, per: 80, ph: 0))
            hairpins.append((row: Int(s0 / step), no: hairpins.count, dir: dir))
            genBase += climbSign * (legGrade * Float.pi + climbGrade * 2) * R; inSec += 1
            phase = (climbSign > 0 ? inSec >= nh : genBase < 45 || inSec >= 9) ? 0 : 2   // a descent runs on down to the valley level
        default:  // a leg between two hairpins, along the contour
            let len = road.legLen * (0.9 + 0.2 * h(7))
            segs.append(Seg(s0: s0, len: len, th0: th0, dir: 0, R: 0, sigma: climbSign, wig: 0.05, per: 90 + 40 * h(8), ph: h(9) * 2 * Float.pi))
            // on the hillside: a gallery (open on the drop side), a closed tunnel through a spur, or a bridge over a ravine
            let r = tunnelsOn ? h(14) : 1
            if r < 0.35 { addShelter(s0 + 60, len - 160, 110, 240, 2, h(15)) } else if r < 0.55 { addShelter(s0 + 60, len - 160, 150, 300, 1, h(15)) }
            else if bridgesOn && h(16) < 0.5 { addBridge(s0 + 90, len - 220, h(17)) }
            addLine(s0 + 40, len - 100, climbSign * sin(th0) > 0 ? 1 : -1, h(18), 0.4)   // pylons stand on the uphill side
            genBase += climbSign * legGrade * len
            phase = 1
        }
    }
    // heading and section sign at distance s along the road (s only ever increases)
    func eval(_ s: Float) -> (th: Float, sig: Float, ridge: Float) {
        while segEnd <= s + 1 { addSeg() }
        while evalIdx + 1 < segs.count && segs[evalIdx].s0 + segs[evalIdx].len <= s { evalIdx += 1 }
        let g = segs[evalIdx], u = s - g.s0
        if g.dir != 0 { return (g.th0 + g.dir * u / g.R, g.sigma, 0) }
        return (g.th0 + g.wig * smooth(0, 80, u) * smooth(0, 80, g.len - u) * sin(u / g.per + g.ph), g.sigma, g.ridge)
    }

    func ensure(_ n: Int) {
        while path.count <= n {
            let p = path[path.count - 1], s = Float(path.count) * step   // distance of the new row
            let e = eval(s)
            sigS += (e.sig - sigS) * 0.05                                // the terrain eases between section types
            ridgeS += (e.ridge - ridgeS) * 0.04                          // ...and into and out of a skyway
            zBase += sigS * (legGrade + climbGrade * max(cos(e.th), 0)) * step   // the road gains height steadily, and faster as it turns up the mountain (north)
            path.append(Pt(x: p.x + sin(e.th) * step, y: zBase + roll(s), z: p.z + cos(e.th) * step, th: e.th, sigma: sigS, ridge: ridgeS, gorge: gorgeAt(path.count)))
        }
    }

    // Terrain height + signed lateral offset under (x,z); `hint` is the cached nearest path row.
    func sample(_ x: Float, _ z: Float, _ hint: inout Int) -> (y: Float, lat: Float) {
        ensure(hint + 60)
        func d2(_ i: Int) -> Float { let dx = x - path[i].x, dz = z - path[i].z; return dx * dx + dz * dz }
        while d2(hint + 1) < d2(hint) { hint += 1; ensure(hint + 60) }
        while hint > 0 && d2(hint - 1) < d2(hint) { hint -= 1 }
        let p = path[hint]
        let lat = (x - p.x) * -cos(p.th) + (z - p.z) * sin(p.th)
        let a = (x - p.x) * sin(p.th) + (z - p.z) * cos(p.th)
        let q = path[max(0, a >= 0 ? hint + 1 : hint - 1)]
        let y = p.y + (q.y - p.y) * min(abs(a) / step, 1)
        let md = terrainMode(p)
        return (y + sideH(clamp(lat, -20, 20), lat < 0 ? md.l : md.r, md.cap), lat)
    }

    // Things that happen beside or on the road (crashes, a road fight, cows, dogs) are a pure function of the path too: at most one of each sort per 300 m block,
    // on a calm straight outside any shelter or bridge, so the scene builder and the collision test always agree.
    // kind: 0 pile-up, 1 rollover, 2 off the edge, 3 breakdown, 4 road fight, 5 cows, 6 herd crossing, 7 dogs
    struct Spot { let row, kind, seed: Int }
    var spotCache: [Int: [Spot]] = [:]
    func spots(_ block: Int) -> [Spot] {
        if let s = spotCache[block] { return s }
        var out: [Spot] = []
        func find(_ salt: Int, _ mul: Float, _ chance: Float, _ pick: (Float) -> Int) {
            let sd = block * 977 + salt
            guard mul > 0, hash(sd) < chance * mul else { return }
            for t in 0..<12 {   // up to twelve tries at a calm straight inside the block
                let i = block * 150 + 25 + Int(100 * hash(sd + 10 + t))
                guard i > 140 else { continue }
                ensure(i + 20)
                guard (-12...12).allSatisfy({ structure(i + $0) == 0 && gorgeAt(i + $0) < 0.01 }), abs(wrap(path[i + 14].th - path[i - 14].th)) < 0.12,
                      !out.contains(where: { abs($0.row - i) < 60 }) else { continue }
                out.append(Spot(row: i, kind: pick(hash(sd + 30)), seed: sd)); return
            }
        }
        if let f = forceScene { find(f < 5 ? 1 : 2, 1, 1) { _ in f } }
        else {
            for pass in 0..<2 {   // "Many" gives a block a second of each
                find(1 + 10 * pass, pass == 0 ? min(incidentMul, 1) : max(incidentMul - 1, 0), 0.75) { u in u < 0.28 ? 0 : u < 0.43 ? 1 : u < 0.58 ? 2 : u < 0.72 ? 3 : 4 }
                find(2 + 10 * pass, pass == 0 ? min(strayMul, 1) : max(strayMul - 1, 0), 0.75) { u in u < 0.36 ? 5 : u < 0.54 ? 6 : u < 0.86 ? 7 : 8 }
            }
        }
        spotCache[block] = out; return out
    }

    func hazard(_ i: Int) -> Hazard? {
        guard i > 40 else { return nil }   // clear start
        let h = hash(i * 131 + 7), pr = potholeRate * craterMul * hazardScale, gr = glitchRate * walkerMul * hazardScale
        guard h < pr + gr else { return nil }
        ensure(i + 2)
        guard structure(i) == 0, gorgeAt(i) < 0.01 else { return nil }   // nothing crosses or cracks the road inside a tunnel, on a bridge or on its approach
        let p = path[i], o = (hash(i * 17 + 3) - 0.5) * 6.4, pothole = h < pr
        return Hazard(kind: pothole ? 0 : 1, r: pothole ? 0.7 + 0.7 * hash(i * 29 + 5) : 0.5, x: p.x - cos(p.th) * o, z: p.z + sin(p.th) * o)
    }

    // How fast the bend beside row i may be taken, m/s: the speed that asks 10 m/s^2 of sideways grip (the autopilot's own limit) for the tightest part of the road from
    // here to 30 m on, so the rails' warning starts before the bend does. A straight is 80 m/s: faster than the car goes.
    func cornerSpeed(_ i: Int, ahead: Int = 15) -> Float {
        var k: Float = 0.0015
        for j in i..<i + ahead { k = max(k, abs(wrap(path[j + 1].th - path[j].th)) / step) }
        return min((10 / k).squareRoot(), 85)
    }

    // Neon palette: near-black fill, a speed gauge on each shoulder (the shader colours it; the red channel carries the bend's speed), orange dashed centre line.
    func color(_ k: Int, _ i: Int) -> SIMD3<Float> {
        let road: SIMD3<Float> = [0.015, 0.015, 0.03]
        switch k {
        case 4, 8: return [cornerSpeed(i) / 100, 1, 1]
        case 6: return (i / 3) % 2 == 0 ? [1, 0.45, 0.05] : road
        case 5, 7: return road
        default: return [0.01, 0.01, 0.04]
        }
    }

    func chunk(_ c: Int) -> SCNNode {
        let i0 = c * rows, i1 = i0 + rows
        ensure(i1 + 50)   // a hairpin's warning sign stands 80 m before it, so the chunk needs to know about it
        var P = [SIMD3<Float>](), N = [SIMD3<Float>](), C = [SIMD4<Float>](), WP = P, WN = N, WC = C, RP = P, RN = N, RC = C   // R: the road itself (asphalt, rails, dashes), a mesh of its own for the road shader
        func vert(_ i: Int, _ k: Int) -> SIMD3<Float> {
            let p = path[i], o = offs[k], md = terrainMode(p), m = o < 0 ? md.l : md.r, pl = plunge(m)
            var y = p.y + sideH(o, m, md.cap)
            if k == 1 || k == 12 { y += (hash(i * 16 + k) - 0.5) * 2.4 * (1 - pl) }   // jagged skyline on the mountain side
            if k == 0 || k == 13 { y = y * (1 - pl) + floorY * pl }                    // on a drop side, the outer edge falls away to the lowlands
            return [p.x - cos(p.th) * o, y, p.z + sin(p.th) * o]
        }
        for i in i0..<i1 {
            let wcol = SIMD4(palette(at: Float(i) * step).wire, 1), sheltered = (1...2).contains(structure(i))   // the hill wires take the zone's colour
            for k in 0..<offs.count - 1 {
                let a = vert(i, k), b = vert(i, k + 1), c2 = vert(i + 1, k + 1), d = vert(i + 1, k)
                let col = SIMD4(color(k, i), 1), colN = k == 4 || k == 8 ? SIMD4(color(k, i + 1), 1) : col   // a rail's colour (its bend speed) changes along it
                let md = terrainMode(path[i]), plungeHere = plunge(k < 6 ? md.l : md.r)
                let terrain = !(4...8).contains(k) && !((k == 0 || k == 12) && plungeHere > 0.3) && !(sheltered && (k == 3 || k == 9))   // a drop side's outer fall stays a plain dark wall; no wires poking into a tunnel
                let onRoad = (4...8).contains(k)   // asphalt, rails and dashes
                for t in [(a, b, c2, col, col, colN), (a, c2, d, col, colN, colN)] {
                    var n = normalize(cross(t.1 - t.0, t.2 - t.0)); if n.y < 0 { n = -n }
                    if onRoad { RP += [t.0, t.1, t.2]; RN += [n, n, n]; RC += [t.3, t.4, t.5] } else { P += [t.0, t.1, t.2]; N += [n, n, n]; C += [col, col, col] }
                    if terrain { WP += [t.0, t.1, t.2]; WN += [n, n, n]; WC += [wcol, wcol, wcol] }
                }
            }
        }
        let root = SCNNode(geometry: geometry(P, N, C))
        root.addChildNode(SCNNode(geometry: geometry(WP, WN, WC, wire: true)))
        if !RP.isEmpty { root.addChildNode(SCNNode(geometry: geometry(RP, RN, RC, material: roadMat))) }
        let trees = SCNNode(), treeG = treeCone.copy() as! SCNCone
        treeG.materials = [wire(ns(palette(at: Float(i0 + rows / 2) * step).tree))]
        let palmG = palmGeo.copy() as! SCNGeometry; palmG.materials = treeG.materials
        for i in stride(from: i0, to: i1, by: 6) {
            for side in [-1, 1] where hash(i * 7 + side + 100) < 0.6 {
                let o = Float(side) * (9 + 10 * hash(i * 13 + side)), p = path[i], md = terrainMode(p), m = side < 0 ? md.l : md.r
                if m < 0.35 { continue }   // trees only on the mountain side
                let t = SCNNode(), s = CGFloat(0.8 + 0.7 * hash(i * 17 + side))
                if p.y < 70 && hash(i * 29 + side * 3 + 5) < 0.7 { let palm = SCNNode(geometry: palmG); palm.eulerAngles.y = CGFloat(hash(i * 31 + side) * 6.28); t.addChildNode(palm) }   // low down: coconut palms
                else { let cone = SCNNode(geometry: treeG); cone.position.y = 3.5; t.addChildNode(cone) }
                t.scale = SCNVector3(s, s, s)
                t.position = vec([p.x - cos(p.th) * o, p.y + sideH(o, m, md.cap), p.z + sin(p.th) * o])
                trees.addChildNode(t)
            }
        }
        root.addChildNode(trees)
        for i in i0..<i1 {
            guard let hz = hazard(i), hz.kind == 0 else { continue }
            root.addChildNode(craterNode(i, hz.r, [hz.x, path[i].y + 0.02, hz.z]))
        }
        let buf = Buf()
        scenery(i0, i1, buf, root)
        if !buf.P.isEmpty { root.addChildNode(SCNNode(geometry: geometry(buf.P, buf.N, buf.C))) }
        return root
    }
}

// MARK: - Scenery: tunnels and galleries, neon gates, hairpin chevrons and numbered warning signs
// Everything here is a pure function of the path rows, like the hazards, and is added to the chunk as one more neon-coloured mesh (the bright
// rail/dash colours pulse with the rest of the road, so lights run down a tunnel).
final class Buf {
    var P = [SIMD3<Float>](), N = [SIMD3<Float>](), C = [SIMD4<Float>]()
    var rot = simd_float3x3(1), org = SIMD3<Float>(0, 0, 0), xf = false   // when `xf` is set, everything drawn is turned by `rot` about the origin and then moved to `org`
    func quad(_ a0: SIMD3<Float>, _ b0: SIMD3<Float>, _ c0: SIMD3<Float>, _ d0: SIMD3<Float>, _ col: SIMD3<Float>) {
        func t(_ p: SIMD3<Float>) -> SIMD3<Float> { xf ? rot * p + org : p }
        let a = t(a0), b = t(b0), c = t(c0), d = t(d0)
        var n = cross(b - a, c - a); let l = length(n); n = l > 1e-9 ? n / l : [0, 1, 0]
        P += [a, b, c, a, c, d]; N += [SIMD3<Float>](repeating: n, count: 6); C += [SIMD4<Float>](repeating: SIMD4(col, 1), count: 6)
    }
    func ribbon(_ p: SIMD3<Float>, _ q: SIMD3<Float>, _ w: Float, _ col: SIMD3<Float>) {   // a thin line from p to q: two crossed strips, so it shows from every side
        let d = q - p, l = length(d); guard l > 1e-4 else { return }
        var s = cross(d, [0, 1, 0]); if length(s) < 1e-3 * l { s = cross(d, [1, 0, 0]) }
        let u = normalize(s) * (w / 2), v = normalize(cross(d, u)) * (w / 2)
        quad(p - u, p + u, q + u, q - u, col); quad(p - v, p + v, q + v, q - v, col)
    }
}
var signCache: [String: SCNMaterial] = [:], signOrder: [String] = []   // signOrder: the road signs' texts, oldest first, so a long drive does not keep every milestone it ever passed
let signStyles: [(frame: NSColor, title: NSColor, big: NSColor)] = [   // road signs: cyan frame, orange number. Lorry tail boards: pink frame, marigold. Bus route boards: cyan frame, pink title, marigold
    (NSColor(red: 0, green: 0.85, blue: 1, alpha: 1), NSColor(red: 0, green: 0.85, blue: 1, alpha: 1), NSColor(red: 1, green: 0.5, blue: 0.08, alpha: 1)),
    (NSColor(red: 1, green: 0.2, blue: 0.8, alpha: 1), NSColor(red: 0, green: 0.85, blue: 1, alpha: 1), NSColor(red: 1, green: 0.72, blue: 0.02, alpha: 1)),
    (NSColor(red: 0, green: 0.85, blue: 1, alpha: 1), NSColor(red: 1, green: 0.2, blue: 0.8, alpha: 1), NSColor(red: 1, green: 0.72, blue: 0.02, alpha: 1)),
]
// A sign's picture as plain pixels at its own size. (An NSImage with a drawing handler is drawn again at the screen's scale when SceneKit takes it: four
// times the memory on a Retina Mac, for every milestone ever passed.)
func baked(_ img: NSImage) -> CGImage {
    let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(img.size.width), pixelsHigh: Int(img.size.height), bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
    rep.size = img.size
    NSGraphicsContext.saveGraphicsState(); NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
    img.draw(in: NSRect(origin: .zero, size: img.size)); NSGraphicsContext.restoreGraphicsState()
    return rep.cgImage!
}
func signMat(_ text: String, style: Int = 0) -> SCNMaterial {   // a lit panel: a frame, a small title and a big line (shrunk to fit its width)
    let key = text + "#\(style)", st = signStyles[style]
    if let m = signCache[key] { return m }
    let img = NSImage(size: NSSize(width: 512, height: 256), flipped: false) { r in
        NSColor(red: 0.02, green: 0.02, blue: 0.07, alpha: 1).setFill(); NSBezierPath(rect: r).fill()
        let edge = NSBezierPath(roundedRect: r.insetBy(dx: 7, dy: 7), xRadius: 16, yRadius: 16)
        st.frame.setStroke(); edge.lineWidth = 7; edge.stroke()
        let para = NSMutableParagraphStyle(); para.alignment = .center
        for (k, line) in text.components(separatedBy: "\n").enumerated() {
            let big = k > 0, n = CGFloat(max(line.count, 1)), indic = line.unicodeScalars.contains { $0.value >= 0x0900 && $0.value <= 0x0DFF }   // Tamil, Malayalam, Kannada and Telugu letters are wide, and must not be spaced apart
            let size = big ? min(indic ? 96 : 118, 430 / ((indic ? 0.95 : 0.7) * n)) : min(50, 470 / ((indic ? 0.95 : 0.78) * n))
            let attrs: [NSAttributedString.Key: Any] = [.font: NSFont.systemFont(ofSize: size, weight: .heavy), .paragraphStyle: para, .kern: big || indic ? 0 : (n <= 9 ? 8 : 1), .foregroundColor: big ? st.big : st.title]
            (line as NSString).draw(in: NSRect(x: 0, y: big ? 30 - (118 - size) / 2 : 176, width: 512, height: big ? 140 : 60), withAttributes: attrs)
        }
        return true }
    let m = mat(nil); m.diffuse.contents = baked(img); m.diffuse.mipFilter = .linear; m.diffuse.maxAnisotropy = 8
    signCache[key] = m; signOrder.append(key)
    if signOrder.count > 60 { for k in signOrder.prefix(20) { signCache[k] = nil }; signOrder.removeFirst(20) }   // (signs still standing keep their own material)
    return m
}

// A dot-matrix lamp board, the way a lorry's or a bus's lettering is printed now: 64 x 32 round LEDs, a small line over a big one, the lit dots in the board's colours.
func dotMat(_ text: String, style: Int = 1) -> SCNMaterial {
    let key = "dots:" + text + "#\(style)", st = signStyles[style]
    if let m = signCache[key] { return m }
    let cols = 64, rows = 32, cell: CGFloat = 8, lines = text.components(separatedBy: "\n")
    let small = NSImage(size: NSSize(width: cols, height: rows), flipped: false) { r in   // the text at LED size: whichever pixels are bright become lit dots
        NSColor.black.setFill(); r.fill()
        let para = NSMutableParagraphStyle(); para.alignment = .center
        for (k, line) in lines.enumerated() {
            let big = k > 0 || lines.count == 1, n = CGFloat(max(line.count, 1)), size = big ? min(16, 59 / (0.76 * n)) : min(9, 59 / (0.76 * n))
            let attrs: [NSAttributedString.Key: Any] = [.font: NSFont.systemFont(ofSize: size, weight: .heavy), .paragraphStyle: para, .foregroundColor: NSColor.white]
            let y: CGFloat = lines.count == 1 ? (CGFloat(rows) - size * 1.2) / 2 : (big ? 3 : 21)
            (line as NSString).draw(in: NSRect(x: 0, y: y, width: CGFloat(cols), height: size * 1.25), withAttributes: attrs)
        }
        return true }
    let rep = NSBitmapImageRep(data: small.tiffRepresentation!)!
    let img = NSImage(size: NSSize(width: CGFloat(cols) * cell, height: CGFloat(rows) * cell), flipped: true) { r in
        NSColor(red: 0.015, green: 0.012, blue: 0.03, alpha: 1).setFill(); r.fill()
        for y in 0..<rows {
            for x in 0..<cols {
                let lit = (rep.colorAt(x: x, y: y)?.redComponent ?? 0) > 0.45
                (lit ? (y < 14 && lines.count > 1 ? st.title : st.big) : NSColor(red: 0.17, green: 0.12, blue: 0.05, alpha: 1)).setFill()
                NSBezierPath(ovalIn: NSRect(x: CGFloat(x) * cell + 1.2, y: CGFloat(y) * cell + 1.2, width: cell - 2.4, height: cell - 2.4)).fill()
            }
        }
        st.frame.setStroke(); let edge = NSBezierPath(roundedRect: r.insetBy(dx: 3, dy: 3), xRadius: 10, yRadius: 10); edge.lineWidth = 4; edge.stroke()
        return true }
    let m = mat(nil); m.diffuse.contents = baked(img); m.diffuse.mipFilter = .linear; m.diffuse.maxAnisotropy = 8
    signCache[key] = m; return m
}

extension World {
    func at(_ i: Int, _ o: Float, _ y: Float) -> SIMD3<Float> { let p = path[i]; return [p.x - cos(p.th) * o, p.y + y, p.z + sin(p.th) * o] }   // lateral offset o (+ = right), height y over the road
    func fwd(_ i: Int) -> SIMD3<Float> { [sin(path[i].th), 0, cos(path[i].th)] }

    func gateAt(_ i: Int) -> Bool {   // a neon arch over the road: about one per 600 m, never in a bend, a shelter or beside a hairpin sign
        guard gatesOn, i > 80, i % 30 == 0, hash(i * 5 + 311) < 0.1, abs(wrap(path[i + 3].th - path[i - 3].th)) < 0.03 else { return false }
        for d in -6...6 where structure(i + d) != 0 { return false }
        return !hairpins.contains { abs($0.row - 40 - i) < 10 }
    }

    func ground(_ i: Int, _ o: Float) -> Float {   // terrain height at row i and lateral offset o, as the mesh draws it (straight between its vertices)
        let p = path[i], md = terrainMode(p)
        func hv(_ k: Int) -> Float { p.y + sideH(offs[k], offs[k] < 0 ? md.l : md.r, md.cap) }
        var k = 0
        while k < offs.count - 2 && o > offs[k + 1] { k += 1 }
        return hv(k) + (hv(k + 1) - hv(k)) * (o - offs[k]) / (offs[k + 1] - offs[k])
    }
    func pylonSide(_ i: Int) -> Float? {   // which side a power-line pylon stands on at row i, if there is one: on the wall side, clear of shelters and ravines
        guard i >= 0 else { return nil }
        for l in plines where i >= l.a && i <= l.b && (i - l.a) % 50 == 0 {
            for d in -6...6 where structure(i + d) != 0 { return nil }
            let md = terrainMode(path[i])
            return (l.side < 0 ? md.l : md.r) >= 0.5 && gorgeAt(i) < 0.02 ? l.side : nil
        }
        return nil
    }
    func boardAt(_ i: Int) -> String? {   // a roadside board halfway between two milestones, on a quiet straight: coffee, meals, a rule of the ghats
        guard gatesOn, i > 100, i % 250 == 125, hash(i * 3 + 77) < 0.7, abs(wrap(path[i + 4].th - path[i - 4].th)) < 0.1 else { return nil }
        for d in -8...8 where structure(i + d) != 0 || gorgeAt(i + d) > 0.01 { return nil }
        if hairpins.contains(where: { abs($0.row - 40 - i) < 12 }) || (i / 150 - 1...i / 150 + 1).contains(where: { spots($0).contains { abs($0.row - 35 - i) < 14 } }) { return nil }
        return roadBoards[Int(hash(i * 5 + 91) * Float(roadBoards.count)) % roadBoards.count]
    }
    func kmPostAt(_ i: Int) -> Bool {   // a kilometre post every 500 m on a quiet straight (never in a shelter, on a bridge or beside a hairpin sign)
        guard gatesOn, i > 100, i % 250 == 0, abs(wrap(path[i + 4].th - path[i - 4].th)) < 0.1 else { return false }
        for d in -8...8 where structure(i + d) != 0 || gorgeAt(i + d) > 0.01 { return false }
        return !hairpins.contains { abs($0.row - 40 - i) < 12 }
    }

    func scenery(_ i0: Int, _ i1: Int, _ b: Buf, _ root: SCNNode) {
        for i in i0..<i1 {
            let k = structure(i)
            if k == 3 { bridgeGeo(i, b) } else if k > 0 { shelterGeo(i, k, b) }
            if gateAt(i) || bridges.contains(where: { $0.a == i }) { gate(i, b) }   // a neon portal at the start of every bridge
            if gatesOn, i % 6 == 0, abs(wrap(path[i + 1].th - path[i].th)) > 0.015 { chevron(i, b) }   // along the arc of a hairpin
            if let side = pylonSide(i) { pylon(i, side, b); if pylonSide(i - 50) == side { span(i - 50, i, side, b) } }
            if kmPostAt(i) {   // a milestone: the hill town at the top and how far it still is, in English and in the state's script by turns
                let km = 30 - Int(Float(i) / 500 + 0.5) % 30
                root.addChildNode(sign((i / 250) % 2 == 1 ? "\(ghat.townNative)\n\(km)" : "\(ghat.town)\n\(km) km", i, -5.5, 1.5, 1.2, 0.6, b))
            }
            if let t = boardAt(i) { root.addChildNode(sign(t, i, -6.0, 2.1, 2.2, 1.1, b, style: 2)) }
        }
        for br in bridges { for (n, t) in br.towers.enumerated() where t >= i0 && t < i1 { tower(t, n > 0 ? br.towers[n - 1] : nil, n + 1 < br.towers.count ? br.towers[n + 1] : nil, br.a, br.b, b) } }
        if gatesOn {
            for h in hairpins where h.row - 40 >= i0 && h.row - 40 < i1 { root.addChildNode(sign("HAIRPIN BEND\n\(ghat.bends > 0 ? "\(h.no % ghat.bends + 1)/\(ghat.bends)" : "\(h.no + 1)") \(h.dir > 0 ? "◀" : "▶")", h.row - 40, -6.6, 3.1, 2.8, 1.4, b)) }
            for s in summits where s >= i0 && s < i1 { root.addChildNode(sign("\(ghat.name)\n\(Int(path[s].y + baseAlt) / 5 * 5) m", s, -6.8, 3.8, 3.4, 1.7, b)) }
            for blk in i0 / 150...max(i0 / 150, (i1 + 40) / 150) { for sp in spots(blk) where sp.kind == 8 && sp.row - 35 >= i0 && sp.row - 35 < i1 { root.addChildNode(sign("ELEPHANT\nCROSSING", sp.row - 35, -6.0, 2.4, 2.4, 1.2, b)) } }   // the warning every ghat road of the south carries, 70 m before the elephants
        }
    }

    // One row of a bridge deck: a parapet with a neon top rail and a deep edge beam each side, an under-light, and a lamp on a post every 16 m.
    func bridgeGeo(_ i: Int, _ b: Buf) {
        let W: Float = 5.0, dark: SIMD3<Float> = [0.012, 0.014, 0.05], cyan: SIMD3<Float> = [0, 0.8, 0.9], orange: SIMD3<Float> = [1, 0.45, 0.05]
        func q(_ o: Float, _ y0: Float, _ y1: Float, _ col: SIMD3<Float>) { b.quad(at(i, o, y0), at(i + 1, o, y0), at(i + 1, o, y1), at(i, o, y1), col) }
        for s: Float in [-1, 1] {
            q(s * W, -1.6, 0.95, dark); q(s * W, 0.95, 1.1, cyan); q(s * W, -1.7, -1.55, orange)
            if i % 8 == 0 {
                box(i, s * W - 0.05, s * W + 0.05, 0.95, 3.4, 0.05, dark, b)                     // the post
                box(i, s * W, s * (W - 1.1), 3.3, 3.42, 0.05, dark, b)                           // its arm over the road
                box(i, s * (W - 1.1) - 0.22, s * (W - 1.1) + 0.22, 3.2, 3.3, 0.22, orange, b)    // a lamp (pulses with the road's lights)
            }
        }
    }
    // A pylon of a cable-stayed bridge: two tall legs beside the deck joined by cross-beams, and a fan of stay cables down to the deck's edge on both sides of it.
    func tower(_ i: Int, _ prev: Int?, _ next: Int?, _ a: Int, _ end: Int, _ b: Buf) {
        let O: Float = 6.9, H: Float = 38, dark: SIMD3<Float> = [0.02, 0.02, 0.07], cyan: SIMD3<Float> = [0, 0.8, 0.9], orange: SIMD3<Float> = [1, 0.45, 0.05]
        for s: Float in [-1, 1] { column(i, s * O, b, r: 0.45, top: H, glow: true); box(i, s * O - 0.4, s * O + 0.4, H, H + 0.5, 0.4, orange, b) }   // a lamp on each leg
        for y: Float in [14, H - 1.8] { box(i, -O, O, y, y + 1.4, 0.5, dark, b); box(i, -O, O, y - 0.12, y, 0.54, cyan, b) }                       // a cross-beam over the road, and one at the top
        for dir in [-1, 1] {   // stay cables fanning back toward the bridge's start and on toward its end
            let reach = min(60, dir < 0 ? (prev.map { Float(i - $0) * step / 2 - 2 } ?? Float(i - a) * step - 3) : (next.map { Float($0 - i) * step / 2 - 2 } ?? Float(end - i) * step - 3))
            guard reach >= 20 else { continue }
            for j in 1...6 {
                let row = i + dir * Int((reach * Float(j) / 6 / step).rounded()), y = 22 + 14.5 * Float(j - 1) / 5   // the farthest cable meets the highest point
                for s: Float in [-1, 1] { b.ribbon(at(i, s * O, y), at(row, s * 5.0, 1.1), 0.07, cyan) }
            }
        }
    }

    // Power lines: a lattice pylon on the wall side, with three conductors hanging to the next one 100 m on. Drawn as thin neon lines, like the hill wires.
    func pylonPoint(_ i: Int, _ side: Float, _ x: Float, _ z: Float, _ h: Float) -> SIMD3<Float> {   // x across the line, z along it, h above the foot of the pylon
        let p = path[i], c = at(i, side * 10, 0)
        return [c.x - cos(p.th) * x + sin(p.th) * z, ground(i, side * 10) + h, c.z + sin(p.th) * x + cos(p.th) * z]
    }
    func pylon(_ i: Int, _ side: Float, _ b: Buf) {
        let ink: SIMD3<Float> = [0, 0.58, 0.74], lamp: SIMD3<Float> = [1, 0.45, 0.05], w: Float = 0.1, H: Float = 17, bw: Float = 1.9, tw: Float = 0.35
        func P(_ x: Float, _ z: Float, _ h: Float) -> SIMD3<Float> { pylonPoint(i, side, x, z, h) }
        func half(_ h: Float) -> Float { bw + (tw - bw) * min(max(h / 13, -0.25), 1) }   // the legs lean in to the mast at 13 m
        let cs: [(Float, Float)] = [(-1, -1), (1, -1), (1, 1), (-1, 1)]
        for c in cs {
            b.ribbon(P(c.0 * half(-3), c.1 * half(-3), -3), P(c.0 * tw, c.1 * tw, 13), w, ink)   // the legs start below the slope, so none of them hangs in the air
            b.ribbon(P(c.0 * tw, c.1 * tw, 13), P(c.0 * tw, c.1 * tw, H), w, ink)                  // the mast
        }
        for h: Float in [0, 4.5, 9, 13, H] {   // square rings
            let q = half(h)
            for k in 0..<4 { let c0 = cs[k], c1 = cs[(k + 1) % 4]; b.ribbon(P(c0.0 * q, c0.1 * q, h), P(c1.0 * q, c1.1 * q, h), w, ink) }
        }
        let bands: [(Float, Float)] = [(0, 4.5), (4.5, 9), (9, 13)]
        for (h0, h1) in bands {   // X bracing on each face
            let q0 = half(h0), q1 = half(h1)
            for k in 0..<4 {
                let c0 = cs[k], c1 = cs[(k + 1) % 4]
                b.ribbon(P(c0.0 * q0, c0.1 * q0, h0), P(c1.0 * q1, c1.1 * q1, h1), w * 0.8, ink)
                b.ribbon(P(c1.0 * q0, c1.1 * q0, h0), P(c0.0 * q1, c0.1 * q1, h1), w * 0.8, ink)
            }
        }
        b.ribbon(P(-3.8, 0, 14.2), P(3.8, 0, 14.2), w, ink)   // the cross-arm, its braces and the insulators the wires hang from
        for s: Float in [-1, 1] {
            b.ribbon(P(0, 0, H), P(s * 3.8, 0, 14.2), w, ink); b.ribbon(P(s * tw, 0, 12), P(s * 3.8, 0, 14.2), w, ink)
            b.ribbon(P(s * 3.8, 0, 14.2), P(s * 3.8, 0, 13.4), w, lamp)
        }
        b.ribbon(P(0, 0, H), P(0, 0, H + 0.9), 0.3, lamp)      // a warning light on top
    }
    func span(_ i0: Int, _ i1: Int, _ side: Float, _ b: Buf) {   // three conductors between two pylons, hanging in a shallow curve
        let len = Float(i1 - i0) * step, sag = len * len / 5000
        let arms: [(Float, Float)] = [(-3.8, 13.4), (0, 17.3), (3.8, 13.4)]
        for (x, h) in arms {
            let A = pylonPoint(i0, side, x, 0, h), B = pylonPoint(i1, side, x, 0, h)
            var last = A
            for s in 1...10 { let t = Float(s) / 10; var q = A + (B - A) * t; q.y -= 4 * t * (1 - t) * sag; b.ribbon(last, q, 0.07, [0, 0.58, 0.74]); last = q }
        }
    }

    // One row of a tunnel (kind 1: a wall each side) or gallery (kind 2: a wall on the hill side, columns and a low rail on the drop side).
    func shelterGeo(_ i: Int, _ kind: Int, _ b: Buf) {
        let W: Float = 5.2, H: Float = 5.6
        let dark: SIMD3<Float> = [0.012, 0.014, 0.05], cyan: SIMD3<Float> = [0, 0.8, 0.9], orange: SIMD3<Float> = [1, 0.45, 0.05], rib: SIMD3<Float> = [0.04, 0.5, 0.75]
        let md = terrainMode(path[i]), sd: Float = md.l < md.r ? -1 : 1   // sd: the open (drop) side of a gallery
        let wallL = kind == 1 || sd > 0, wallR = kind == 1 || sd < 0
        func q(_ o0: Float, _ y0: Float, _ o1: Float, _ y1: Float, _ col: SIMD3<Float>, _ f0: Float = 0, _ f1: Float = 1) {   // a panel from (o0, y0) to (o1, y1), run along this row from fraction f0 to f1
            let a = at(i, o0, y0), a2 = at(i + 1, o0, y0), c = at(i, o1, y1), c2 = at(i + 1, o1, y1)
            b.quad(a + (a2 - a) * f0, a + (a2 - a) * f1, c + (c2 - c) * f1, c + (c2 - c) * f0, col)
        }
        if wallL { q(-W, -4, -W, H, dark); q(-W + 0.03, 0.25, -W + 0.03, 0.45, cyan) }   // walls run below the road too, so a drop side shows no gap
        if wallR { q(W, -4, W, H, dark); q(W - 0.03, 0.25, W - 0.03, 0.45, cyan) }
        q(-W, H, W, H, dark)                                                                             // the roof
        for s: Float in [-1, 1] { q(s * (W - 0.7) - 0.11, H - 0.03, s * (W - 0.7) + 0.11, H - 0.03, cyan) }   // light strips along the roof edges
        if (i / 3) % 2 == 0 { q(-0.11, H - 0.03, 0.11, H - 0.03, orange) }                               // dashed centre line, like the road's
        if i % 5 == 0 {   // a thin rib ring every 10 m
            if wallL { q(-W + 0.05, 0, -W + 0.05, H - 0.05, rib, 0, 0.12) }
            if wallR { q(W - 0.05, 0, W - 0.05, H - 0.05, rib, 0, 0.12) }
            q(-W + 0.05, H - 0.05, W - 0.05, H - 0.05, rib, 0, 0.12)
        }
        if structure(i - 1) == 0 || structure(i + 1) == 0 {   // a glowing frame at each mouth
            if wallL { q(-W + 0.07, 0, -W + 0.07, H - 0.07, orange) }
            if wallR { q(W - 0.07, 0, W - 0.07, H - 0.07, orange) }
            q(-W + 0.07, H - 0.07, W - 0.07, H - 0.07, orange)
        }
        if kind == 2 {
            q(sd * W, 0, sd * W, 0.9, dark); q(sd * W, 0.9, sd * W, 1.06, cyan)   // a low parapet with a neon top rail
            q(sd * W, H - 0.4, sd * W, H, orange)                                  // the roof edge, lit
            if i % 3 == 0 { column(i, sd * (W + 0.3), b) }
        }
    }
    func column(_ i: Int, _ o: Float, _ b: Buf, r: Float = 0.3, top: Float = 5.6, glow: Bool = false) {   // a square column from well below the road up to the roof, with a neon stripe on the road side (and, with glow, on its front and back)
        let f = fwd(i), dark: SIMD3<Float> = [0.02, 0.02, 0.07], cyan: SIMD3<Float> = [0, 0.8, 0.9]
        func pt(_ oo: Float, _ df: Float, _ y: Float) -> SIMD3<Float> { at(i, oo, y) + f * df }
        let cs: [(Float, Float)] = [(o - r, -r), (o + r, -r), (o + r, r), (o - r, r)]
        for k in 0..<4 {
            let p0 = cs[k], p1 = cs[(k + 1) % 4]
            b.quad(pt(p0.0, p0.1, -14), pt(p1.0, p1.1, -14), pt(p1.0, p1.1, top), pt(p0.0, p0.1, top), dark)
        }
        let oi = o - (o > 0 ? 1 : -1) * (r + 0.01)
        b.quad(pt(oi, -0.05, 0), pt(oi, 0.05, 0), pt(oi, 0.05, top), pt(oi, -0.05, top), cyan)
        if glow { for df in [-(r + 0.01), r + 0.01] { b.quad(pt(o - 0.07, df, 0), pt(o + 0.07, df, 0), pt(o + 0.07, df, top), pt(o - 0.07, df, top), cyan) } }
    }

    func box(_ i: Int, _ o0: Float, _ o1: Float, _ y0: Float, _ y1: Float, _ d: Float, _ col: SIMD3<Float>, _ b: Buf) {   // a thin neon bar across the road's lines
        let f = fwd(i)
        func p(_ c: (Float, Float), _ s: Float) -> SIMD3<Float> { at(i, c.0, c.1) + f * (s * d) }
        let c = [(o0, y0), (o1, y0), (o1, y1), (o0, y1)]
        b.quad(p(c[0], -1), p(c[1], -1), p(c[2], -1), p(c[3], -1), col)
        b.quad(p(c[0], 1), p(c[1], 1), p(c[2], 1), p(c[3], 1), col)
        for k in 0..<4 { b.quad(p(c[k], -1), p(c[(k + 1) % 4], -1), p(c[(k + 1) % 4], 1), p(c[k], 1), col) }
    }
    func gate(_ i: Int, _ b: Buf) {   // two posts and a beam
        let col: SIMD3<Float> = hash(i * 3 + 17) < 0.5 ? [0, 0.8, 0.9] : [1, 0.45, 0.05]
        box(i, -6.1, -5.88, -1, 7.2, 0.1, col, b); box(i, 5.88, 6.1, -1, 7.2, 0.1, col, b); box(i, -6.1, 6.1, 7.0, 7.22, 0.1, col, b)
        guard hash(i * 11 + 29) < 0.4 else { return }
        // two in five are welcome arches in the shape of a temple tower, as towns in the south build over their roads: five tiers narrowing to a barrel roof under a row of finials
        let gold: SIMD3<Float> = [1, 0.72, 0.02], pink: SIMD3<Float> = [1, 0.2, 0.8]
        for k in 0..<5 {
            let w = 5.4 - 0.85 * Float(k), y = 7.22 + 0.62 * Float(k)
            box(i, -w, w, y + 0.5, y + 0.62, 0.1, k % 2 == 0 ? gold : pink, b)
            box(i, -w, -w + 0.12, y, y + 0.5, 0.1, col, b); box(i, w - 0.12, w, y, y + 0.5, 0.1, col, b)
        }
        box(i, -1.5, -1.38, 10.32, 10.9, 0.1, col, b); box(i, 1.38, 1.5, 10.32, 10.9, 0.1, col, b); box(i, -1.5, 1.5, 10.9, 11.02, 0.1, gold, b)
        for k in -2...2 { box(i, Float(k) * 0.55 - 0.05, Float(k) * 0.55 + 0.05, 11.02, 11.45, 0.1, gold, b) }
    }

    // A double chevron board on the OUTSIDE of a bend, turned halfway toward the driver, pointing the way the road turns.
    func chevron(_ i: Int, _ b: Buf) {
        let p = path[i], dth = wrap(path[i + 1].th - p.th), side: Float = dth > 0 ? 1 : -1   // a left turn (th rising) has its outside on the right
        let right = SIMD3<Float>(-cos(p.th), 0, sin(p.th)), centre = at(i, side * 5.9, 1.9)
        let n = normalize(-fwd(i) * 0.5 - right * side * 0.87)   // the board's face: back toward the driver and in toward the road
        let up = SIMD3<Float>(0, 1, 0), a = normalize(cross(-n, up))   // the viewer's right, along the board
        let dark: SIMD3<Float> = [0.03, 0.03, 0.08], orange: SIMD3<Float> = [1, 0.45, 0.05], cyan: SIMD3<Float> = [0, 0.8, 0.9]
        func P(_ x: Float, _ y: Float, _ lift: Float = 0) -> SIMD3<Float> { centre + a * x + up * y + n * lift }
        b.quad(P(-0.85, -0.85), P(0.85, -0.85), P(0.85, 0.85), P(-0.85, 0.85), dark)
        for e: (Float, Float, Float, Float) in [(-0.85, -0.85, 0.85, -0.78), (-0.85, 0.78, 0.85, 0.85), (-0.85, -0.85, -0.78, 0.85), (0.78, -0.85, 0.85, 0.85)] {   // a cyan frame
            b.quad(P(e.0, e.1, 0.01), P(e.2, e.1, 0.01), P(e.2, e.3, 0.01), P(e.0, e.3, 0.01), cyan)
        }
        let mx: Float = dth > 0 ? 1 : -1   // a left turn points left: "<<"
        for k in 0..<2 {
            let tx = -0.5 + 0.5 * Float(k)
            for sy: Float in [1, -1] {
                let x0 = tx * mx, x1 = (tx + 0.4) * mx
                b.quad(P(x0, -0.08 * sy, 0.02), P(x1, 0.47 * sy, 0.02), P(x1, 0.63 * sy, 0.02), P(x0, 0.08 * sy, 0.02), orange)
            }
        }
        let g = at(i, side * 5.9, 0)   // a thin neon post
        b.quad(g - a * 0.03, g + a * 0.03, centre - up * 0.85 + a * 0.03, centre - up * 0.85 - a * 0.03, cyan)
    }

    // A lit panel on a thin post at lateral offset o, facing the driver: the numbered hairpin warning 80 m before each hairpin, kilometre posts, PASS signs.
    // They stand on the left verge (we drive on the left).
    func sign(_ text: String, _ row: Int, _ o: Float, _ y: Float, _ w: CGFloat, _ h: CGFloat, _ b: Buf, style: Int = 0) -> SCNNode {
        let n = SCNNode(geometry: SCNPlane(width: w, height: h))
        n.geometry!.materials = [signMat(text, style: style)]
        n.position = vec(at(row, o, y)); n.eulerAngles.y = CGFloat(path[row].th + Float.pi)
        let g = at(row, o, 0), a = SIMD3<Float>(cos(path[row].th), 0, -sin(path[row].th)) * 0.04, cyan: SIMD3<Float> = [0, 0.8, 0.9], up = SIMD3<Float>(0, y - Float(h) / 2, 0)
        b.quad(g - a, g + a, g + a + up, g - a + up, cyan)
        return n
    }
}

// A centre-line rumble strip, heard from the cabin. The grooves are 30 cm apart, so an axle crossing them is a pulse train whose pitch is the road speed (33 Hz at 10 m/s, a
// rattle you can count; 90 Hz at 100 km/h, a growl), and every pulse rings the car's body (~70 Hz) and the tyres' air cavity (~230 Hz). The rear axle meets each groove 2.6 m
// (8.67 grooves) after the front one, so its pulses sit two thirds of a period behind.
struct RumbleSynth {
    var ph: Float = 0, seed: UInt32 = 12345, fl: Float = 0, rl: Float = 0, lp: Float = 0, env: Float = 0
    var b1: Float = 0, b2: Float = 0, t1: Float = 0, t2: Float = 0   // the two resonators' memory
    let ba, bb, bg, ta, tb, tg, grit, sr: Float                        // their coefficients and gains, the grit's decay per sample, the sample rate
    init(sr: Float) {
        self.sr = sr
        func pole(_ f: Float, _ tau: Float) -> (Float, Float, Float) { let r = exp(-1 / (tau * sr)), w = 2 * Float.pi * f / sr; return (2 * r * cos(w), r * r, sin(w)) }
        (ba, bb, bg) = pole(70, 0.022); (ta, tb, tg) = pole(230, 0.01); grit = exp(-1 / (0.006 * sr))
    }
    // rate: grooves an axle crosses per second; front, rear: how hard each axle is hitting them (0...1, smoothed here so a dash starting or ending never clicks)
    mutating func next(rate: Float, front: Float, rear: Float) -> Float {
        seed = seed &* 1664525 &+ 1013904223
        let nz = Float(seed >> 8) / Float(1 << 24) * 2 - 1
        fl += (front - fl) * 0.004; rl += (rear - rl) * 0.004
        let prev = ph
        ph += rate * (1 + 0.03 * nz) / sr   // no road is perfectly even
        var hit: Float = 0
        if ph >= 1 { ph -= 1; hit += fl * (0.85 + 0.15 * nz) }
        if prev < 0.667 && ph >= 0.667 { hit += rl * (0.85 - 0.15 * nz) }
        let b = ba * b1 - bb * b2 + hit * bg, t = ta * t1 - tb * t2 + hit * tg
        b2 = b1; b1 = b; t2 = t1; t1 = t
        env = max(env * grit, hit); lp += (nz - lp) * 0.2
        return (0.8 * b + 0.55 * t + 0.5 * lp * env) * 0.35
    }
}

// MARK: - Sound (electric: a motor whine that climbs with speed, plus wind hiss; silent at a standstill)
final class Sound {
    let engine = AVAudioEngine()
    var freq: Float = 150, load: Float = 0, wind: Float = 0, thump: Float = 0, zap: Float = 0, blip: Float = 0, blipF: Float = 440   // written by the game, read on the audio thread
    var hornF: Float = 420, hornG: Float = 0, hornKind = 0, hornTrig = 0, hornEnd = 0.0   // a traffic horn: pitch, loudness, 0 pips (bikes, autos) / 1 car / 2 air horn, a counter that starts one, when it ends
    var honking: Bool { ProcessInfo.processInfo.systemUptime < hornEnd }
    var regen: Float = 0   // how hard the motor is braking (0...1): a second, higher whine that falls with the speed
    var rumble: Float = 0, rumbleR: Float = 0, rumbleF: Float = 30   // the centre-line rumble strip: how hard the front and the rear axle are on it, and the grooves crossed a second
    var rumbling: Bool { rumble > 0.03 || rumbleR > 0.03 }
    init() {
        let sr = Float(engine.outputNode.outputFormat(forBus: 0).sampleRate)
        var ph: Float = 0, f: Float = 150, hiss: Float = 0, seed: UInt32 = 1, lp: Float = 0, tph: Float = 0, hold: Float = 0, cnt = 0, bph: Float = 0
        var hAge: Float = 99, hSeen = 0, hp1: Float = 0, hp2: Float = 0, rph: Float = 0, rs: Float = 0
        var rum = RumbleSynth(sr: sr)
        let node = AVAudioSourceNode { [self] _, _, n, abl in
            let bufs = UnsafeMutableAudioBufferListPointer(abl)
            for i in 0..<Int(n) {
                f += (freq - f) * 0.0008
                ph += f / sr; if ph > 1 { ph -= 1 }
                let t = 2 * Float.pi * ph
                rs += (regen - rs) * 0.0006
                rph += 1.5 * f / sr; if rph > 1 { rph -= 1 }
                let whine = (sin(t) + 0.35 * sin(2 * t) + 0.15 * sin(3 * t)) * clamp(wind * 8) * (0.03 + 0.07 * load + 0.05 * rs) + (sin(2 * .pi * rph) + 0.3 * sin(4 * .pi * rph)) * rs * 0.06
                seed = seed &* 1664525 &+ 1013904223
                let nz = Float(seed >> 8) / Float(1 << 24) * 2 - 1
                hiss += (nz - hiss) * 0.3
                var fx: Float = 0
                if thump > 0.001 {   // pothole: a pitch-dropping thud plus rumble
                    tph += (35 + 40 * thump) / sr; if tph > 1 { tph -= 1 }
                    lp += (nz - lp) * 0.02
                    fx += (sin(2 * .pi * tph) * 0.9 + lp * 6) * thump * 0.5
                    thump *= 0.99982
                }
                if zap > 0.001 {   // glitch entity: sample-and-hold digital crackle
                    cnt &+= 1; if cnt % 10 == 0 { hold = nz }
                    fx += hold * zap * 0.35
                    zap *= 0.9998
                }
                if blip > 0.001 {   // regen level changed: a short beep, higher = more regen
                    bph += blipF / sr; if bph > 1 { bph -= 1 }
                    fx += sin(2 * .pi * bph) * blip * 0.3
                    blip *= 0.99985
                }
                if rumble > 0.002 || rumbleR > 0.002 || rum.fl > 0.002 || rum.rl > 0.002 { fx += rum.next(rate: rumbleF, front: rumble, rear: rumbleR) * 0.9 }   // the strip under the wheels
                if hornTrig != hSeen { hSeen = hornTrig; hAge = 0 }
                if hAge < 1.6 {   // a horn: two pips, a two-tone pom-pom, or a long air horn, with a few harmonics so it sounds like tin
                    hAge += 1 / sr
                    let dur: Float = hornKind == 2 ? 0.7 : hornKind == 1 ? 0.28 : 0.1
                    var env: Float
                    if hornKind == 0 { let a = hAge.truncatingRemainder(dividingBy: 0.2); env = hAge < 0.4 && a < dur ? min(1, a / 0.008) : 0 }
                    else { env = min(1, hAge / 0.02) * (hAge < dur ? 1 : exp(-(hAge - dur) * 25)) }
                    hp1 += hornF / sr; if hp1 > 1 { hp1 -= 1 }
                    hp2 += hornF * (hornKind == 2 ? 1.5 : hornKind == 1 ? 1.25 : 1.0) / sr; if hp2 > 1 { hp2 -= 1 }
                    let w1 = sin(2 * .pi * hp1) + 0.5 * sin(4 * .pi * hp1) + 0.33 * sin(6 * .pi * hp1), w2 = sin(2 * .pi * hp2) + 0.5 * sin(4 * .pi * hp2) + 0.33 * sin(6 * .pi * hp2)
                    fx += tanh(0.7 * (w1 + w2)) * env * hornG
                }
                let out = tanh(whine + hiss * wind * 0.12 + fx) * 0.5
                for b in bufs { b.mData!.assumingMemoryBound(to: Float.self)[i] = out }
            }
            return noErr
        }
        engine.attach(node)
        engine.connect(node, to: engine.mainMixerNode, format: AVAudioFormat(standardFormatWithSampleRate: Double(sr), channels: 1))
        engine.mainMixerNode.outputVolume = auto ? 0 : 1
        try? engine.start()
    }
}

// MARK: - Sky
func ns(_ c: SIMD3<Float>) -> NSColor { NSColor(red: CGFloat(c.x), green: CGFloat(c.y), blue: CGFloat(c.z), alpha: 1) }

// MARK: - Night sky: stars + a neon wireframe moon, parked on a rig that rides with the camera so they sit at infinity.
// They live inside the fog's start distance, draw first with no depth test, and the world simply paints over them.
func skyMat(_ m: SCNMaterial) -> SCNMaterial { m.readsFromDepthBuffer = false; m.writesToDepthBuffer = false; return m }

func makeStars() -> SCNNode {
    var P = [SIMD3<Float>](), C = [SIMD4<Float>](), idx: [[Int32]] = [[], [], []]
    let pole = normalize(SIMD3<Float>(0.4, 0.8, 0.45))   // pole of a faint galaxy band
    for i in 0..<2200 {
        let u = hash(i * 5 + 1) * 2 - 1, a = hash(i * 5 + 2) * 2 * Float.pi, r = sqrt(1 - u * u)
        var d = SIMD3<Float>(r * cos(a), u, r * sin(a))
        if i % 5 < 2 { d = normalize(d - pole * dot(d, pole) * 0.9) }   // 40% crowd onto the band
        d.y = abs(d.y)
        let b = 0.3 + 0.7 * pow(hash(i * 5 + 3), 3), t = hash(i * 5 + 4)
        let tint: SIMD3<Float> = t < 0.6 ? [0.85, 0.92, 1] : t < 0.85 ? [0.3, 0.9, 1] : [1, 0.45, 0.9]
        idx[b > 0.85 ? 2 : b > 0.55 ? 1 : 0].append(Int32(P.count))
        P.append(d * 46); C.append(SIMD4(tint * b, 1))
    }
    let sizes: [CGFloat] = [0.7, 1.1, 1.8]
    let els = idx.enumerated().map { k, ix -> SCNGeometryElement in
        let e = SCNGeometryElement(indices: ix, primitiveType: .point)
        e.pointSize = 1; e.minimumPointScreenSpaceRadius = sizes[k]; e.maximumPointScreenSpaceRadius = sizes[k]
        return e
    }
    let g = SCNGeometry(sources: [gsrc(P, .vertex, 3), gsrc(C, .color, 4)], elements: els)
    let m = skyMat(mat(nil)); g.materials = [m, m, m]
    let n = SCNNode(geometry: g); n.renderingOrder = -100
    return n
}

// A believable near side: pale highland grey, darker maria, scattered craters and a bright rayed one. Own LCG, so it never changes between runs.
func moonTexture() -> NSImage {
    NSImage(size: NSSize(width: 1024, height: 512), flipped: false) { r in
        NSColor(white: 0.80, alpha: 1).setFill(); NSBezierPath(rect: r).fill()
        func blob(_ x: CGFloat, _ y: CGFloat, _ rad: CGFloat, _ g: CGFloat, _ a: CGFloat) {
            NSGradient(colors: [NSColor(white: g, alpha: a), NSColor(white: g, alpha: 0)], atLocations: [0, 1], colorSpace: .genericGray)!
                .draw(fromCenter: NSPoint(x: x, y: y), radius: 0, toCenter: NSPoint(x: x, y: y), radius: rad, options: [])
        }
        let maria: [(CGFloat, CGFloat, CGFloat)] = [(430, 300, 90), (520, 322, 70), (570, 292, 62), (505, 250, 56), (385, 252, 82),
                                                    (332, 200, 70), (610, 205, 36), (470, 170, 46), (560, 345, 40), (410, 335, 52)]
        for m in maria { blob(m.0, m.1, m.2, 0.58, 0.55) }
        var seed: UInt32 = 12345
        func rnd() -> CGFloat { seed = seed &* 1664525 &+ 1013904223; return CGFloat(seed >> 8) / CGFloat(1 << 24) }
        for _ in 0..<300 {
            let x = rnd() * 1024, y = rnd() * 512, rad = 1.5 + rnd() * rnd() * 16
            let c = NSBezierPath(ovalIn: NSRect(x: x - rad, y: y - rad, width: rad * 2, height: rad * 2))
            NSColor(white: 0.55, alpha: 0.35).setFill(); c.fill()
            NSColor(white: 0.95, alpha: 0.5).setStroke(); c.lineWidth = max(0.8, rad * 0.12); c.stroke()
        }
        NSColor(white: 1, alpha: 0.35).setStroke()
        for k in 0..<14 {   // Tycho-style rays
            let a = CGFloat(k) / 14 * 2 * CGFloat.pi, len = 40 + 60 * rnd(), p = NSBezierPath()
            p.move(to: NSPoint(x: 470, y: 95)); p.line(to: NSPoint(x: 470 + cos(a) * len, y: 95 + sin(a) * len)); p.lineWidth = 1.2; p.stroke()
        }
        blob(470, 95, 14, 1.0, 0.9)
        return true
    }
}

let moonBallMat = mat(nil)   // global so the game can drive its `boost` sparkle uniform
// The moon is a disco ball: a sphere of mirror tiles with dark seams, turning slowly, each tile catching the light now and then
// (those glints exceed 1.0, so the bloom flares them). A hit in the music lights a share of the tiles at once, a different share every time (the
// game sends a number that changes with each hit), so the ball answers the beat on the beat. Soft terminator and limb shading give it the gradient of the real moon,
// and a thin neon rim keeps it in the Tron world.
let moonShader = """
#pragma arguments
float boost;
float bassHit;
float seed;
#pragma body
float2 uv = _surface.diffuseTexcoord;
float3 base = _surface.diffuse.rgb;
float2 g = uv * float2(56.0, 28.0);
float2 id = floor(g);
float2 f = fract(g);
float h = fract(sin(dot(id, float2(12.9898, 78.233))) * 43758.5453);
float tw = 0.5 + 0.5 * sin(scn_frame.time * (1.5 + 4.0 * h) + h * 31.0);
float glint = pow(tw, 20.0) * step(0.8, h);
float hs = fract(h * 7.31 + seed);
float flash = step(hs, 0.08 + 0.4 * boost) * boost;
float grout = step(0.06, f.x) * step(0.06, f.y);
float3 n = normalize(_surface.normal);
float limb = 0.6 + 0.4 * clamp(n.z, 0.0, 1.0);
float key = 0.9 + 0.1 * dot(n, normalize(float3(-0.55, 0.35, 0.75)));
float shade = limb * key;
float rim = pow(1.0 - clamp(n.z, 0.0, 1.0), 4.0);
float3 c = base * (0.78 + 0.22 * h) * shade * grout * (1.0 + 0.35 * bassHit);
c += float3(0.85, 0.95, 1.0) * (glint * 1.1 + flash * 1.45) * grout;
c += float3(0.0, 0.7, 1.0) * rim * (0.3 + 0.5 * boost);
_surface.diffuse = float4(c, 1.0);
"""

// The sky is a dome that follows the camera, shaded by the direction you are looking (so the horizon stays on the horizon over hills):
// a retrowave gradient from deep indigo up top, through violet and magenta, to a hot pink glow at the horizon, faint scan-line banding
// near the horizon, and the moon's glow as a smooth angular falloff in the gradient itself (no sprite, so no visible edge).
// The horizon visualiser is a drone show: the equaliser (bass in the middle, treble at both ends) is one 72° round of 30 bars, each bar 3 drones wide with a gap column after it, and five rounds make the full circle.
// A bar of drones lights from the horizon up to its band's level (15 drones tall at most, 22 on Tall), with an orange drone floating at the peak; the unlit ones stay as faint dots.
// The northern lights are soft, grainy plumes of light in the top of the sky only (never below elevation ~0.3, never on the sea, so the horizon, moon and drone show are untouched): value-noise flames, warped sideways so they curl,
// screen-blended into the sky and tinted by the zone's own colours; the music (auroraWant) gives the lows the roots and the swell, the mids the body and the sway, the highs the tips and the shimmer.
let vzN: Float = 120, vzP = 2 * Float.pi / 600, vzSig: Float = 0.0013, vzGhost: Float = 0.1, vzRowsFor: [Float] = [0, 15, 22]   // columns a round (30 bars x 4), dot pitch (radians, the same up as along), dot size, standby glow, rows for Off / Short / Tall
let vzBase = 4 * vzP   // the lowest drone hovers this far above the horizon: out beyond the mountains, whose painted ridges hide whatever is behind them
let skyShader = """
#pragma arguments
float3 moonDir;
float4 beat;
float3 horizonC;
float3 midC;
float3 topC;
float3 wireC;
float4 misc;
float4 spec0;
float4 spec1;
float4 spec2;
float4 spec3;
float4 cap0;
float4 cap1;
float4 cap2;
float4 cap3;
float4 vz;
float4 aur;
float4 rip0;
float4 rip1;
float4 rip2;
float4 rip3;
float4 rip4;
float4 rip5;
#pragma declaration
float auHash(float2 c) { return fract(sin(dot(c, float2(12.9898, 78.233))) * 43758.5453); }
float auNoise(float2 p, float nx) {
    float2 i = floor(p);
    float2 f = fract(p);
    f = f * f * (3.0 - 2.0 * f);
    float x0 = i.x - nx * floor(i.x / nx);
    float x1 = x0 + 1.0;
    x1 = x1 - nx * floor(x1 / nx);
    float a = auHash(float2(x0, i.y));
    float b = auHash(float2(x1, i.y));
    float c = auHash(float2(x0, i.y + 1.0));
    float d = auHash(float2(x1, i.y + 1.0));
    return mix(mix(a, b, f.x), mix(c, d, f.x), f.y);
}
#pragma body
float pulse = beat.x;
float bassB = beat.y;
float trebB = beat.z;
float skyline = misc.x;
float meteors = misc.y;
float mfix = misc.z;
float sea = misc.w;
float heading = vz.x;
float viz = vz.y;
float vizMax = vz.z;
float3 d0 =normalize((scn_frame.inverseViewTransform * float4(_surface.position, 0.0)).xyz);
float3 d = d0;
float wet = 0.0;
float wRho = 1.0;
float wRing = 0.0;
if (sea > 0.5 && d0.y < 0.0) {
    wet = 1.0;
    float3 wCam = (scn_frame.inverseViewTransform * float4(0.0, 0.0, 0.0, 1.0)).xyz;
    float wH = max(wCam.y - (\(floorY)), 6.0);
    float wDep = max(-d0.y, 0.0004);
    float wT = wH / wDep;
    float2 wP = wCam.xz + d0.xz * wT;
    float wFoot = wT / wDep * 0.0009;
    float2 wS = float2(0.0);
    for (int k = 0; k < 6; k++) {
        float fk = float(k);
        float lam = 64.0 * pow(0.62, fk);
        float ang = 1.1 + 1.25 * sin(fk * 2.399 + 0.6);
        float kk = 6.2832 / lam;
        float2 dv = float2(cos(ang), sin(ang));
        float ph = dot(wP, dv) * kk - scn_frame.time * sqrt(9.81 * kk) + fk * 2.1;
        float grp = 0.55 + 0.45 * sin(dot(wP, float2(-dv.y, dv.x)) / (lam * 2.7) + fk * 1.3 + scn_frame.time * 0.05);
        wS += dv * (0.034 * pow(0.72, fk) * cos(ph) * grp) * clamp(1.4 - wFoot / (0.28 * lam), 0.0, 1.0);
    }
    for (int r = 0; r < 6; r++) {
        float4 wRp = r == 0 ? rip0 : (r == 1 ? rip1 : (r == 2 ? rip2 : (r == 3 ? rip3 : (r == 4 ? rip4 : rip5))));
        float2 wQ = wP - wRp.xy;
        float wRr = max(length(wQ), 0.001);
        float wDr = (wRr - wRp.z * 0.2 * wH) / (0.07 * wH);
        float wLife = wRp.w * exp(-wRp.z / 1.2) * smoothstep(0.0, 0.12, wRp.z) * clamp(1.4 - wFoot / (0.05 * wH), 0.0, 1.0);
        float wEnv = exp(-0.5 * wDr * wDr);
        wS += wQ / wRr * (0.05 * wLife * cos(wDr * 2.4) * wEnv);
        wRing += wLife * wEnv * (0.5 + 0.5 * cos(wDr * 2.4));
    }
    float3 wRf = reflect(d0, normalize(float3(-wS.x, 1.0, -wS.y)));
    d = normalize(float3(wRf.x, abs(wRf.y) + 0.0002, wRf.z));
    wRho = mix(0.22, 1.0, pow(1.0 - min(wDep, 1.0), 6.0));
}
float h = clamp(d.y, 0.0, 1.0);
float3 horizon = horizonC;
float3 mid = midC;
float3 top = topC;
float3 c = mix(horizon, mid, smoothstep(0.0, 0.2, h));
c = mix(c, top, smoothstep(0.08, 0.55, h));
float3 m = normalize(moonDir);
float cosT = clamp(dot(d, m), -1.0, 1.0);
float theta = acos(cosT);
float g = max(cosT, 0.0);
c += float3(0.55, 0.72, 1.0) * (pow(g, 260.0) * 0.32 + pow(g, 40.0) * 0.10 + pow(g, 7.0) * 0.03) * (1.0 + 0.4 * pulse) * (1.0 - wet);
float3 up = abs(m.y) > 0.95 ? float3(1.0, 0.0, 0.0) : float3(0.0, 1.0, 0.0);
float3 e1 = normalize(cross(m, up));
float3 e2 = cross(m, e1);
float psi = atan2(dot(d, e2), dot(d, e1));
float rot = scn_frame.time * 0.25;
float bass = 0.0;
float treb = 0.0;
float s = max(sin(theta), 0.0001);
for (int k = 0; k < 10; k++) {
    float a = float(k) * 0.62831853 + rot + 0.35 * sin(float(k) * 1.7);
    float diff = abs(fract((psi - a) / 6.2831853 + 0.5) - 0.5) * 6.2831853;
    float perp = diff * s;
    float sigma = 0.006 + 0.003 * float(k % 3);
    float ray = exp(-(perp * perp) / (2.0 * sigma * sigma)) + 0.18 * exp(-(perp * perp) / (2.0 * sigma * sigma * 30.0));
    if (k % 2 == 0) { bass += ray; } else { treb += ray; }
}
float reach = 1.0 / (1.0 + 1.6 * theta);
c += float3(0.0, 0.95, 1.0) * bass * bassB * reach * 1.4 * (1.0 - wet);
c += float3(1.0, 0.45, 0.05) * treb * trebB * reach * 1.4 * (1.0 - wet);
float mt = mfix >= 0.0 ? mfix : scn_frame.time;
float slot = floor(mt / 13.0);
float ph = mt - slot * 13.0;
float q1 = fract(sin(slot * 91.7 + 3.1) * 43758.5453);
float q2 = fract(sin(slot * 37.3 + 8.9) * 24634.6345);
float q3 = fract(sin(slot * 12.9 + 1.7) * 53758.2931);
float q4 = fract(sin(slot * 63.1 + 5.3) * 31415.9265);
float live = mfix >= 0.0 ? 1.0 : step(0.4, q4);
float mp = ph / 0.9;
float mAz = atan2(m.x, m.z) + (q1 - 0.5) * 1.7;
float mEl = 0.38 + 0.5 * q2;
float slant = 0.4 + 0.5 * q3;
float2 mdir = float2((q1 < 0.5 ? 1.0 : -1.0) * cos(slant), -sin(slant));
float fAz = atan2(d.x, d.z) - mAz;
fAz = fAz - 6.2831853 * floor(fAz / 6.2831853 + 0.5);
float2 mq = float2(fAz * cos(mEl), asin(clamp(d.y, -1.0, 1.0)) - mEl);
float ms = dot(mq, mdir);
float mn = mq.y * mdir.x - mq.x * mdir.y;
float sH = mp * 0.55;
float sT = sH - 0.3 * smoothstep(0.0, 0.25, mp);
float mtrail = smoothstep(sT, sH, ms) * (ms <= sH ? 1.0 : 0.0);
float mcore = exp(-(mn * mn) / (2.0 * 0.0011 * 0.0011));
float mhead = exp(-((ms - sH) * (ms - sH) + mn * mn) / (2.0 * 0.004 * 0.004));
float mfade = smoothstep(0.0, 0.1, mp) * (1.0 - smoothstep(0.75, 1.0, mp));
c += float3(0.75, 0.92, 1.0) * (mcore * mtrail * 1.6 + mhead * 1.2) * mfade * (ph < 0.9 ? 1.0 : 0.0) * live * meteors * step(0.02, d.y);
float az = atan2(d.x, d.z);
float auS = aur.x;
if (auS > 0.002 && wet < 0.5 && d.y > 0.22 && d.y < 0.97) {
    float auT = scn_frame.time;
    float ax = (az - atan2(m.x, m.z)) * 0.15915494;
    float ey = d.y;
    float auLo = aur.y;
    float auMi = aur.z;
    float auHi = aur.w;
    float av = clamp((ey - 0.30) / 0.45, 0.0, 1.0);
    float band = mix(mix(auLo, auMi, smoothstep(0.0, 0.5, av)), auHi, smoothstep(0.5, 1.0, av));
    float wp = auNoise(float2(ax * 6.0 + auT * 0.018, ey * 1.6 + auT * 0.04), 6.0) - 0.5;
    float wq = auNoise(float2(ax * 12.0 - auT * 0.025, ey * 4.0 - auT * 0.08), 12.0) - 0.5;
    float wx = ax + (0.065 + 0.035 * auMi) * wp + 0.032 * wq;
    float fl = 0.45 * auNoise(float2(wx * 20.0, ey * 1.6 + 0.3), 20.0) + 0.33 * auNoise(float2(wx * 44.0, ey * 3.0 + auT * 0.07), 44.0) + 0.22 * auNoise(float2(wx * 92.0 + auT * (0.05 + 0.15 * auHi), ey * 6.5 - auT * 0.12), 92.0);
    float lo = 0.50 - 0.20 * auLo;
    float pl = smoothstep(lo, lo + 0.26, fl);
    float cr = smoothstep(lo + 0.14, lo + 0.38, fl);
    float gl = smoothstep(0.30, 0.80, auNoise(float2(wx * 10.0, ey * 0.8 + 0.7), 10.0));
    float hz = smoothstep(0.25, 0.85, auNoise(float2(ax * 8.0 + auT * 0.01, ey - 0.4), 8.0));
    float hue = auNoise(float2(ax * 5.0 + 3.1, ey * 1.3), 5.0);
    float st = auNoise(float2(wx * 380.0, ey * 2.0), 380.0);
    float gr = auHash(floor(float2(az * 1800.0, ey * 1800.0)) + floor(fract(auT * 0.375) * 64.0) * float2(7.0, 13.0));
    float env = smoothstep(0.24, 0.50, ey) * (1.0 - smoothstep(0.80, 0.97, ey));
    float3 teal = float3(0.0, 0.9, 0.7);
    float3 cyan = float3(0.0, 0.65, 1.0);
    float3 blue = float3(0.05, 0.22, 1.0);
    float3 violet = float3(0.45, 0.15, 0.95);
    float3 col = mix(teal, cyan, hue);
    col = mix(col, blue, smoothstep(0.45, 1.0, av) * 0.6);
    col = mix(col, float3(0.95, 0.25, 0.75), (1.0 - smoothstep(0.0, 0.3, av)) * (0.10 + 0.5 * auLo));
    float3 lum = col * pl * 0.85 + float3(0.35, 1.0, 0.9) * cr * 0.30 + teal * gl * 0.12;
    lum *= (0.82 + 0.18 * (1.0 - st)) * (0.74 + 0.52 * gr);
    lum += mix(mix(blue, violet, hue), midC * 1.8, 0.3) * hz * 0.14 * (0.85 + 0.3 * gr);
    float3 al = clamp(lum * (0.30 + 1.05 * band * band) * auS * env, 0.0, 1.0);
    c += al * (1.0 - min(c, float3(1.0)));
}
float rf = 0.0;
float rn = 0.0;
float amp = 1.0;
float fr = 2.0;
for (int i = 0; i < 5; i++) {
    rf += amp * (1.0 - abs(sin(az * fr + 1.7 + float(i) * 2.3)));
    rn += amp * (1.0 - abs(sin(az * fr + 4.1 + float(i) * 1.9)));
    amp *= 0.55;
    fr = fr * 2.0 + 1.0;
}
float topF = 0.016 + 0.115 * rf / 2.11;
float topN = 0.005 + 0.068 * rn / 2.11;
float yy = d.y;
float above = step(0.0, yy);
float inF = above * (1.0 - smoothstep(topF - 0.0005, topF + 0.0005, yy));
float inN = above * (1.0 - smoothstep(topN - 0.0005, topN + 0.0005, yy));
c = mix(c, mix(horizon, mid * 0.5, smoothstep(0.0, 0.045, yy)), inF);
c = mix(c, mix(horizon, mid * 0.18, smoothstep(0.0, 0.035, yy)), inN);
float dF = (yy - topF) / 0.0014;
float dN = (yy - topN) / 0.0014;
c += wireC * float3(1.0, 2.0, 1.0) * 0.55 * exp(-dF * dF) * above * (1.0 - inN);
c += float3(0.1, 0.85, 1.0) * 0.6 * exp(-dN * dN) * above;
float vzCp = (az - heading) / \(vzP) + 0.5;
float vzGi = floor(vzCp);
float vzGm = vzGi - \(vzN) * 5.0 * floor(vzGi / (\(vzN) * 5.0));
float vzBr = floor((vzGi + 1.0) / 4.0);
float vzPos = vzGi + 1.0 - 4.0 * vzBr;
float vzRp = (yy - \(vzBase)) / \(vzP);
float vzVis = viz * (1.0 - inF) * (1.0 - inN);
float vzRi = floor(vzRp);
float vzRows = vizMax / \(vzP);
if (vzVis > 0.002 && vzRp > 0.0 && vzRi <= vzRows && vzPos < 2.5) {
    float vzBq = vzBr + 15.0;
    int vzI = int(abs(vzBq - 30.0 * floor(vzBq / 30.0) - 15.0));
    float4 vzQ = vzI < 4 ? spec0 : (vzI < 8 ? spec1 : (vzI < 12 ? spec2 : spec3));
    float4 vzC = vzI < 4 ? cap0 : (vzI < 8 ? cap1 : (vzI < 12 ? cap2 : cap3));
    float vzV = vzQ[vzI & 3];
    float vzK = vzC[vzI & 3];
    float vzLit = clamp((vzV * vzRows - vzRi - 0.1) * 2.0, 0.0, 1.0);
    float vzCapRow = min(floor(vzK * vzRows) + 1.0, vzRows);
    float vzIsCap = step(0.05, vzK) * (1.0 - min(abs(vzRi - vzCapRow), 1.0));
    float vzH1 = fract(sin(dot(float2(vzGm, vzRi), float2(12.9898, 78.233))) * 43758.5453);
    float vzH2 = fract(vzH1 * 91.7 + 0.31);
    float vzFx = fract(vzCp) - 0.5 + 0.16 * sin(scn_frame.time * 0.9 + 6.2832 * vzH1);
    float vzFy = fract(vzRp) - 0.5 + 0.16 * sin(scn_frame.time * 1.1 + 6.2832 * vzH2);
    float vzR2 = (vzFx * vzFx + vzFy * vzFy) * \(vzP * vzP / (vzSig * vzSig));
    float vzDot = exp(-vzR2) + 0.3 * exp(-vzR2 / 5.0);
    float vzHot = exp(-vzR2 * 3.0);
    float vzTw = 0.82 + 0.18 * sin(scn_frame.time * (2.0 + 3.0 * vzH1) + 40.0 * vzH2);
    float3 vzTint = mix(float3(0.0, 0.9, 1.0), float3(1.0, 1.0, 1.0), clamp(vzRi / max(vzRows, 1.0), 0.0, 1.0) * 0.7);
    c += (vzTint * vzDot * (vzLit * 1.6 + (vzRi < vzRows ? \(vzGhost) : 0.0)) + float3(1.0) * vzHot * vzLit * 0.7) * vzTw * vzVis;
    c += (float3(1.0, 0.55, 0.1) * vzDot * 1.8 + float3(1.0, 0.9, 0.7) * vzHot * 0.6) * vzIsCap * vzVis;
}
float tu = (az + 3.14159265) / 6.2831853 * 1800.0;
float tv = yy / 0.0035;
float2 tcid = float2(floor(tu), floor(tv));
float2 tcf = float2(fract(tu), fract(tv)) - 0.5;
float thh = fract(sin(dot(tcid, float2(12.9898, 78.233))) * 43758.5453);
float townN = 0.5 * sin(az * 3.0 + 1.1) + 0.3 * sin(az * 7.0 + 0.4) + 0.2 * sin(az * 17.0 + 2.0);
float tprob = smoothstep(0.1, 0.45, townN) * (0.62 - 0.13 * tcid.y);
float tlit = step(thh, tprob) * step(0.0, tv) * step(tv, 4.0);
float ttw = 0.65 + 0.35 * sin(scn_frame.time * (1.0 + 3.0 * thh) + thh * 40.0);
float tdot = 1.0 - smoothstep(0.12, 0.38, length(tcf));
float3 tlc = thh < tprob * 0.5 ? float3(0.9, 0.95, 1.0) : (thh < tprob * 0.8 ? float3(0.2, 0.85, 1.0) : float3(1.0, 0.5, 0.1));
c += tlc * tlit * ttw * tdot * 1.1 * skyline;
if (wet > 0.5) {
    float3 wBody = topC * 0.7 + midC * 0.1;
    c = mix(wBody, c, wRho);
    c += mix(wireC, float3(0.7, 1.0, 1.0), 0.5) * wRing * 0.8;
}
_surface.diffuse = float4(c, 1.0);
"""
if flags.contains("--dumpsky") { print(skyShader); exit(0) }   // test aid: print the sky shader's source (to try it in the Metal compiler)
// Drifting lights: a haze of soft glowing motes in the air around the road (fireflies, embers, ice dust: the colour follows the zone). They appear in a box
// ahead of the car and then stay where they are in the world, so you stream past them; more of them the faster you go. The game moves them itself, not
// SceneKit's particle system, so that a bass hit can make the fine dust shiver in place, like powder in front of a woofer's port.
func vibeOf(_ bass: Float, _ mid: Float) -> Float { smooth(0.25, 0.7, max(bass, 0.45 * mid)) }   // 0 for anything softer than a real hit, 1 for a hard one
func jitter(_ i: Int, _ f: Int) -> SIMD3<Float> {   // a fresh random nudge for particle i on frame f
    var h = UInt32(truncatingIfNeeded: i &* 73856093 &+ f &* 19349663) &+ 2463534242
    func next() -> Float { h ^= h << 13; h ^= h >> 17; h ^= h << 5; return Float(h & 0xFFFF) / 32767.5 - 1 }
    return [next(), next(), next()]
}
final class Dust {
    static let cap = 800
    let node = SCNNode(), material = SCNMaterial(), uv: SCNGeometrySource, tris: SCNGeometryElement
    var pos = [SIMD3<Float>](repeating: .zero, count: Dust.cap), vel = [SIMD3<Float>](repeating: .zero, count: Dust.cap)
    var age = [Float](repeating: 0, count: Dust.cap), life = [Float](repeating: 1, count: Dust.cap), size = [Float](repeating: 0.13, count: Dust.cap)
    var started = false
    init() {
        var uvs = [SIMD2<Float>](), idx = [UInt32]()
        for i in 0..<Dust.cap { uvs += [[0, 0], [1, 0], [1, 1], [0, 1]]; let b = UInt32(i * 4); idx += [b, b + 1, b + 2, b, b + 2, b + 3] }
        uv = gsrc(uvs, .texcoord, 2); tris = SCNGeometryElement(indices: idx, primitiveType: .triangles)
        material.lightingModel = .constant; material.blendMode = .add; material.writesToDepthBuffer = false; material.isDoubleSided = true
        material.diffuse.contents = NSImage(size: NSSize(width: 32, height: 32), flipped: false) { _ in
            NSGradient(colors: [.white, NSColor(white: 1, alpha: 0.3), .clear], atLocations: [0, 0.35, 1], colorSpace: .sRGB)!
                .draw(fromCenter: NSPoint(x: 16, y: 16), radius: 0, toCenter: NSPoint(x: 16, y: 16), radius: 16, options: [])
            return true }
        material.multiply.contents = NSColor(red: 1, green: 0.8, blue: 0.95, alpha: 1)
        node.castsShadow = false
    }
    // born somewhere in a box 80 m wide, 20 m high and 120 m long that starts 15 m behind the car, drifting about 0.8 m/s in a random direction for 5 to 9 s
    func respawn(_ i: Int, _ car: SIMD3<Float>, _ fwd: SIMD3<Float>, _ left: SIMD3<Float>) {
        func r() -> Float { Float.random(in: 0...1) }
        pos[i] = car + left * ((r() - 0.5) * 80) + SIMD3<Float>(0, -4 + 20 * r(), 0) + fwd * (-15 + 120 * r())
        var d = SIMD3<Float>(r() - 0.5, r() - 0.5, r() - 0.5); if length(d) < 0.05 { d = [0, 1, 0] }
        vel[i] = normalize(d) * (0.4 + 0.8 * r()); life[i] = 5 + 4 * r(); age[i] = 0; size[i] = 0.06 + 0.14 * r()
    }
    // shake: 0...1, how hard the bass is hitting; frame: changes every frame so every frame's nudge is new. At 60 to 120 frames a second the dust fizzes and shivers.
    func update(dt: Float, car: SIMD3<Float>, heading th: Float, count: Int, shake: Float, camR: SIMD3<Float>, camU: SIMD3<Float>, frame f: Int) {
        let fwd = SIMD3<Float>(sin(th), 0, cos(th)), left = SIMD3<Float>(cos(th), 0, -sin(th))
        if !started { started = true; for i in 0..<Dust.cap { respawn(i, car, fwd, left); age[i] = life[i] * Float.random(in: 0...1); pos[i] += vel[i] * age[i] } }
        var verts = [SIMD3<Float>](repeating: car, count: Dust.cap * 4)
        for i in 0..<min(Dust.cap, count) {
            age[i] += dt; pos[i] += vel[i] * dt
            let rel = pos[i] - car
            if age[i] >= life[i] || dot(rel, fwd) < -30 || dot(rel, rel) > 250 * 250 { respawn(i, car, fwd, left) }
            let u = age[i] / life[i], env = min(1, u / 0.15) * min(1, (1 - u) / 0.3)   // fade in over the first 15% of its life, out over the last 30%
            var p = pos[i]
            if shake > 0.001 { p += jitter(i, f) * (shake * min(0.5, max(0.03, 0.004 * max(distance(p, car), 1)))) }   // the same shiver at any distance on screen
            let s = 0.5 * size[i] * dustScale * env * (1 + 0.2 * shake), rr = camR * s, uu = camU * s
            verts[i * 4] = p - rr - uu; verts[i * 4 + 1] = p + rr - uu; verts[i * 4 + 2] = p + rr + uu; verts[i * 4 + 3] = p - rr + uu
        }
        let g = SCNGeometry(sources: [gsrc(verts, .vertex, 3), uv], elements: [tris]); g.materials = [material]
        node.geometry = g
    }
}

func makeSkyDome() -> (node: SCNNode, material: SCNMaterial) {
    let m = skyMat(mat(nil))
    m.shaderModifiers = [.surface: skyShader]
    m.setValue(SCNVector3(0, 0.4, 1), forKey: "moonDir")
    let p0 = palettes[0]
    m.setValue(vec(p0.horizon), forKey: "horizonC"); m.setValue(vec(p0.mid), forKey: "midC"); m.setValue(vec(p0.top), forKey: "topC"); m.setValue(vec(p0.wire), forKey: "wireC")
    // every uniform takes a Metal buffer slot of its own and a shader gets 31 in all, so the small ones travel packed in float4s
    m.setValue(SCNVector4(1, 1, CGFloat(meteorAid), 1), forKey: "misc")   // town lights, shooting stars, the shooting-star clock (a test aid: -1 = real time), ocean
    for k in ["beat", "vz", "aur", "spec0", "spec1", "spec2", "spec3", "cap0", "cap1", "cap2", "cap3"] { m.setValue(SCNVector4(0, 0, 0, 0), forKey: k) }   // beat: moon pulse, bass beams, treble beams; vz: drone show heading, fade, height; aur: northern lights strength, then low / mid / high level
    for k in 0..<6 { m.setValue(SCNVector4(0, 0, 99, 0), forKey: "rip\(k)") }   // x, z, age (s), strength: a ring dropped on the sea
    let g = SCNSphere(radius: 48); g.segmentCount = 48; g.materials = [m]
    let n = SCNNode(geometry: g); n.renderingOrder = -102
    return (n, m)
}

// The northern lights answer three levels: lows, mids, highs. Each is the equaliser's bands for that range (squared, so the loud parts stand out) plus the
// hit flash of the matching group; they come up fast and go down slowly, so the curtains swell on a kick and shimmer on the hats instead of strobing.
func auroraWant(_ spec: (Int) -> Float, _ flash: SIMD3<Float>) -> SIMD3<Float> {
    func band(_ a: Int, _ b: Int) -> Float { let m = (a...b).reduce(Float(0)) { $0 + spec($1) } / Float(b - a + 1); return m * m }
    return [clamp(band(0, 3) + 0.6 * flash.x), clamp(band(4, 10) + 0.6 * flash.y), clamp(band(11, 15) + 0.6 * flash.z)]
}
func auroraStep(_ lv: SIMD3<Float>, _ want: SIMD3<Float>, _ dt: Float) -> SIMD3<Float> {
    var o = lv
    for i in 0..<3 { o[i] += (want[i] - lv[i]) * (1 - exp(-dt * (want[i] > lv[i] ? 14 : 2.4))) }
    return o
}

// Disco beams: thin rays fanning out from the ball over a golden spiral of directions, each fading to nothing along its length
// (added to the sky, so they glow), the whole fan turning on a tilted axis. They stop short of the camera on purpose.
let yawAid: Float = (CommandLine.arguments.compactMap { $0.hasPrefix("--yaw=") ? Float($0.dropFirst(6)) : nil }.first ?? 0) * Float.pi / 180   // test aid: turn the camera sideways (degrees, + = right)
let camAid: SIMD3<Float> = CommandLine.arguments.compactMap { a -> SIMD3<Float>? in   // test aid: move the camera off the driver's seat, in the car's frame (x = left, y = up, z = forward), e.g. --cam=-5,2,12
    guard a.hasPrefix("--cam=") else { return nil }
    let p = a.dropFirst(6).split(separator: ",").compactMap { Float($0) }; return p.count == 3 ? [p[0], p[1], p[2]] : nil }.first ?? [0, 0, 0]
let beamsForce: Float? = flags.contains("--beams=on") ? 1 : flags.contains("--beams=off") ? 0 : nil   // test aid
// The disco beams are painted in the sky shader (see skyShader): rays from the moon that run on to the horizon. BASS rays (cyan) follow the
// low band of the music, TREBLE rays (orange) the high band; a beat drop or the B key flashes both. Normally they are off.

func makeMoon() -> SCNNode {
    let n = SCNNode()
    func part(_ g: SCNGeometry, _ m: SCNMaterial, _ order: Int) -> SCNNode {
        g.materials = [skyMat(m)]; let nd = SCNNode(geometry: g); nd.renderingOrder = order; return nd
    }
    let ballMat = moonBallMat
    ballMat.diffuse.contents = moonTexture()
    ballMat.isDoubleSided = false   // sky objects skip the depth test, so draw only the near surface: otherwise the far side shows through
    ballMat.shaderModifiers = [.surface: moonShader]
    for k in ["boost", "bassHit", "seed"] { ballMat.setValue(NSNumber(value: Float(0)), forKey: k) }   // so the first frame has them
    let sphere = SCNSphere(radius: 3.2); sphere.segmentCount = 64
    let ball = part(sphere, ballMat, -98); ball.name = "ball"
    ball.runAction(.repeatForever(.rotateBy(x: 0, y: .pi * 2, z: 0, duration: 36)))
    let tilt = SCNNode(); tilt.eulerAngles.z = 0.35; tilt.addChildNode(ball)   // a disco ball hangs a little crooked
    let squash = SCNNode(); squash.name = "squash"; squash.addChildNode(tilt); n.addChildNode(squash)   // the game squashes this back to round each frame
    return n
}

let regenDecel: [Float] = [0, 1.4, 2.8, 4.4, 6.2]   // m/s^2 of motor braking when you lift, per regen level (4 is one-pedal driving)
let regenNames = ["off: it coasts", "light", "medium", "strong", "one pedal"]

// MARK: - Traffic
// Indian traffic in retrowave neon: bikes (often with a pillion), auto-rickshaws, small hatchbacks, kaali-peeli taxis, decorated lorries, state buses
// and tractor-trolleys. Same-way traffic keeps to the left lane (overtake in the right one), oncoming traffic uses the right lane. They queue behind
// slower vehicles, bikes and autos weave a little, and hitting one costs you speed (least for a bike, most for a lorry).
struct Vehicle {
    var s, o, dir, v, free: Float
    let node: SCNNode
    var kind = 0, o0: Float = 0, ph: Float = 0
    var dead: Float = -1
    var role = 0, owner = 0                       // role: 0 traffic, 1 a prop of a scene (a wreck, a cow: never moves), 2 an actor its scene moves (a herd, a dog); owner: the scene's anchor row
    var hl: Float = 0, hw: Float = 0, hitK: Float = -1   // props and actors: footprint half-length / half-width in the road's frame, and how hard a crash is
    var ob: Float = 0, home: Float = 0            // lane position before the sway, and the lane it belongs to
    var ovt = 0, wait: Float = 0, lead: Float = 0 // 0 in its lane, 1 pulled out to overtake, 2 tucking back in; how long it has sat behind something; seconds it signals before it moves
    var sig = 0, sigSide = 1, sigWant = 0, sigHold: Float = 0   // signalling habit (0 honest, 1 wrong side, 2 none, 3 stuck on one side, 4 hazards), the side it is about to turn to, how long to keep signalling
    var stuck: Float = 0, wrongWay = false
    var honkT: Float = 0
    var shift: Float = 0, yieldT: Float = 0     // how far it has pulled toward the edge to let someone coming at it through, and for how much longer it will
    var indL: SCNNode? = nil, indR: SCNNode? = nil
    init(s: Float, o: Float, dir: Float, v: Float, free: Float, node: SCNNode, kind: Int = 0, o0: Float = 0, ph: Float = 0) {
        self.s = s; self.o = o; self.dir = dir; self.v = v; self.free = free; self.node = node; self.kind = kind; self.o0 = o0; self.ph = ph
        ob = o0; home = o0 > 0 ? 2 : -2
    }
    var len: Float { hl > 0 ? hl * 2 : vKinds[kind].len }
    var wid: Float { hw > 0 ? hw * 2 : vKinds[kind].wid }
    var crash: Float { hitK >= 0 ? hitK : vKinds[kind].hit }
}
struct Obs { var s, o, dir, v, len, wid: Float; var alive: Bool; var wrong = false }   // one thing on the road as the drivers see it (dir 0: a prop or an animal, a stationary obstacle)
struct VKind { let name: String, len: Float, wid: Float, speed: ClosedRange<Float>, weight: Int, hit: Float, sway: Float }   // speed: m/s going the same way (oncoming is 4 faster); hit: how hard a crash is, 1 = a lorry; sway: how far it weaves
let vKinds: [VKind] = [
    VKind(name: "bike", len: 2.0, wid: 0.9, speed: 13...23, weight: 24, hit: 0.5, sway: 0.5),
    VKind(name: "auto", len: 2.8, wid: 1.4, speed: 9...14, weight: 18, hit: 0.7, sway: 0.35),
    VKind(name: "hatch", len: 3.6, wid: 1.6, speed: 11...20, weight: 14, hit: 1, sway: 0.1),
    VKind(name: "taxi", len: 4.4, wid: 1.7, speed: 11...18, weight: 10, hit: 1, sway: 0.1),
    VKind(name: "truck", len: 8.2, wid: 2.4, speed: 8...13, weight: 16, hit: 1, sway: 0.05),
    VKind(name: "bus", len: 10.4, wid: 2.5, speed: 10...16, weight: 12, hit: 1, sway: 0.05),
    VKind(name: "tractor", len: 7.6, wid: 2.4, speed: 5...8, weight: 6, hit: 1, sway: 0),
]
let neons: [SIMD3<Float>] = [[0, 0.9, 1], [1, 0.45, 0.05], [1, 0.2, 0.8], [0.4, 1, 0.2], [1, 0.72, 0.02]]   // cyan, saffron, rani pink, parrot green, marigold
let busBoards = ["KSRTC\nMUNNAR", "TNSTC\nOOTY", "KSRTC\nMYSURU", "APSRTC\nTIRUMALA", "SETC\nMADURAI", "SUPER FAST\nKOCHI", "TSRTC\nSRISAILAM", "EXPRESS\nBENGALURU", "EXPRESS\nGOA", "EXPRESS\nPUNE"]   // the state transport corporations of the south (and two from up the coast)
// One look for everything that lives on the road: smooth, simple, from the future. Vehicles are dark glossy pills edged in neon (a Tron rim light), people and animals are
// glowing stick figures made of round tubes, and all of them glitch with the music: on a hit, slices of the body jump sideways. The colour decides the shading: a dark
// colour is a body (shaded from above, with a rim light in its own hue), a bright one (any channel over 0.75) is a neon tube or a lamp (white-hot in the middle).
// fx = (how hard the music is hitting 0...1, how much of it this material shows, hologram scan lines, glitching with no music at all)
let futureFragment = """
#pragma arguments
float4 fx;
#pragma body
float3 c0 = _surface.diffuse.rgb;
float mx = max(c0.r, max(c0.g, c0.b));
float glow = step(0.75, mx);
float3 n = normalize(_surface.normal);
float3 v = normalize(-_surface.position);
float ndv = clamp(abs(dot(n, v)), 0.0, 1.0);
float rim = pow(1.0 - ndv, 2.4);
float3 nw = normalize((scn_frame.inverseViewTransform * float4(n, 0.0)).xyz);
float3 wp = (scn_frame.inverseViewTransform * float4(_surface.position, 1.0)).xyz;
float3 hue = c0 / max(mx, 0.002);
float3 body = c0 * (0.7 + 0.9 * clamp(nw.y, 0.0, 1.0)) + hue * rim * 0.95;
float3 tube = c0 * (0.75 + 0.3 * ndv) + float3(0.12) * pow(ndv, 3.0);
float3 c = mix(body, tube, glow);
c *= 1.0 - 0.2 * fx.z * (0.5 + 0.5 * sin(wp.y * 70.0 - scn_frame.time * 3.0));
_surface.diffuse = float4(c, 1.0);
"""
let futureGeometry = """
#pragma arguments
float4 fx;
#pragma body
float3 p = _geometry.position.xyz;
float3 org = (scn_node.modelTransform * float4(0.0, 0.0, 0.0, 1.0)).xyz;
float tick = floor(scn_frame.time * 14.0);
float band = floor(p.y * 7.0 + 50.0);
float h = fract(sin(dot(float3(band, tick, org.x * 0.37 + org.z * 0.61 + floor((p.x + p.z) * 1.7)), float3(12.9898, 78.233, 37.719))) * 43758.5453);
float amt = clamp(max(fx.x, fx.w) * fx.y, 0.0, 1.0);
float hit = step(1.0 - 0.5 * amt, h);
p.x += hit * (fract(h * 91.7) - 0.5) * 0.8 * fx.y;
_geometry.position = float4(p, 1.0);
"""
func futureMat(_ share: Float, scan: Float, tremor: Float) -> SCNMaterial {
    let m = mat(nil); m.shaderModifiers = [.surface: futureFragment, .geometry: futureGeometry]
    m.setValue(SCNVector4(0, CGFloat(share), CGFloat(scan), CGFloat(tremor)), forKey: "fx")
    return m
}
let trafficMat = futureMat(0.22, scan: 0, tremor: 0)     // vehicles and props: a little glitch on a hit
let lifeMat = futureMat(1, scan: 1, tremor: 0.12)         // people and animals: scan lines, a constant flicker, and the full glitch on a hit
func lifeGeo(_ b: Buf) -> SCNGeometry { let g = geometry(b.P, b.N, b.C); g.materials = [lifeMat]; return g }
func propGeo(_ b: Buf) -> SCNGeometry { let g = geometry(b.P, b.N, b.C); g.materials = [trafficMat]; return g }
func rgb(_ c: NSColor) -> SIMD3<Float> { let s = c.usingColorSpace(.sRGB) ?? c; return [Float(s.redComponent), Float(s.greenComponent), Float(s.blueComponent)] }

extension Buf {
    func box(_ c: SIMD3<Float>, _ s: SIMD3<Float>, _ col: SIMD3<Float>) {   // an axis-aligned box centred at c, size s (x across, y up, z forward)
        let h = s / 2
        func p(_ x: Float, _ y: Float, _ z: Float) -> SIMD3<Float> { [c.x + x * h.x, c.y + y * h.y, c.z + z * h.z] }
        quad(p(-1, -1, -1), p(1, -1, -1), p(1, 1, -1), p(-1, 1, -1), col); quad(p(1, -1, 1), p(-1, -1, 1), p(-1, 1, 1), p(1, 1, 1), col)
        quad(p(-1, -1, 1), p(-1, -1, -1), p(-1, 1, -1), p(-1, 1, 1), col); quad(p(1, -1, -1), p(1, -1, 1), p(1, 1, 1), p(1, 1, -1), col)
        quad(p(-1, 1, -1), p(1, 1, -1), p(1, 1, 1), p(-1, 1, 1), col); quad(p(-1, -1, 1), p(1, -1, 1), p(1, -1, -1), p(-1, -1, -1), col)
    }
    // ---- the smooth shapes everything on the road is made of: rounded solids, tubes with round ends, rings ----
    // a smooth triangle with a normal at each corner, placed like quad() (turned by `rot` and moved to `org` when `xf` is set)
    func tri(_ a: SIMD3<Float>, _ b: SIMD3<Float>, _ c: SIMD3<Float>, _ na: SIMD3<Float>, _ nb: SIMD3<Float>, _ nc: SIMD3<Float>, _ col: SIMD3<Float>) {
        func t(_ p: SIMD3<Float>) -> SIMD3<Float> { xf ? rot * p + org : p }
        func r(_ n: SIMD3<Float>) -> SIMD3<Float> { xf ? rot * n : n }
        P += [t(a), t(b), t(c)]; N += [r(na), r(nb), r(nc)]; C += [SIMD4(col, 1), SIMD4(col, 1), SIMD4(col, 1)]
    }
    // a surface of smooth quads: `at(i, j)` gives the point and its normal for i in 0...ni, j in 0...nj
    func grid(_ ni: Int, _ nj: Int, _ col: SIMD3<Float>, _ at: (Int, Int) -> (SIMD3<Float>, SIMD3<Float>)) {
        var g = [[(SIMD3<Float>, SIMD3<Float>)]]()
        for i in 0...ni { g.append((0...nj).map { at(i, $0) }) }
        for i in 0..<ni {
            for j in 0..<nj {
                let a = g[i][j], b = g[i + 1][j], c = g[i + 1][j + 1], d = g[i][j + 1]
                tri(a.0, b.0, c.0, a.1, b.1, c.1, col); tri(a.0, c.0, d.0, a.1, c.1, d.1, col)
            }
        }
    }
    // a rounded solid about c with radii r: a superellipsoid. e1 shapes it along y and e2 around it: 1 and 1 is an egg, 0.4 a soft box, 0.15 nearly a box (a cylinder on the y axis if e2 is 1)
    func blob(_ c: SIMD3<Float>, _ r: SIMD3<Float>, _ e1: Float, _ e2: Float, _ col: SIMD3<Float>, _ nv: Int = 8, _ nu: Int = 16) {
        func sp(_ w: Float, _ e: Float) -> Float { w < 0 ? -pow(-w, e) : pow(w, e) }
        func sg(_ w: Float) -> Float { w < 0 ? -1 : 1 }
        grid(nv, nu, col) { i, j in
            let eta = -Float.pi / 2 + Float.pi * Float(i) / Float(nv), om = -Float.pi + 2 * Float.pi * Float(j) / Float(nu)
            let ce = cos(eta), se = sin(eta), co = cos(om), so = sin(om)
            let p = SIMD3<Float>(r.x * sp(ce, e1) * sp(co, e2), r.y * sp(se, e1), r.z * sp(ce, e1) * sp(so, e2))
            let ax = max(abs(p.x / r.x), 1e-4), az = max(abs(p.z / r.z), 1e-4), ay = max(abs(p.y / r.y), 1e-4)
            let a = max(pow(ax, 2 / e2) + pow(az, 2 / e2), 1e-6), k = pow(a, e2 / e1 - 1)   // the gradient of the implicit form gives the outward normal
            let n = SIMD3<Float>(sg(p.x) * k * pow(ax, 2 / e2 - 1) / r.x, sg(p.y) * pow(ay, 2 / e1 - 1) / r.y, sg(p.z) * k * pow(az, 2 / e2 - 1) / r.z)
            let l = length(n)
            return (c + p, l > 1e-9 ? n / l : [0, sg(p.y), 0])
        }
    }
    func ball(_ c: SIMD3<Float>, _ r: Float, _ col: SIMD3<Float>) { blob(c, [r, r, r], 1, 1, col, 7, 12) }
    // a tube with round ends from a to b: a limb, a stripe, a bar, a post
    func pill(_ a: SIMD3<Float>, _ b: SIMD3<Float>, _ r: Float, _ col: SIMD3<Float>, _ ns: Int = 8, _ nc: Int = 3) {
        let d = b - a, l = length(d)
        guard l > 1e-5 else { ball(a, r, col); return }
        let ax = d / l
        var u = cross(ax, [0, 1, 0]); if length(u) < 1e-3 { u = cross(ax, [1, 0, 0]) }
        u = normalize(u); let v = cross(ax, u)
        var rings: [(t: Float, rad: Float, na: Float)] = []   // along the axis: offset from a, radius, and the axial part of the normal
        for k in 0...nc { let ph = Float.pi / 2 * Float(k) / Float(nc); rings.append((-r * cos(ph), r * sin(ph), -cos(ph))) }
        for k in (0...nc).reversed() { let ph = Float.pi / 2 * Float(k) / Float(nc); rings.append((l + r * cos(ph), r * sin(ph), cos(ph))) }
        grid(rings.count - 1, ns, col) { i, j in
            let th = 2 * Float.pi * Float(j) / Float(ns), rd = u * cos(th) + v * sin(th), g = rings[i]
            return (a + ax * g.t + rd * g.rad, rd * (g.rad / r) + ax * g.na)
        }
    }
    // a ring (a doughnut): major radius R, tube radius r, lying round `axis`
    func torus(_ c: SIMD3<Float>, _ axis: SIMD3<Float>, _ R: Float, _ r: Float, _ col: SIMD3<Float>, _ nu: Int = 18, _ nv: Int = 6) {
        let ax = normalize(axis); var u = cross(ax, [0, 1, 0]); if length(u) < 1e-3 { u = cross(ax, [1, 0, 0]) }
        u = normalize(u); let v = cross(ax, u)
        grid(nu, nv, col) { i, j in
            let th = 2 * Float.pi * Float(i) / Float(nu), ph = 2 * Float.pi * Float(j) / Float(nv), rd = u * cos(th) + v * sin(th)
            return (c + rd * (R + r * cos(ph)) + ax * (r * sin(ph)), rd * cos(ph) + ax * sin(ph))
        }
    }
    // a wheel on an x axle: a dark rounded disc with a neon ring on each face (a light-cycle wheel)
    func wheel(_ c: SIMD3<Float>, _ r: Float, _ w: Float, _ tyre: SIMD3<Float>, _ rim: SIMD3<Float>) {
        let (r0, o0, x0) = (rot, org, xf)
        rot = simd_float3x3(simd_quatf(angle: -Float.pi / 2, axis: [0, 0, 1])); org = c; xf = true   // the disc is built on the y axis, then laid on its side
        blob([0, 0, 0], [r, w / 2, r], 0.16, 1, tyre, 5, 20)
        (rot, org, xf) = (r0, o0, x0)
        for s: Float in [-1, 1] { torus([c.x + s * (w / 2 + 0.012), c.y, c.z], [1, 0, 0], r * 0.72, max(0.022, r * 0.065), rim, 20, 5) }
    }
}

let truckPrints = ["HORN\nOK PLEASE", "SOUND\nHORN", "AMMA APPA\nTHUNAI", "USE DIPPER\nAT NIGHT", "NAMMA\nKARNATAKA", "ENTE\nKERALAM", "MAA TELUGU\nTALLI", "NATIONAL\nPERMIT", "MERA BHARAT\nMAHAN"]   // what the lorries say on their tails (the lettering is a dot-matrix lamp board)

// Every kind is a few soft shapes: a dark tinted body (with the neon rim light of its accent colour), glass, neon stripes and lamps, wheels that are rings of light. +z is forward, +x its left.
func makeVehicle(_ kind: Int, _ ac: SIMD3<Float>, _ variant: Int) -> SCNNode {
    let b = Buf()
    let body = ac * 0.03, glass: SIMD3<Float> = [0, 0.02, 0.05], trim: SIMD3<Float> = [0.01, 0.01, 0.03]
    let white: SIMD3<Float> = [1, 1, 1], red: SIMD3<Float> = [1, 0.05, 0.05], amber = neons[4], pale: SIMD3<Float> = [0.5, 0.82, 0.95]
    func bl(_ x: Float, _ y: Float, _ z: Float, _ rx: Float, _ ry: Float, _ rz: Float, _ e: Float, _ c: SIMD3<Float>) { b.blob([x, y, z], [rx, ry, rz], e, e, c, 10, 20) }
    func pl(_ x1: Float, _ y1: Float, _ z1: Float, _ x2: Float, _ y2: Float, _ z2: Float, _ r: Float, _ c: SIMD3<Float>) { b.pill([x1, y1, z1], [x2, y2, z2], r, c) }
    func ball(_ x: Float, _ y: Float, _ z: Float, _ r: Float, _ c: SIMD3<Float>) { b.ball([x, y, z], r, c) }
    func wh(_ x: Float, _ y: Float, _ z: Float, _ r: Float, _ w: Float) { b.wheel([x, y, z], r, w, ac * 0.025, ac) }
    var extra: [SCNNode] = []
    func board(_ text: String, _ style: Int, _ w: CGFloat, _ h: CGFloat, _ at: SCNVector3, _ back: Bool) {   // a dot-matrix lamp board: HORN OK PLEASE across a lorry's tail, the route on a bus
        let n = SCNNode(geometry: SCNPlane(width: w, height: h)); n.geometry!.materials = [dotMat(text, style: style)]; n.position = at; if back { n.eulerAngles.y = .pi }; extra.append(n)
    }
    switch vKinds[kind].name {
    case "bike":   // a commuter bike: a pill of a frame, a ring wheel at each end, the rider a glowing stick figure in a neon helmet; variant 1 carries a pillion
        wh(0, 0.33, 0.8, 0.33, 0.1); wh(0, 0.33, -0.82, 0.33, 0.12)
        bl(0, 0.6, -0.05, 0.1, 0.18, 0.62, 0.5, body); bl(0, 0.88, 0.3, 0.14, 0.13, 0.32, 0.55, body); bl(0, 0.9, -0.38, 0.12, 0.06, 0.3, 0.6, trim)
        pl(0, 1.03, 0.12, 0, 1.03, 0.5, 0.025, ac)
        pl(0, 0.36, 0.8, 0, 1.02, 0.66, 0.028, trim); pl(-0.36, 1.1, 0.62, 0.36, 1.1, 0.62, 0.022, trim)
        ball(0, 1.0, 0.92, 0.07, white); ball(0, 0.88, -1.03, 0.05, red)
        func rider(_ z: Float, _ c: SIMD3<Float>, _ helmet: SIMD3<Float>, _ handZ: Float, _ handY: Float) {
            pl(0, 1.0, z - 0.1, 0, 1.56, z + 0.04, 0.1, c); ball(0, 1.78, z + 0.1, 0.14, helmet)
            for s: Float in [-1, 1] { pl(s * 0.15, 1.48, z + 0.05, s * 0.34, handY, handZ, 0.04, c); pl(s * 0.1, 0.98, z - 0.1, s * 0.2, 0.52, z + 0.32, 0.055, c) }
        }
        rider(-0.12, pale, ac, 0.62, 1.1)
        if variant == 1 { rider(-0.62, pale, white, -0.3, 1.2) }
    case "auto":   // an auto-rickshaw: three ring wheels, a soft egg of a body, a marigold canopy on four posts, the driver a glowing stick figure up front
        wh(0, 0.28, 1.0, 0.28, 0.12); wh(0.64, 0.28, -0.75, 0.28, 0.14); wh(-0.64, 0.28, -0.75, 0.28, 0.14)
        bl(0, 0.64, -0.15, 0.64, 0.34, 1.15, 0.45, body); bl(0, 0.82, 0.85, 0.4, 0.4, 0.5, 0.55, body); bl(0, 1.1, 0.56, 0.38, 0.26, 0.07, 0.7, glass)
        bl(0, 1.74, -0.2, 0.76, 0.1, 1.05, 0.5, amber * 0.5)
        for (px, pz) in [(0.62, -1.0), (-0.62, -1.0), (0.5, 0.55), (-0.5, 0.55)] as [(Float, Float)] { pl(px, 0.95, pz, px, 1.68, pz, 0.03, trim) }
        pl(0, 0.98, 0.2, 0, 1.4, 0.2, 0.09, pale); ball(0, 1.56, 0.2, 0.13, white)
        for s: Float in [-1, 1] { pl(s * 0.66, 0.66, 0.5, s * 0.66, 0.66, -1.0, 0.025, ac) }
        ball(0, 0.88, 1.3, 0.08, white); pl(-0.4, 0.8, -1.2, 0.4, 0.8, -1.2, 0.035, red)
    case "hatch":   // a small hatchback: a jelly-bean body under a dark glass bubble, light bars front and back, a neon line down each side
        for (x, z) in [(0.78, 1.1), (-0.78, 1.1), (0.78, -1.05), (-0.78, -1.05)] as [(Float, Float)] { wh(x, 0.29, z, 0.29, 0.18) }
        bl(0, 0.66, 0, 0.8, 0.34, 1.78, 0.42, body); bl(0, 1.12, -0.25, 0.68, 0.3, 0.98, 0.55, glass); bl(0, 1.38, -0.25, 0.5, 0.06, 0.7, 0.5, body)
        pl(-0.45, 0.78, 1.74, 0.45, 0.78, 1.74, 0.035, white); pl(-0.45, 0.8, -1.74, 0.45, 0.8, -1.74, 0.035, red)
        for s: Float in [-1, 1] { pl(s * 0.8, 0.6, 1.3, s * 0.8, 0.6, -1.3, 0.025, ac) }
    case "taxi":   // a kaali-peeli taxi: a black body under a marigold cabin, a lit roof sign that spells TAXI in dots
        for (x, z) in [(0.8, 1.35), (-0.8, 1.35), (0.8, -1.3), (-0.8, -1.3)] as [(Float, Float)] { wh(x, 0.3, z, 0.3, 0.18) }
        bl(0, 0.64, 0, 0.82, 0.34, 2.18, 0.4, trim); bl(0, 1.2, -0.1, 0.74, 0.34, 1.25, 0.5, amber * 0.55); bl(0, 1.22, -0.1, 0.755, 0.2, 1.02, 0.5, glass)
        bl(0, 1.64, -0.1, 0.24, 0.1, 0.12, 0.6, trim)
        pl(-0.5, 0.76, 2.16, 0.5, 0.76, 2.16, 0.035, white); pl(-0.5, 0.78, -2.16, 0.5, 0.78, -2.16, 0.035, red)
        for s: Float in [-1, 1] { pl(s * 0.83, 0.9, 1.7, s * 0.83, 0.9, -1.7, 0.03, amber); pl(s * 0.83, 0.52, 1.7, s * 0.83, 0.52, -1.7, 0.02, ac) }
        board("TAXI", 1, 0.44, 0.22, SCNVector3(0, 1.64, 0.025), false); board("TAXI", 1, 0.44, 0.22, SCNVector3(0, 1.64, -0.225), true)
    case "truck":   // a cyborg lorry: a soft cab with a visor and two round eyes, a crown of lights, a long soft load wrapped in truck-art stripes, the dot-matrix board on the tail
        for (x, z) in [(1.0, 2.7), (-1.0, 2.7), (1.0, -1.3), (-1.0, -1.3), (1.0, -2.7), (-1.0, -2.7)] as [(Float, Float)] { wh(x, 0.5, z, 0.5, 0.3) }
        for s: Float in [-1, 1] { pl(s * 0.8, 0.88, -3.7, s * 0.8, 0.88, 3.6, 0.1, trim) }
        bl(0, 1.85, 3.0, 1.1, 0.95, 1.05, 0.42, body); bl(0, 2.26, 3.98, 0.98, 0.3, 0.12, 0.5, glass)
        ball(0.72, 1.2, 4.02, 0.14, white); ball(-0.72, 1.2, 4.02, 0.14, white); pl(-0.4, 1.0, 4.08, 0.4, 1.0, 4.08, 0.04, ac)
        for k in 0..<7 { ball(-0.9 + 0.3 * Float(k), 2.86, 3.55, 0.09, neons[(k + variant) % 5]) }
        bl(0, 2.1, -1.25, 1.15, 1.0, 2.55, 0.26, body)
        for s: Float in [-1, 1] {
            pl(s * 1.17, 1.5, -3.5, s * 1.17, 1.5, 1.0, 0.04, ac); pl(s * 1.17, 1.85, -3.5, s * 1.17, 1.85, 1.0, 0.04, amber); pl(s * 1.17, 2.2, -3.5, s * 1.17, 2.2, 1.0, 0.04, neons[2])
            pl(s * 1.0, 3.06, -3.5, s * 1.0, 3.06, 1.0, 0.035, ac)
            ball(s * 0.95, 1.0, -3.74, 0.12, red)
        }
        pl(-0.2, 0.72, -3.78, 0.2, 0.72, -3.78, 0.06, amber)
        board(truckPrints[variant % truckPrints.count], 1, 1.7, 0.85, SCNVector3(0, 2.05, -3.83), true)
    case "bus":   // a long soft-cornered electric bus in the Rivian-van mould: a window band all round, a light bar across the nose, a dot-matrix route board front and back
        for (x, z) in [(1.1, 3.4), (-1.1, 3.4), (1.1, -2.8), (-1.1, -2.8)] as [(Float, Float)] { wh(x, 0.55, z, 0.55, 0.3) }
        bl(0, 1.9, 0, 1.22, 1.25, 5.15, 0.3, body); bl(0, 2.4, -0.1, 1.235, 0.46, 4.6, 0.4, glass); bl(0, 2.45, 5.05, 1.05, 0.5, 0.12, 0.5, glass)
        pl(-0.85, 1.2, 5.17, 0.85, 1.2, 5.17, 0.05, white); ball(1.0, 1.15, 5.1, 0.1, white); ball(-1.0, 1.15, 5.1, 0.1, white); pl(-0.9, 1.45, -5.17, 0.9, 1.45, -5.17, 0.05, red)
        for s: Float in [-1, 1] { pl(s * 1.23, 1.2, -4.8, s * 1.23, 1.2, 4.8, 0.04, ac); pl(s * 1.23, 1.7, -4.8, s * 1.23, 1.7, 4.8, 0.025, amber) }
        if variant % 2 == 0 { bl(0, 3.3, -1.5, 0.9, 0.2, 2.0, 0.4, body); pl(-0.7, 3.46, -3.3, -0.7, 3.46, 0.3, 0.025, ac); pl(0.7, 3.46, -3.3, 0.7, 3.46, 0.3, 0.025, ac) }
        board(busBoards[variant % busBoards.count], 2, 1.3, 0.65, SCNVector3(0, 2.5, 5.2), false)
        board(busBoards[variant % busBoards.count], 2, 1.3, 0.65, SCNVector3(0, 2.4, -5.2), true)
    default:   // a Tron tractor-trolley: ring wheels (big ones behind), a soft hood, a glowing canopy frame, a trolley edged in neon and piled with glowing sugarcane
        wh(1.05, 0.8, 1.7, 0.8, 0.5); wh(-1.05, 0.8, 1.7, 0.8, 0.5); wh(0.75, 0.4, 3.4, 0.4, 0.22); wh(-0.75, 0.4, 3.4, 0.4, 0.22); wh(1.0, 0.5, -2.6, 0.5, 0.3); wh(-1.0, 0.5, -2.6, 0.5, 0.3)
        bl(0, 1.12, 2.8, 0.46, 0.42, 1.0, 0.5, body); bl(0, 1.2, 1.35, 0.62, 0.42, 0.7, 0.5, body); bl(0, 0.86, 2.6, 0.2, 0.2, 1.4, 0.5, trim)
        pl(0, 1.55, 1.15, 0, 1.95, 1.2, 0.09, pale); ball(0, 2.12, 1.22, 0.13, white)
        for s: Float in [-1, 1] { pl(s * 0.55, 1.4, 0.95, s * 0.55, 2.55, 0.95, 0.035, ac); pl(s * 0.55, 1.4, 1.75, s * 0.55, 2.55, 1.75, 0.035, ac) }
        bl(0, 2.58, 1.35, 0.62, 0.05, 0.85, 0.5, body); pl(-0.6, 2.62, 0.5, 0.6, 2.62, 0.5, 0.025, ac)
        ball(0.3, 1.1, 3.82, 0.1, white); ball(-0.3, 1.1, 3.82, 0.1, white); pl(0.3, 1.5, 2.9, 0.3, 2.45, 2.9, 0.045, trim); ball(0.3, 2.5, 2.9, 0.06, ac)
        pl(0, 0.85, 0.5, 0, 0.85, -0.3, 0.05, trim)
        bl(0, 1.05, -1.8, 1.12, 0.22, 2.05, 0.3, body)
        for s: Float in [-1, 1] { pl(s * 1.1, 1.5, -3.8, s * 1.1, 1.5, 0.2, 0.035, ac); bl(s * 1.1, 1.28, -1.8, 0.05, 0.26, 2.05, 0.4, body); ball(s * 0.9, 1.1, -3.85, 0.09, red) }
        pl(-1.1, 1.5, -3.8, 1.1, 1.5, -3.8, 0.035, ac); pl(-1.1, 1.5, 0.2, 1.1, 1.5, 0.2, 0.035, ac)
        for k in 0..<7 { let x = -0.9 + 0.3 * Float(k); pl(x, 2.0 + 0.12 * Float(k % 2), -3.5, x, 2.0 + 0.12 * Float(k % 2), 0.0, 0.075, neons[3]) }
    }
    let node = SCNNode(geometry: propGeo(b))
    for e in extra { node.addChildNode(e) }
    // indicator lamps, one node per side (a lamp at the front corner and one at the rear), hidden until the driver signals: (x, y, z) of the front lamp, of the rear lamp, lamp size
    let L: (xf: Float, yf: Float, zf: Float, xr: Float, yr: Float, zr: Float, w: Float) = {
        switch vKinds[kind].name {
        case "bike": return (0.34, 1.12, 0.64, 0.12, 0.88, -1.04, 0.1)
        case "auto": return (0.5, 0.86, 1.2, 0.55, 0.8, -1.2, 0.14)
        case "hatch": return (0.7, 0.78, 1.72, 0.7, 0.8, -1.72, 0.16)
        case "taxi": return (0.72, 0.76, 2.16, 0.72, 0.78, -2.16, 0.16)
        case "truck": return (0.95, 1.2, 4.0, 0.95, 1.4, -3.78, 0.22)
        case "bus": return (1.0, 1.3, 5.15, 1.0, 1.45, -5.17, 0.22)
        default: return (0.5, 1.1, 3.85, 1.0, 1.4, -3.88, 0.2) } }()
    for (name, sx) in [("indL", Float(1)), ("indR", Float(-1))] {   // the car's +x is its left
        let k = Buf(), amber: SIMD3<Float> = [1, 0.62, 0]
        k.ball([sx * L.xf, L.yf, L.zf], L.w * 0.5, amber); k.ball([sx * L.xr, L.yr, L.zr], L.w * 0.5, amber)
        let n = SCNNode(geometry: propGeo(k)); n.name = name; n.isHidden = true; node.addChildNode(n)
    }
    return node
}
let vehicleProtos: [[SCNNode]] = vKinds.indices.map { k in   // every kind in every accent colour (and its variants: a bike's pillion, a lorry's print, a bus's route and roof pod)
    let nv = vKinds[k].name == "bike" ? 2 : vKinds[k].name == "bus" ? busBoards.count : vKinds[k].name == "truck" ? truckPrints.count : 1
    return neons.flatMap { ac in (0..<nv).map { makeVehicle(k, ac, $0) } }
}

// MARK: - Things beside the road: people in a crowd, twigs, glow, cows and dogs
extension Buf {
    // a standing glowing stick figure made of round tubes (a bright body, a white head), feet at f, facing yaw (0 = +z); with `phone` one arm is raised holding a lit phone
    func person(_ f: SIMD3<Float>, _ yaw: Float, _ col: SIMD3<Float>, phone: Bool = false) {
        rot = simd_float3x3(simd_quatf(angle: yaw, axis: [0, 1, 0])); org = f; xf = true
        pill([-0.09, 0.07, 0], [-0.09, 0.86, 0], 0.06, col * 0.85); pill([0.09, 0.07, 0], [0.09, 0.86, 0], 0.06, col * 0.85)
        pill([0, 0.92, 0], [0, 1.48, 0], 0.1, col); ball([0, 1.74, 0], 0.15, [1, 1, 1])
        pill([0.2, 1.46, 0], [0.22, 0.88, 0], 0.045, col)
        if phone { pill([-0.2, 1.46, 0], [-0.26, 1.5, 0.45], 0.045, col); ball([-0.26, 1.55, 0.5], 0.06, [0.5, 1, 1]) } else { pill([-0.2, 1.46, 0], [-0.22, 0.88, 0], 0.045, col) }
        xf = false
    }
    // a bundle of leafy twigs: what a driver lays behind a broken-down lorry to warn the others
    func twigs(_ f: SIMD3<Float>, _ seed: Int) {
        for k in 0..<9 {
            let a = hash(seed * 7 + k) * 2 * Float.pi, r = 0.15 + 0.35 * hash(seed * 11 + k), base = f + [cos(a) * 0.12, 0, sin(a) * 0.12]
            let tip = base + [cos(a) * r, 0.5 + 0.55 * hash(seed * 13 + k), sin(a) * r]
            ribbon(base, tip, 0.05, [0.25, 0.14, 0.05]); box(tip, [0.3, 0.2, 0.3], [0.25, 0.85, 0.2])
        }
    }
    // glass, plastic and metal strewn over the road
    func debris(_ f: SIMD3<Float>, _ spread: Float, _ n: Int, _ seed: Int, _ cols: [SIMD3<Float>]) {
        for k in 0..<n {
            let a = hash(seed * 5 + k) * 2 * Float.pi, r = spread * hash(seed * 3 + k).squareRoot(), sz = 0.08 + 0.22 * hash(seed * 17 + k)
            rot = simd_float3x3(simd_quatf(angle: hash(seed * 19 + k) * 6, axis: [0, 1, 0])); org = f + [cos(a) * r, 0.03, sin(a) * r]; xf = true
            box([0, 0, 0], [sz, 0.05, sz * (0.4 + hash(seed * 23 + k))], cols[k % cols.count]); xf = false
        }
    }
}

func glowMat(_ r: CGFloat, _ g: CGFloat, _ b: CGFloat, _ a: CGFloat) -> SCNMaterial {   // a soft additive pool of light on the road
    let m = mat(nil)
    m.diffuse.contents = NSImage(size: NSSize(width: 128, height: 128), flipped: false) { _ in
        NSGradient(colors: [NSColor(red: r, green: g, blue: b, alpha: a), NSColor(red: r, green: g, blue: b, alpha: a * 0.35), .clear], atLocations: [0, 0.5, 1], colorSpace: .sRGB)!
            .draw(fromCenter: NSPoint(x: 64, y: 64), radius: 0, toCenter: NSPoint(x: 64, y: 64), radius: 64, options: [])
        return true }
    m.blendMode = .add; m.writesToDepthBuffer = false
    return m
}
let amberGlowMat = glowMat(1, 0.55, 0.05, 0.5)

// A cow or a dog, as a glowing stick animal: round tubes with a head, a tail and four legs on pivots, so it can walk, nod and swish. Local +z is forward, +x the animal's left, origin on the ground under its middle.
struct Animal { let node, rig, head, tail: SCNNode; let legs: [SCNNode] }
func animalGeo(_ b: Buf) -> SCNGeometry { lifeGeo(b) }
func makeCow(_ variant: Int) -> Animal {
    let hues: [SIMD3<Float>] = [[0.55, 0.95, 1], [1, 0.55, 0.12], [1, 0.35, 0.85], [0.7, 1, 0.55]]
    let c = hues[variant % 4], marigold: SIMD3<Float> = [1, 0.72, 0.02]
    let root = SCNNode(), rig = SCNNode(); root.addChildNode(rig)
    let body = Buf()
    body.pill([0, 1.02, -0.5], [0, 1.02, 0.42], 0.33, c)                                      // the barrel
    body.blob([0, 1.4, 0.28], [0.18, 0.16, 0.24], 0.8, 0.8, c, 6, 12)                          // the zebu's hump
    body.pill([0, 1.12, 0.62], [0, 1.45, 0.92], 0.12, c)                                      // the neck
    body.torus([0, 1.3, 0.74], [0, 0.6, 0.5], 0.2, 0.035, marigold)                           // a marigold garland
    rig.addChildNode(SCNNode(geometry: lifeGeo(body)))
    let head = SCNNode(); head.position = SCNVector3(0, 1.45, 0.92); rig.addChildNode(head)
    let hb = Buf()
    hb.pill([0, 0, 0.02], [0, -0.1, 0.3], 0.1, c)
    for s: Float in [-1, 1] { hb.pill([s * 0.1, 0.08, 0.02], [s * 0.3, 0.16, 0.0], 0.025, marigold); hb.pill([s * 0.09, 0.04, -0.02], [s * 0.2, 0.0, -0.06], 0.03, c) }   // horns and ears
    head.addChildNode(SCNNode(geometry: lifeGeo(hb)))
    let tail = SCNNode(); tail.position = SCNVector3(0, 1.2, -0.78); rig.addChildNode(tail)
    let tb = Buf(); tb.pill([0, 0, 0], [0, -0.62, 0], 0.03, c * 0.9); tb.ball([0, -0.7, 0], 0.07, marigold)
    tail.addChildNode(SCNNode(geometry: lifeGeo(tb)))
    var legs: [SCNNode] = []
    for (x, z) in [(0.2, 0.34), (-0.2, 0.34), (0.2, -0.4), (-0.2, -0.4)] as [(Float, Float)] {
        let l = SCNNode(); l.position = SCNVector3(CGFloat(x), 0.78, CGFloat(z)); rig.addChildNode(l)
        let lb = Buf(); lb.pill([0, 0, 0], [0, -0.7, 0], 0.055, c * 0.9)
        l.addChildNode(SCNNode(geometry: lifeGeo(lb))); legs.append(l)
    }
    return Animal(node: root, rig: rig, head: head, tail: tail, legs: legs)
}
// An elephant, the hazard every ghat road of the south warns you about: a dark bulk with a rim of light (the vehicles' look), glowing tusks and ear edges,
// rings down the trunk and, on every other one, the golden brow piece (nettipattam) of a Kerala festival elephant. Local +z is forward, origin on the ground.
struct Jumbo { let a: Animal; let trunk, earL, earR: SCNNode }
func makeElephant(_ variant: Int) -> Jumbo {
    let hues: [SIMD3<Float>] = [[0.35, 0.8, 1], [0.8, 0.5, 1], [1, 0.55, 0.3]]
    let c = hues[variant % 3], dark = c * 0.035, gold: SIMD3<Float> = [1, 0.72, 0.02], ivory: SIMD3<Float> = [1, 0.95, 0.8]
    let root = SCNNode(), rig = SCNNode(); root.addChildNode(rig)
    let body = Buf()
    body.blob([0, 1.95, -0.1], [0.82, 0.78, 1.45], 1, 1, dark, 8, 16)                 // the barrel
    body.blob([0, 2.5, -0.25], [0.5, 0.32, 1.0], 1, 1, dark, 6, 12)                   // the ridge of the back
    body.torus([0, 1.95, 0.55], [0, 0.15, 1], 0.8, 0.02, c * 0.8, 20, 5)              // a line of light round the shoulders
    rig.addChildNode(SCNNode(geometry: lifeGeo(body)))
    let head = SCNNode(); head.position = SCNVector3(0, 2.25, 1.3); rig.addChildNode(head)
    let hb = Buf()
    hb.blob([0, 0.1, 0.35], [0.52, 0.6, 0.55], 1, 1, dark, 8, 14)
    for s: Float in [-1, 1] { hb.pill([s * 0.26, -0.3, 0.72], [s * 0.36, -0.62, 1.22], 0.06, ivory); hb.ball([s * 0.3, 0.22, 0.78], 0.04, [1, 1, 1]) }   // tusks, eyes
    if variant % 2 == 1 {
        hb.blob([0, 0.2, 0.9], [0.24, 0.42, 0.04], 0.5, 0.5, gold, 6, 10)
        for k in 0..<5 { hb.ball([Float(k - 2) * 0.1, -0.24, 0.92], 0.035, gold) }
    }
    head.addChildNode(SCNNode(geometry: lifeGeo(hb)))
    func flap(_ s: Float) -> SCNNode {   // an ear: a flat disc edged in light, hinged where it meets the head
        let e = SCNNode(); e.position = SCNVector3(CGFloat(s * 0.48), 0.2, 0.25)
        let eb = Buf(); eb.blob([s * 0.32, -0.05, 0], [0.34, 0.45, 0.05], 1, 1, dark, 6, 12); eb.torus([s * 0.32, -0.05, 0], [0, 0, 1], 0.4, 0.025, c)
        e.addChildNode(SCNNode(geometry: lifeGeo(eb))); head.addChildNode(e); return e
    }
    let earL = flap(1), earR = flap(-1)
    let trunk = SCNNode(); trunk.position = SCNVector3(0, -0.2, 0.8); head.addChildNode(trunk)
    let tb = Buf()
    var p = SIMD3<Float>(0, 0, 0)
    for k in 0..<5 { let r = 0.17 - 0.025 * Float(k), q = p + SIMD3<Float>(0, -0.34, 0.1 - 0.06 * Float(k)); tb.pill(p, q, r, dark); tb.torus(q, [0, 1, 0.2], r, 0.015, c * 0.8, 12, 5); p = q }
    trunk.addChildNode(SCNNode(geometry: lifeGeo(tb)))
    let tail = SCNNode(); tail.position = SCNVector3(0, 2.2, -1.5); rig.addChildNode(tail)
    let tlb = Buf(); tlb.pill([0, 0, 0], [0, -0.95, -0.05], 0.035, c * 0.8); tlb.ball([0, -1.02, -0.05], 0.07, c)
    tail.addChildNode(SCNNode(geometry: lifeGeo(tlb)))
    var legs: [SCNNode] = []
    for (x, z) in [(0.48, 0.85), (-0.48, 0.85), (0.48, -1.0), (-0.48, -1.0)] as [(Float, Float)] {
        let l = SCNNode(); l.position = SCNVector3(CGFloat(x), 1.45, CGFloat(z)); rig.addChildNode(l)
        let lb = Buf(); lb.pill([0, 0, 0], [0, -1.22, 0], 0.23, dark); lb.torus([0, -1.3, 0], [0, 1, 0], 0.24, 0.02, c * 0.8, 14, 5)
        l.addChildNode(SCNNode(geometry: lifeGeo(lb))); legs.append(l)
    }
    return Jumbo(a: Animal(node: root, rig: rig, head: head, tail: tail, legs: legs), trunk: trunk, earL: earL, earR: earR)
}
func makeDog(_ variant: Int) -> Animal {
    let hues: [SIMD3<Float>] = [[1, 0.72, 0.02], [1, 0.35, 0.85], [0.55, 0.95, 1]]
    let c = hues[variant % 3]
    let root = SCNNode(), rig = SCNNode(); root.addChildNode(rig)
    let body = Buf(); body.pill([0, 0.45, -0.2], [0, 0.46, 0.2], 0.13, c)
    rig.addChildNode(SCNNode(geometry: lifeGeo(body)))
    let head = SCNNode(); head.position = SCNVector3(0, 0.58, 0.34); rig.addChildNode(head)
    let hb = Buf(); hb.ball([0, 0, 0.06], 0.1, c); hb.pill([0, -0.03, 0.12], [0, -0.04, 0.24], 0.05, c)
    for s: Float in [-1, 1] { hb.pill([s * 0.06, 0.07, 0.03], [s * 0.1, 0.17, 0.0], 0.025, c) }
    head.addChildNode(SCNNode(geometry: lifeGeo(hb)))
    let tail = SCNNode(); tail.position = SCNVector3(0, 0.5, -0.34); rig.addChildNode(tail)
    let tb = Buf(); tb.pill([0, 0, 0], [0, 0.22, -0.1], 0.025, c); tail.addChildNode(SCNNode(geometry: lifeGeo(tb)))
    var legs: [SCNNode] = []
    for (x, z) in [(0.08, 0.18), (-0.08, 0.18), (0.08, -0.18), (-0.08, -0.18)] as [(Float, Float)] {
        let l = SCNNode(); l.position = SCNVector3(CGFloat(x), 0.36, CGFloat(z)); rig.addChildNode(l)
        let lb = Buf(); lb.pill([0, 0, 0], [0, -0.32, 0], 0.03, c * 0.9)
        l.addChildNode(SCNNode(geometry: lifeGeo(lb))); legs.append(l)
    }
    return Animal(node: root, rig: rig, head: head, tail: tail, legs: legs)
}
// lie down (legs tucked away, body low) or stand up
func lieDown(_ a: Animal, _ down: Bool, _ low: CGFloat) { a.legs.forEach { $0.isHidden = down }; a.rig.position.y = down ? -low : 0 }
// the walking gait: diagonal legs swing together
func gait(_ a: Animal, _ phase: Float, _ amount: Float) {
    let sw = CGFloat(sin(phase) * amount)
    a.legs[0].eulerAngles.x = sw; a.legs[3].eulerAngles.x = sw; a.legs[1].eulerAngles.x = -sw; a.legs[2].eulerAngles.x = -sw
}

// One scene beside the road: its nodes, and what moves in it.
final class SceneGroup { let root = SCNNode(); var anim: ((Float, Float) -> Void)? }

// MARK: - Game
final class Game: NSObject, SCNSceneRendererDelegate {
    let scene = SCNScene(), carNode = SCNNode(), cam = SCNNode(), snd = Sound()
    var world = World()
    var traffic: [Vehicle] = [], spawnT: Float = 1, clock: Float = 0
    var lastHonk: Float = -9
    var aiCrashes = 0   // two vehicles that ran into each other, for the tests
    var apO: Float = -2, apS: Float = -2, apT: Float = 0, apStuck: Float = 0   // the autopilot's lane, where it is steering for, and how long it must hold the lane
    var scenes: [Int: SceneGroup] = [:], sceneTick = 0   // crashes, fights, cows and dogs near the car, by the row they stand at
    let sceneRoot = SCNNode()
    let trafficRoot = SCNNode(), floorNode = SCNNode(), walkerRoot = SCNNode()
    var domeMat = SCNMaterial(), squashNode = SCNNode(), flashRequested = false, flashStart = -100.0, hornAsked = false
    let hoodMat = mat(NSColor(red: 0, green: 0.9, blue: 1, alpha: 1))   // the hood rails' colour: blue, and red when the bend within 70 m is too fast for you
    var walkers: [Int: Walker] = [:]
    var chunks: [Int: SCNNode] = [:]
    var hint = 6, last: TimeInterval = 0
    var x: Float, z: Float, th: Float, v: Float = 0, y: Float = 0, slope: Float = 0, pitch: Float = 0
    var thr: Float = 0, brk: Float = 0, str: Float = 0, frames = 0
    let sky = SCNNode(), moon = makeMoon(), dust = Dust()
    var vizCaps = [Float](repeating: 0, count: 16), vizAlpha: Float = 0
    var rips = [SIMD4<Float>](repeating: [0, 0, 99, 0], count: 6), ripNext = 0, ebPrev: Float = 0   // the six latest rings on the sea
    var vzHead: Float = 0, vzMaxRows: Float = 0   // the drone show's heading and its height in radians, kept between frames
    var aurLv = SIMD3<Float>(0, 0, 0), aurAmt: Float = 0   // the northern lights: the smoothed low / mid / high music levels, and how strongly they show
    var beatFx: Float = 0   // how hard the music is hitting (0...1): everything that lives on the road glitches with it
    var moonAz: Float = 0
    var air: Float = 0, vy: Float = 0, grip: Float = 1, slip: Float = 1, shake: Float = 0, glitchFx: Float = 0
    var hit = Set<Int>()   // hazard rows already struck
    var peakAir: Float = 0, offRoad = false, rumbleT: Float = 0
    var needsReset = false
    var regen = prefs.i(.regen), regenDelta = 0, lid: Float = 0, hingeFov: Float = 70, paused = false   // paused: the settings page is open
    var bike = false, lean: Float = 0, bodyNodes: [SCNNode] = [], shakeXY = SIMD2<Float>(0, 0)   // car or bike; how far the bike leans (+ = left); the old 3D car body; the cockpit layer's shake
    let hudLock = NSLock(); var hudNavStore: (arr: String, dist: Float, street: String)? = nil, hudDangerStore: Float = 0   // written by the render thread, read by the HUD

    override init() {
        world.ensure(80)
        let p = world.path[6]
        th = p.th; x = p.x + cos(th) * 2; z = p.z - sin(th) * 2; y = p.y
        // Tron night: black sky melting into a magenta horizon glow; fog is the same colour so the world fades into it
        // the sky shader writes linear (1.0, 0.22, 0.55); SceneKit linearises NSColors, so the matching fog colour is that value sRGB-encoded.
        // Same colour either way: distance melts seamlessly into the horizon glow, no seam, no 'layers'.
        let haze: SIMD3<Float> = [1.0, 0.508, 0.767]
        scene.fogColor = ns(haze); scene.fogStartDistance = 100; scene.fogEndDistance = 2200
        scene.background.contents = NSColor.black

        // first-person camera sitting on the hood, looking slightly down the bonnet
        cam.camera = SCNCamera(); cam.camera!.zNear = 0.1; cam.camera!.zFar = 2500
        cam.camera!.wantsHDR = !nohdr; cam.camera!.wantsExposureAdaptation = false; cam.camera!.bloomIntensity = 1.3; cam.camera!.bloomThreshold = 0.45; cam.camera!.bloomBlurRadius = 12
        cam.camera!.vignettingIntensity = 0.6; cam.camera!.vignettingPower = 1.2; cam.camera!.grainIntensity = 0.06; cam.camera!.grainScale = 1.5   // CRT / VHS softness
        cam.camera!.saturation = 1.15
        cam.position = SCNVector3(0, 1.45, -0.3); cam.eulerAngles = SCNVector3(-0.04, CGFloat.pi, 0)
        carNode.addChildNode(cam)

        func box(_ w: CGFloat, _ h: CGFloat, _ l: CGFloat, _ c: NSColor, _ at: SIMD3<Float>) -> SCNNode {
            let n = SCNNode(geometry: SCNBox(width: w, height: h, length: l, chamferRadius: 0)); n.geometry!.materials = [mat(c)]
            n.position = vec(at); return n
        }
        let cyan = NSColor(red: 0, green: 0.9, blue: 1, alpha: 1), orange = NSColor(red: 1, green: 0.45, blue: 0.05, alpha: 1)
        carNode.addChildNode(box(1.9, 0.6, 4.2, NSColor(red: 0.02, green: 0.02, blue: 0.04, alpha: 1), [0, 0.65, 0]))   // the brick
        for sx: Float in [-1, 1] { let r = box(0.06, 0.04, 4.2, cyan, [sx * 0.94, 0.96, 0]); r.geometry!.materials = [hoodMat]; carNode.addChildNode(r) }   // hood rails: the cabin's speed gauge
        carNode.addChildNode(box(1.9, 0.04, 0.06, orange, [0, 0.96, 2.09]))                                           // nose
        let camNode = cam; bodyNodes = carNode.childNodes.filter { $0 !== camNode }; for n in bodyNodes { n.isHidden = true }   // the cockpit (car) or the helmet (bike) is drawn over the view instead (HUDLayout.swift)
        scene.rootNode.addChildNode(carNode)
        scene.rootNode.addChildNode(dust.node)   // the motes are born in a box ahead of the car and then stay where they are in the world
        let dome = makeSkyDome(); domeMat = dome.material
        sky.addChildNode(dome.node); sky.addChildNode(makeStars()); sky.addChildNode(moon); scene.rootNode.addChildNode(sky)
        squashNode = moon.childNode(withName: "squash", recursively: false) ?? SCNNode()
        moonAz = th + 0.12
        scene.rootNode.addChildNode(trafficRoot); scene.rootNode.addChildNode(walkerRoot); scene.rootNode.addChildNode(sceneRoot)
        // the valley floor: an endless Tron grid far below the cliffs, so the world never visibly ends
        let tile = NSImage(size: NSSize(width: 256, height: 256), flipped: false) { r in
            NSColor(red: 0.02, green: 0.01, blue: 0.06, alpha: 1).setFill(); NSBezierPath(rect: r).fill()
            NSColor(red: 0.1, green: 0.55, blue: 1, alpha: 1).setFill()
            NSBezierPath(rect: NSRect(x: 0, y: 0, width: 256, height: 3)).fill(); NSBezierPath(rect: NSRect(x: 0, y: 0, width: 3, height: 256)).fill()
            return true }
        let fm = mat(nil)
        fm.diffuse.contents = tile; fm.diffuse.wrapS = .repeat; fm.diffuse.wrapT = .repeat; fm.diffuse.mipFilter = .linear; fm.diffuse.maxAnisotropy = 16
        fm.diffuse.contentsTransform = SCNMatrix4MakeScale(100, 100, 1)   // 100 tiles over 8000 m = one grid cell per 80 m
        let fp = SCNPlane(width: 8000, height: 8000); fp.materials = [fm]
        floorNode.geometry = fp; floorNode.eulerAngles.x = -.pi / 2; floorNode.position.y = CGFloat(floorY)
        scene.rootNode.addChildNode(floorNode)
    }

    func setBike(_ b: Bool) { if b != bike { bike = b; lean = 0; if frames > 0 { say(b ? "BIKE" : "CAR", for: 1.4) } } }
    // the next bend worth an arrow on the HUD: tighter than ~70 m radius, within 400 m (a hairpin brings its number)
    func nextBend() -> (arr: String, dist: Float, street: String)? {
        world.ensure(hint + 205)
        for j in hint + 1..<hint + 200 {
            let k = wrap(world.path[j + 1].th - world.path[j].th) / world.step
            guard abs(k) > 1 / 70 else { continue }
            let hp = world.hairpins.first { abs($0.row - j) < 25 }
            let street = hp.map { ghat.bends > 0 ? "HAIRPIN \($0.no % ghat.bends + 1)/\(ghat.bends)" : "HAIRPIN \($0.no + 1)" } ?? ghat.name
            return (k > 0 ? "L" : "R", Float(j - hint) * world.step, street)
        }
        return nil
    }
    func hudState() -> HudLayout.State {
        hudLock.lock(); let nb = hudNavStore, dg = hudDangerStore; hudLock.unlock()
        let banner = toast.hasPrefix("REGEN") ? "REGEN \(regen)" : (toast.count <= 9 ? toast : "")
        let song = NowPlaying.shared.title   // the bike's top bar shows it (or the ghat's name when nothing plays); the car HUD puts it up when a new one starts
        return HudLayout.State(bike: bike, song: song, kmh: Int(v * 3.6), nav: nb, regen: regen, regenOn: input.regenKW > 2, danger: dg, steer: str, title: song.isEmpty ? ghat.name : song, banner: banner, bannerUntil: toastUntil * 1000)
    }

    // A brand-new random road, back at the start line: stopped, grip restored, hazards and traffic regenerated.
    func reset() {
        worldSeed = Int.random(in: 1...999_999); road = RoadShape()
        for n in chunks.values { n.removeFromParentNode() }
        chunks = [:]
        clearScenes()
        for c in traffic { c.node.removeFromParentNode() }
        traffic = []
        for w in walkers.values { w.node.removeFromParentNode() }
        walkers = [:]
        world = World(); world.ensure(80)
        let p = world.path[6]
        th = p.th; x = p.x + cos(th) * 2; z = p.z - sin(th) * 2; y = p.y; hint = 6
        v = 0; thr = 0; brk = 0; str = 0; air = 0; vy = 0; grip = 1; shake = 0; glitchFx = 0; slope = 0; pitch = 0; peakAir = 0
        hit = []; moonAz = th + 0.12; apO = -2; apS = -2; apT = 0; spawnT = 1
        say("\(ghat.name)   ·   \(ghat.native)   ·   \(ghat.state)", for: 5)
        if debug { print("RESET new road #\(worldSeed)"); fflush(stdout) }
    }

    // snap a vehicle's node onto the road at its distance s
    func place(_ c: inout Vehicle) {
        let idx = max(c.s, 0) / world.step, i = Int(idx), f = idx - Float(i)
        world.ensure(i + 2)
        let a = world.path[i], b = world.path[i + 1]
        let px = a.x + (b.x - a.x) * f - cos(a.th) * c.o, pz = a.z + (b.z - a.z) * f + sin(a.th) * c.o
        c.node.position = vec([px, a.y + (b.y - a.y) * f + 0.02, pz])
        let pitch = atan((b.y - a.y) / world.step)
        c.node.eulerAngles = SCNVector3(CGFloat(-pitch * c.dir), CGFloat(a.th + (c.dir > 0 ? 0 : Float.pi)), 0)
    }

    // where a point `o` metres to the right of the road's centre line, `s` metres along it, is in the world
    func roadPoint(_ s: Float, _ o: Float) -> SIMD3<Float> {
        let idx = max(s, 0) / world.step, i = Int(idx), f = idx - Float(i)
        world.ensure(i + 2)
        let a = world.path[i], b = world.path[i + 1]
        return [a.x + (b.x - a.x) * f - cos(a.th) * o, a.y + (b.y - a.y) * f, a.z + (b.z - a.z) * f + sin(a.th) * o]
    }

    // how a driver signals: 0 honest, 1 the wrong side, 2 not at all, 3 one side stuck on, 4 hazards (weights by how common each is)
    func habit(_ kd: VKind, _ manners: Int) -> Int {
        var w: [Float] = kd.name == "bike" ? [10, 10, 70, 10, 0] : kd.name == "auto" ? [15, 25, 50, 10, 0] : kd.len > 7 ? [25, 20, 25, 20, 10] : [40, 25, 25, 10, 0]
        if manners == 0 { w = [100, 0, 0, 0, 0] } else if manners == 2 { w = [10, 40, 15, 25, 10] }
        var u = Float.random(in: 0..<w.reduce(0, +))
        for (i, x) in w.enumerated() { if u < x { return i }; u -= x }
        return 2
    }

    func spawnTraffic(_ ps: Float, _ manners: Int) {
        spawnT = 0.7 + 1.6 * Float.random(in: 0...1)
        var oncoming = Bool.random(), wrongWay = false
        let s = ps + 380 + 220 * Float.random(in: 0...1)
        // now and then a rider comes the wrong way along the left edge, but only down an empty left lane
        if manners > 0 && !oncoming && Float.random(in: 0...1) < (manners == 2 ? 0.16 : 0.08) && !traffic.contains(where: { $0.wrongWay }) { oncoming = true; wrongWay = true }
        let lane: Float = wrongWay ? -3.8 : oncoming ? 2.0 : -2.0
        if traffic.contains(where: { abs($0.s - s) < 45 && ($0.o > 0) == (lane > 0) && !$0.wrongWay }) || traffic.contains(where: { $0.role > 0 && abs($0.s - s) < 70 }) { return }
        if traffic.contains(where: { $0.ovt != 0 && abs($0.s - s) < 250 }) { return }   // nobody appears ahead of a vehicle that is out overtaking
        var pick = Int.random(in: 0..<100), k = 0   // what turns up, by how common it is on an Indian road
        while pick >= vKinds[k].weight { pick -= vKinds[k].weight; k += 1 }
        if wrongWay { k = Float.random(in: 0...1) < 0.8 ? 0 : 1 }   // a bike, or sometimes an auto
        let kd = vKinds[k], node = vehicleProtos[k].randomElement()!.clone()
        trafficRoot.addChildNode(node)
        let sp = wrongWay ? Float.random(in: 8...12) : kd.speed.lowerBound + (kd.speed.upperBound - kd.speed.lowerBound) * Float.random(in: 0...1) + (oncoming ? 4 : 0)
        let o0 = lane + (wrongWay ? 0 : kd.name == "bike" ? Float.random(in: -0.9...0.9) : Float.random(in: -0.25...0.25))   // bikes ride anywhere in their lane
        var car = Vehicle(s: s, o: o0, dir: oncoming ? -1 : 1, v: sp, free: sp, node: node, kind: k, o0: o0, ph: Float.random(in: 0...6.3))
        car.ob = o0; car.home = lane; car.wrongWay = wrongWay
        car.sig = wrongWay ? 2 : habit(kd, manners); car.sigSide = Bool.random() ? 1 : -1
        car.indL = node.childNode(withName: "indL", recursively: false); car.indR = node.childNode(withName: "indR", recursively: false)
        place(&car); traffic.append(car)
    }

    // The road 50 m ahead of a vehicle: -1 if it bends to the vehicle's left (a hairpin is signalled), +1 to its right, 0 if it is straight enough.
    func turnSide(_ c: Vehicle) -> Int {
        let r = Int(max(c.s, 0) / world.step), r2 = max(0, r + 25 * Int(c.dir)); world.ensure(max(r, r2) + 2)
        let d = wrap(world.path[r2].th - world.path[r].th)
        return d > 0.35 ? -1 : d < -0.35 ? 1 : 0
    }

    // The indicators: blink the side its driver shows (his habit decides: the side he is really turning to, the other one, none, one stuck on, or both).
    func signal(_ c: inout Vehicle, _ dt: Float) {
        guard let l = c.indL, let r = c.indR else { return }
        var want = 0
        if c.sigHold > 0 { c.sigHold -= dt; want = c.sigWant } else if c.role == 0 { want = turnSide(c) }
        let shown = c.sig == 0 ? want : c.sig == 1 ? -want : c.sig == 2 ? 0 : c.sig == 3 ? c.sigSide : 2   // -1 left, +1 right, 2 both
        let on = (clock * 1.7 + c.ph).truncatingRemainder(dividingBy: 1) < 0.5
        let hl = !(on && (shown == -1 || shown == 2)), hr = !(on && (shown == 1 || shown == 2))
        if l.isHidden != hl { l.isHidden = hl }
        if r.isHidden != hr { r.isHidden = hr }
    }

    // Would pulling out into the other lane be safe? Nothing coming at us that would arrive before we are back, nothing standing in the way, nobody else already pulling out.
    func canPass(_ c: Vehicle, _ i: Int, _ obs: [Obs], _ a: (gap: Float, e: Obs), _ bold: Float) -> Bool {
        let target = -c.home, over = c.free * 1.3
        let travel = max(a.gap, 0) + a.e.len + c.len + 12
        let t = travel / max((c.v + over) / 2 - a.e.v, 2.5) + 3   // seconds to get well past the leader: speeding up from where it is, its signalling lead, and the way back
        for (j, e) in obs.enumerated() where j != i && e.alive && abs(e.o - target) < (e.wid + c.wid) / 2 + 0.6 {
            let rel = (e.s - c.s) * c.dir, margin = (e.len + c.len) / 2 + 6
            if e.dir != 0 && e.dir == -c.dir { if rel > -margin && rel < ((over + e.v) * t + 25) * bold { return false } }   // coming at us: would we be back before it arrives?
            else if e.dir == 0 { if rel > -margin && rel < travel + 20 { return false } }                                  // a wreck, a cow: somewhere along the stretch we need
            else if abs(rel) < margin + 24 { return false }                                                                 // someone else already out beside or ahead of us
        }
        return true
    }
    // Is something coming at it in the lane it is in or moving into, close enough that it must decide now?
    func headOnSoon(_ c: Vehicle, _ i: Int, _ obs: [Obs]) -> Bool {
        for (j, e) in obs.enumerated() where j != i && e.alive && e.dir != 0 && e.dir == -c.dir && abs(e.o - c.o0) < (e.wid + c.wid) / 2 + 0.8 {
            let rel = (e.s - c.s) * c.dir
            if rel > 0 && rel < (c.v + e.v) * 1.6 + 18 { return true }
        }
        return false
    }
    // Can it drop back into its own lane behind what it was passing? Only if all of that is still well ahead, nothing beside it.
    func canTuck(_ c: Vehicle, _ i: Int, _ obs: [Obs]) -> Bool {
        var ahead = false
        for (j, e) in obs.enumerated() where j != i && e.alive && abs(e.o - c.home) < (e.wid + c.wid) / 2 + 0.3 {
            let rel = (e.s - c.s) * c.dir, half = (e.len + c.len) / 2
            if rel > -(half + 3.5) && rel < half + 7 { return false }   // beside it or too close ahead
            if rel > 0 { ahead = true }
        }
        return ahead
    }
    // Is the way back into its own lane free, i.e. has it passed everything that was in it?
    func homeFree(_ c: Vehicle, _ i: Int, _ obs: [Obs]) -> Bool {
        for (j, e) in obs.enumerated() where j != i && e.alive && abs(e.o - c.home) < (e.wid + c.wid) / 2 + 0.3 {
            let rel = (e.s - c.s) * c.dir, half = (e.len + c.len) / 2
            if rel > -(half + 3.5) && rel < half + 5 + c.v * 0.35 { return false }
        }
        return true
    }

    // A horn from this vehicle, as loud as it would be from where you sit: a bike pips, a car pom-poms, a lorry blasts.
    func honk(_ c: Vehicle, _ pS: Float) {
        guard prefs.on(.horns), clock - lastHonk > 0.3, abs(c.s - pS) < 170 else { return }
        lastHonk = clock
        let kd = vKinds[c.kind], k = kd.len > 7 ? 2 : (kd.name == "bike" || kd.name == "auto") ? 0 : 1
        snd.hornKind = k; snd.hornF = [620, 410, 175][k] * (0.95 + 0.1 * Float.random(in: 0...1))
        snd.hornG = (k == 2 ? 0.2 : 0.14) / (1 + abs(c.s - pS) / 16)
        snd.hornEnd = ProcessInfo.processInfo.systemUptime + [0.45, 0.4, 0.95][k]; snd.hornTrig &+= 1
    }

    // One driver's decision: how fast, which lane. Indian traffic queues behind slow things, but pulls out into the other lane when it looks clear, and leaves when it is not.
    func think(_ c: inout Vehicle, _ i: Int, _ obs: [Obs], _ dt: Float, _ pS: Float, _ manners: Int) {
        let kd = vKinds[c.kind], bike = kd.name == "bike"
        var limit = c.free * (c.ovt == 1 ? 1.3 : 1)
        c.yieldT = max(0, c.yieldT - dt)
        var ahead: (gap: Float, e: Obs)? = nil   // the nearest slower thing in front of us in our lane
        let slack: Float = bike ? 0 : 0.15   // bikes squeeze through gaps
        for (j, e) in obs.enumerated() where j != i && e.alive {
            let rel = (e.s - c.s) * c.dir
            guard rel > 0, abs(e.o - c.o) < (e.wid + c.wid) / 2 + (c.wrongWay || e.wrong ? -0.35 : e.dir == 0 ? slack - 0.3 : slack) else { continue }   // a rider coming the wrong way hugs the edge and squeezes past
            let gap = rel - (e.len + c.len) / 2
            if e.dir != 0 && e.dir == -c.dir {   // head-on: both brake, each for half of the room that is left, and it pulls over toward the edge to let them by
                limit = min(limit, (max(0, gap - 6) * 6).squareRoot()); if gap < 80 { c.yieldT = 2.5 }
            }
            else {   // queue behind it, matching its speed as the gap closes
                limit = min(limit, e.v + max(0, gap - 5) * 0.8)
                if gap < 45 && e.v < c.free - 1.5 && gap < (ahead?.gap ?? 1e9) { ahead = (gap, e) }
            }
        }
        c.honkT -= dt
        if c.honkT <= 0 && manners > 0 {   // stuck behind something it honks, and a rider coming the wrong way keeps at it
            if c.wrongWay { honk(c, pS); c.honkT = 5 + 4 * Float.random(in: 0...1) }
            else if ahead != nil && c.v < 3 { honk(c, pS); c.honkT = 2.5 + 4 * Float.random(in: 0...1) }
            else { c.honkT = 0.4 }
        }
        if manners > 0 && !c.wrongWay {
            if c.ovt == 0 {
                if let a = ahead, a.gap < 22 + c.v * 0.8 {
                    c.wait += dt
                    if c.wait > (manners == 2 ? 0.3 : 0.6) + c.ph * 0.3 && canPass(c, i, obs, a, manners == 2 ? 0.7 : 1) {   // out it goes
                        honk(c, pS); c.ovt = 1; c.o0 = -c.home + (bike ? Float.random(in: -0.5...0.5) : Float.random(in: -0.15...0.15)); c.wait = 0
                        c.lead = bike ? 0.3 : 0.8 + Float.random(in: 0...0.7); c.sigWant = (c.o0 > c.ob ? 1 : -1) * Int(c.dir); c.sigHold = c.lead + 3   // +1 = it turns to its right
                    }
                } else { c.wait = max(0, c.wait - dt * 2) }
            } else if c.ovt == 1 {
                if headOnSoon(c, i, obs) && canTuck(c, i, obs) {   // something is coming at it and it has not drawn level yet: back in behind the leader
                    c.ovt = 2; c.o0 = c.home; c.lead = 0; c.sigWant = (c.o0 > c.ob ? 1 : -1) * Int(c.dir); c.sigHold = 2
                } else if homeFree(c, i, obs) {   // it has passed them all: back in
                    c.ovt = 2; c.o0 = c.home + (bike ? Float.random(in: -0.5...0.5) : Float.random(in: -0.15...0.15)); c.lead = bike ? 0.1 : 0.4
                    c.sigWant = (c.o0 > c.ob ? 1 : -1) * Int(c.dir); c.sigHold = c.lead + 2.5
                }
            } else if abs(c.ob - c.o0) < 0.12 && c.lead <= 0 { c.ovt = 0 }
        }
        c.v += (limit - c.v) * min(1, dt * 2)
        c.s += c.dir * c.v * dt
        if c.lead > 0 { c.lead -= dt } else { let rate = (bike ? 2.2 : 1.6) * dt; c.ob += max(-rate, min(rate, c.o0 - c.ob)) }
        c.shift += max(-1.5 * dt, min(1.5 * dt, (c.yieldT > 0 && c.ovt == 0 && !c.wrongWay ? (c.home > 0 ? 1.9 : -1.9) : 0) - c.shift))
        c.o = c.ob + c.shift + kd.sway * (c.wrongWay ? 0.2 : 1) * sin(c.s * 0.07 + c.ph)   // bikes and autos weave a little
        place(&c)
        c.stuck = c.v < 0.4 ? c.stuck + dt : max(0, c.stuck - dt)
        if c.stuck > 40 && abs(c.s - pS) > 150 { c.dead = 0 }   // jammed for good and far from you: it derezzes
    }

    func updateTraffic(_ dt: Float) {
        let ps = Float(hint) * world.step, manners = prefs.i(.manners)
        clock += dt
        let pr = world.path[hint], pS = ps + (x - pr.x) * sin(pr.th) + (z - pr.z) * cos(pr.th), pLat = -(x - pr.x) * cos(pr.th) + (z - pr.z) * sin(pr.th)   // where we are on the road
        if hornAsked {   // your own horn: a two-tone pom-pom, and same-way traffic just ahead in your lane squeezes over to let you by
            hornAsked = false
            snd.hornKind = 1; snd.hornF = 470; snd.hornG = 0.22; snd.hornEnd = ProcessInfo.processInfo.systemUptime + 0.4; snd.hornTrig &+= 1
            for i in traffic.indices where traffic[i].role == 0 && traffic[i].dead < 0 && traffic[i].dir > 0 && traffic[i].s > pS && traffic[i].s < pS + 70 && abs(traffic[i].o - pLat) < 2.4 { traffic[i].yieldT = 4 }
        }
        spawnT -= dt
        if spawnT <= 0 && traffic.reduce(0, { $0 + ($1.role == 0 ? 1 : 0) }) < [0, 5, 10, 16][min(prefs.i(.traffic), 3)] { spawnTraffic(ps, manners) }   // new cars appear ahead, inside the fog
        // what the drivers see: every vehicle, every prop and animal (standing still), and us
        var obs = traffic.map { Obs(s: $0.s, o: $0.o, dir: $0.role == 0 ? $0.dir : 0, v: $0.role == 0 ? $0.v : 0, len: $0.len, wid: $0.wid, alive: $0.dead < 0, wrong: $0.wrongWay) }
        obs.append(Obs(s: pS, o: pLat, dir: 1, v: v, len: bike ? 2.1 : 4.2, wid: bike ? 0.8 : 1.9, alive: true))
        for i in traffic.indices {
            var c = traffic[i]
            if c.dead >= 0 {   // wrecked: flicker out, Tron style
                c.dead += dt; c.node.opacity = Int(c.dead * 40) % 2 == 0 ? 1 : 0.1
            } else {
                if c.role == 0 { think(&c, i, obs, dt, pS, manners) }
                signal(&c, dt)
            }
            traffic[i] = c
        }
        for i in traffic.indices where traffic[i].role == 0 && traffic[i].dead < 0 {   // two drivers who do run into each other crash: both derezz; one who runs into a wreck or a cow derezzes alone
            for j in traffic.indices where j != i && traffic[j].dead < 0 && (traffic[j].role > 0 ? traffic[i].v > 3 : j > i) {
                let a = traffic[i], b = traffic[j], prop = b.role > 0
                if abs(a.s - b.s) < (a.len + b.len) / 2 - 0.8 && abs(a.o - b.o) < (a.wid + b.wid) / 2 - (a.wrongWay || b.wrongWay ? 0.45 : prop ? 0.5 : 0.2) {
                    traffic[i].dead = 0; if !prop { traffic[j].dead = 0 }; aiCrashes += 1
                    if debug { print("AI CRASH \(vKinds[a.kind].name) dir \(Int(a.dir)) v=\(a.v) ovt=\(a.ovt) with \(vKinds[b.kind].name) dir \(Int(b.dir)) v=\(b.v) ovt=\(b.ovt)"); fflush(stdout) }
                }
            }
        }
        traffic.removeAll { c in
            let gone = c.dead > 0.4 || (c.role == 0 && (c.s < ps - (c.dir > 0 ? 160 : 120) || c.s > ps + 800))
            if gone { c.node.removeFromParentNode() }
            return gone
        }
        for i in traffic.indices where traffic[i].dead < 0 {   // did we hit anything? a rounded box around each, in our frame
            let c = traffic[i], q = roadPoint(c.s, c.o), dx = q.x - x, dz = q.z - z, dy = q.y - (y + air)
            let ahead = abs(dx * sin(th) + dz * cos(th)) / (c.len / 2 + (bike ? 1.0 : 1.1)), side = abs(-dx * cos(th) + dz * sin(th)) / (c.wid / 2 + (bike ? 0.4 : 0.8))
            guard abs(dy) < 3, pow(ahead, 4) + pow(side, 4) < 1 else { continue }
            traffic[i].dead = 0
            let rear = c.role == 0 && c.dir > 0, k = c.crash
            v = rear ? min(v, c.v) * (1 - 0.3 * k) : v * (1 - 0.88 * k)   // a bike costs you less speed than a lorry, a wreck stops you dead
            grip = min(grip, 0.25 + 0.5 * (1 - k)); slip = Bool.random() ? 1 : -1; shake = max(shake, 0.4 + 0.9 * k); glitchFx = 1; snd.thump = 0.5 + 0.5 * k; snd.zap = 0.8
            Haptics.bump(.levelChange, k >= 0.4 ? 3 : 1, gap: 0.05)   // a crash
            if debug { print("CRASH \(rear ? "rear-end" : "head-on") v=\(v) with \(c.role == 0 ? vKinds[c.kind].name : "prop(role \(c.role))") at s=\(c.s) o=\(c.o) hl=\(c.hl) hw=\(c.hw)"); fflush(stdout) }
        }
    }

    func updateWalkers(_ t: Double, _ dt: Float) {
        let lo = max(hint - 3, 41), hi = hint + 220   // people exist only near you: ~440 m ahead
        if frames % 12 == 0 {
            for i in lo...hi where walkers[i] == nil && !hit.contains(i) {
                if let hz = world.hazard(i), hz.kind == 1 {
                    let w = makeWalker(walkerColors[Int(rand01(i * 43 + 3) * 2.99)]); walkerRoot.addChildNode(w.node); walkers[i] = w
                }
            }
            for (i, w) in walkers where i < lo || i > hi { w.node.removeFromParentNode(); walkers[i] = nil }
        }
        let tick = Int(t * 16)
        for (i, var w) in walkers {
            if w.dead >= 0 {   // hit: flicker out
                w.dead += dt; w.node.opacity = Int(w.dead * 40) % 2 == 0 ? 1 : 0.1
                if w.dead > 0.4 { w.node.removeFromParentNode(); walkers[i] = nil } else { walkers[i] = w }
                continue
            }
            let p = world.path[i], pose = walkerPose(i, t)
            let wx = p.x - cos(p.th) * pose.o, wz = p.z + sin(p.th) * pose.o, wy = p.y + sideH(pose.o, pose.o < 0 ? terrainMode(p).l : terrainMode(p).r, terrainMode(p).cap)
            w.node.position = vec([wx, wy, wz])
            w.node.eulerAngles.y = CGFloat(p.th + (pose.face > 0 ? -Float.pi / 2 : Float.pi / 2))
            let swing = sin(Float(t.truncatingRemainder(dividingBy: 1000)) * 8 + Float(i)) * (pose.moving ? 0.7 : 0.04)
            w.legL.eulerAngles.x = CGFloat(swing); w.legR.eulerAngles.x = CGFloat(-swing); w.armL.eulerAngles.x = CGFloat(-swing); w.armR.eulerAngles.x = CGFloat(swing)
            let g = rand01(tick &* 7 &+ i)   // glitch: now and then the body tears sideways and flickers
            let torn = g < 0.03 + 0.5 * beatFx
            w.torso.position.x = torn ? CGFloat(rand01(tick &+ i &* 3) - 0.5) * 0.6 : 0
            w.head.position.x = torn ? CGFloat(rand01(tick &+ i &* 5) - 0.5) * -0.5 : 0
            w.node.opacity = torn ? 0.55 : 1
            let dx = wx - x, dz = wz - z, dy = wy - (y + air)
            let ahead = dx * sin(th) + dz * cos(th), side = -dx * cos(th) + dz * sin(th)
            if abs(dy) < 2.5 && (ahead / 2.6) * (ahead / 2.6) + (side / 1.3) * (side / 1.3) < 1 {
                w.dead = 0; hit.insert(i)
                v *= 0.5; shake = 0.9; glitchFx = 1; snd.zap = 1; snd.thump = max(snd.thump, 0.4)
                Haptics.bump(.levelChange, 2, gap: 0.05)
                if debug { print("HIT walker row \(i) v=\(v)"); fflush(stdout) }
            }
            walkers[i] = w
        }
    }

    func drive(_ dt: Float) {
        if needsReset { needsReset = false; reset() }
        if regenDelta != 0 {   // from the [ ] (or Q E) keys
            let r = max(0, min(4, regen + regenDelta)); regenDelta = 0
            if r != regen { regen = r; input.regen = r; prefs[.regen] = Double(r); snd.blipF = 330 + 110 * Float(r); snd.blip = 1; say("REGEN \(r)  ·  \(regenNames[r])"); Haptics.bump(.levelChange); if debug { print("REGEN \(r)"); fflush(stdout) } }
        }
        var st = input.steer * prefs.f(.steer) + input.kSteer
        if auto {   // autopilot for the demo renders: pure pursuit down the left lane, braking for the bends, round whatever blocks the lane when the other one is clear
            world.ensure(hint + 90)
            let me = roadPos(), look = max(16 + v * 1.8, 40)
            func gapIn(_ lane: Float, _ reach: Float, behind: Float = 3) -> (gap: Float, v: Float)? {   // the room before the nearest thing in the way in that lane
                var best: (gap: Float, v: Float)? = nil
                for o in traffic where o.dead < 0 {
                    let gap = o.s - me.s - (o.len + (bike ? 2.1 : 4.2)) / 2, way = o.dir < 0 ? 20 + (max(v, 14) + o.v) * 1.6 : reach   // head-on things need more room (it will be doing at least 14 m/s by then)
                    guard gap > -behind, gap < way, abs(o.o - lane) < (o.wid + (bike ? 0.8 : 1.9)) / 2 + 0.05, !(o.role == 0 && o.dir > 0 && o.v > v - 0.5) else { continue }
                    if best == nil || gap < best!.gap { best = (gap, o.dir < 0 ? 0 : o.v) }
                }
                return best
            }
            apT -= dt
            if apT <= 0 {
                if gapIn(apO, look) != nil && gapIn(-apO, look + 30, behind: 9) == nil { apO = -apO; apT = 4 }   // out round it
                else if apO > 0 && gapIn(-2, look * 0.8, behind: 9) == nil { apO = -2; apT = 3 }                  // and back
            }
            apS += max(-3 * dt, min(3 * dt, apO - apS))
            if debug && frames % 60 == 0 {
                let here = gapIn(apO, look), other = gapIn(-apO, look + 30, behind: 9)
                print(String(format: "AP row %d v=%.1f apO=%.0f apS=%.2f here=%@ other=%@", hint, v, apO, apS, here.map { String(format: "%.1f@v%.1f", $0.gap, $0.v) } ?? "-", other.map { String(format: "%.1f@v%.1f", $0.gap, $0.v) } ?? "-"))
                fflush(stdout)
            }
            let q = world.path[hint + 3 + Int(v * 0.25)], qx = q.x - cos(q.th) * apS, qz = q.z + sin(q.th) * apS
            let dx = qx - x, dz = qz - z, d = max((dx * dx + dz * dz).squareRoot(), 1)
            let wb: Float = bike ? 2.1 : 2.8, lock = max(min((bike ? 0.62 : 0.6) / (1 + v / 16), atan(20 * wb / max(v * v, 1))), 0.02)
            let delta = atan(2 * wb * sin(wrap(atan2(dx, dz) - th)) / d)   // wheel angle of the circle through the aim point (+ = left)
            st = delta == 0 ? 0 : -(delta > 0 ? 1 : -1) * pow(min(abs(delta) / lock, 1), 1 / 1.4)
            var kmax: Float = 0
            for j in hint + 2..<hint + 60 { kmax = max(kmax, abs(wrap(world.path[j].th - world.path[j - 1].th)) / world.step) }
            var vt = clamp((11 / max(kmax, 0.002)).squareRoot(), 9, apCap)   // the fastest it can take the tightest bend in the next 120 m
            if let b = gapIn(apS, 32) { vt = min(vt, max(b.v - 1, 0) + max(b.gap - 8, 0) * 0.4) }   // and it keeps its distance behind whatever is in its lane
            apStuck = v < 0.6 && !parked ? apStuck + dt : 0
            if apStuck > 6 { vt = 7 }   // boxed in for good: it pushes through, as a player would
            input.kThr = v < vt ? 0.7 : 0; input.kBrk = v > vt + 2 ? clamp((v - vt) / 8) : 0
            if parked { input.kThr = 0; input.kBrk = 1 }   // test aid: sit still
        }
        st = clamp(st, -1, 1)
        thr += (max(input.throttle, input.kThr, input.boost ? 1 : 0) - thr) * min(1, dt * 10)
        brk += (max(input.brake, input.kBrk) - brk) * min(1, dt * 14)
        str += (st - str) * min(1, dt * 9)

        // hazards: potholes launch the car and break traction, glitch entities just eat speed
        for i in max(hint - 2, 0)...hint + 3 {
            guard !hit.contains(i), let hz = world.hazard(i), hz.kind == 0 else { continue }
            let dx = x - hz.x, dz = z - hz.z
            guard dx * dx + dz * dz < (hz.r + 0.8) * (hz.r + 0.8) else { continue }
            hit.insert(i)
            if air < 0.05 { vy = 3 + v * 0.07; air = 0.01 }
            v *= 0.7; grip = 0.1; slip = Bool.random() ? 1 : -1; shake = 1; snd.thump = 1
            Haptics.bump(.levelChange)   // the lip of the crater
            if debug { print("HIT crater row \(i) v=\(v)"); fflush(stdout) }
        }
        if air > 0 || vy > 0 {   // airborne
            vy -= 9.8 * dt; air += vy * dt; peakAir = max(peakAir, air)
            if air <= 0 { if vy < -2 { Haptics.bump(.levelChange, 2, gap: 0.07) }; if debug { print("LAND peak=\(peakAir)m v=\(v) grip=\(grip)"); fflush(stdout) }; peakAir = 0; if vy < -2 { shake = max(shake, 0.5); snd.thump = max(snd.thump, 0.6); v *= 0.93 }; air = 0; vy = 0 }
        } else { grip = min(1, grip + dt * 0.8) }
        let g = air > 0.02 ? 0 : grip   // no throttle, brake or steering in the air; they fade back in after landing

        let rg = v > 0.2 ? regenDecel[regen] * (1 - smooth(0, 0.25, thr)) * g : 0   // regen: the motor brakes when you lift, and lets go as the pedal comes on (so it never fights the throttle)
        let bst: Float = input.boost ? 1 : 0   // Shift: 60% more push and a 30% higher top speed (car ~162 -> ~194 km/h)
        var a = thr * g * (bike ? 14 : 11) * (1 + 0.6 * bst) * (1 - v / ((bike ? 46 : 52) * (1 + 0.3 * bst))) - 0.0011 * v * v - (v > 0.2 ? 0.3 : 0) - 9.8 * slope - rg
        if v > 0.1 { a -= brk * g * 30 }
        var h = hint
        let lat0 = world.sample(x, z, &h).lat
        if abs(lat0) > 4.4 { a -= 5 + v * 0.25 }   // off the lit road
        v = max(0, v + a * dt)

        snd.freq = bike ? 210 + v * 42 : 150 + v * 30; snd.load = thr; snd.wind = v / 52
        input.regenKW = rg * v * 1.7; snd.regen = clamp(rg / 6.2) * clamp(v / 10)   // what the motor is winning back (a 1.7 t car), for the HUD; and its whine

        // steering: finer near centre, and capped so it never exceeds ~20 m/s^2 lateral
        let wb: Float = bike ? 2.1 : 2.8, lock = min((bike ? 0.62 : 0.6) / (1 + v / 16), atan(20 * wb / max(v * v, 1))) * g   // wheelbase: a bike turns tighter
        th += slip * (1 - g) * min(v / 25, 1) * 0.45 * dt   // no grip: the nose wanders
        let yawRate = -v / wb * tan((str < 0 ? -1 : 1) * pow(abs(str), 1.4) * lock); th += yawRate * dt
        lean += (atan(v * yawRate / 9.8) - lean) * (1 - exp(-dt * 6))   // how far a bike must lean to hold this line
        x += sin(th) * v * dt; z += cos(th) * v * dt

        let s = world.sample(x, z, &hint)
        let off = abs(s.lat) > 4.3 && air < 0.05   // on the shoulder / verge: a tick as you cross onto it, then a rumble that quickens with speed
        if off != offRoad { offRoad = off; if off { Haptics.bump(.alignment) } }
        rumbleT -= dt
        if off && v > 4 && rumbleT <= 0 { Haptics.bump(.generic); rumbleT = max(0.3, 0.55 - v * 0.006) }   // a slow rumble on the verge, three a second at most (the governor thins it further)
        // the orange centre dashes are a rumble strip: the sound is there while an axle is over a dash and the car is near the line, front first, rear 2.6 m later
        let strip = world.path[hint], along = (x - strip.x) * sin(strip.th) + (z - strip.z) * cos(strip.th)
        func dashUnder(_ d: Float) -> Float {   // 1 over a dash, 0 over the gap between two, with soft ends (a dash is 3 rows long, then 3 rows off)
            let u = (Float(hint) + (along + d) / world.step) / 6, f = (u - floor(u)) * 6
            return smooth(0, 0.2, f) * (1 - smooth(2.8, 3, f))
        }
        let onLine = air < 0.05 && v > 0.5 ? (1 - smooth(0.55, 1.3, abs(s.lat))) * (0.4 + 0.6 * smooth(0, 14, v)) : 0   // loudest with a wheel on the line, still there with the car straddling it
        snd.rumble = onLine * dashUnder(1.3); snd.rumbleR = onLine * dashUnder(-1.3) * 0.8; snd.rumbleF = v / 0.3
        shake = max(shake, 0.08 * max(snd.rumble, snd.rumbleR))   // the whole car buzzes a little
        if abs(s.lat) > 4.2 && air < 0.05 && world.structure(hint) > 0 {   // the walls of a tunnel or gallery and a bridge's parapet: you scrape along them instead of leaving the road
            let ex = s.lat - clamp(s.lat, -4.2, 4.2), p = world.path[hint]
            x += cos(p.th) * ex; z -= sin(p.th) * ex; v -= v * min(dt * 1.5, 1); shake = max(shake, min(v / 40, 0.3))
            if rumbleT <= 0 && v > 4 { Haptics.bump(.generic); rumbleT = 0.3 }
        }
        if abs(s.lat) > 12 {   // invisible guard rail
            let ex = s.lat - clamp(s.lat, -12, 12), p = world.path[hint]
            x += cos(p.th) * ex; z -= sin(p.th) * ex; v *= 0.95
        }
        y = s.y
        var h2 = hint
        let f = world.sample(x + sin(th) * 1.6, z + cos(th) * 1.6, &h2).y
        h2 = hint
        let b = world.sample(x - sin(th) * 1.6, z - cos(th) * 1.6, &h2).y
        slope = (f - b) / 3.2; pitch = atan(slope)
        input.speed = v; input.alt = y + baseAlt
    }

    func renderer(_ r: SCNSceneRenderer, updateAtTime t: TimeInterval) {
        if demo && !Thread.isMainThread { return }   // the headless demo steps the sim by hand on the main thread; SceneKit's own display-link calls would race it
        let dt = Float(max(0, min(last == 0 ? 0.016 : t - last, 0.05))); last = t
        if paused { snd.load = 0; snd.wind = 0; return }   // the settings page is open: the world holds still behind it
        frames += 1
        if debug && frames % 60 == 0 { print("frame \(frames) v=\(v) row=\(hint) lat=\(Int(((x - world.path[hint].x) * -cos(world.path[hint].th) + (z - world.path[hint].z) * sin(world.path[hint].th)) * 10) / 10) slope=\(Int(slope * 100) / 100) \(music.status) lvl=\(String(format: "%.4f", music.level)) eq=\(String(format: "%.2f/%.2f", music.maxB, music.maxT)) on=\(music.nBuf > 0 ? music.onB * 100 / music.nBuf : 0)%/\(music.nBuf > 0 ? music.onT * 100 / music.nBuf : 0)%"); music.maxB = 0; music.maxT = 0; music.onB = 0; music.onT = 0; music.nBuf = 0; fflush(stdout) }
        drive(dt)
        let nb = nextBend(), dg = v / max(world.cornerSpeed(hint, ahead: 35), 1); hudLock.lock(); hudNavStore = nb; hudDangerStore = dg; hudLock.unlock()
        updateScenes(t, dt)
        updateTraffic(dt)
        updateWalkers(t, dt)
        floorNode.position = SCNVector3(CGFloat((x / 80).rounded() * 80), CGFloat(floorY), CGFloat((z / 80).rounded() * 80))   // snapped, so grid lines stay put

        let c = hint / world.rows, ahead = [8, 12, 16][min(prefs.i(.draw), 2)]
        for k in c - 2...c + ahead where chunks[k] == nil && k >= 0 { let n = world.chunk(k); scene.rootNode.addChildNode(n); chunks[k] = n }
        for (k, n) in chunks where k < c - 2 || k > c + ahead { n.removeFromParentNode(); chunks[k] = nil }

        shake *= exp(-dt * 5); glitchFx *= exp(-dt * 3)
        let fast = smooth(14, 38, v)   // 0 under ~50 km/h, 1 at ~137: how much of the speed look (blur, wider view, dark corners, colour fringes, a little road rumble) is on
        let sk = (shake + 0.05 * fast) * prefs.f(.shake)
        shakeXY = [Float.random(in: -1...1) * sk * 4, Float.random(in: -1...1) * sk * 3]
        carNode.position = vec([x, y + air, z])
        carNode.eulerAngles = SCNVector3(CGFloat(-pitch - vy * 0.025), CGFloat(th), CGFloat(-str * v * 0.004 + sin(Float(t) * 38) * sk * 0.03))
        head.update(dt, now: ProcessInfo.processInfo.systemUptime)
        // the car's +x is its LEFT, so leaning right moves the camera to -x; a positive yaw (turn right) rotates the view the other way round the camera's y
        let bob = bike ? sin(Float(t) * 11) * 0.006 * min(1, v / 8) * 1.6 * prefs.f(.shake) : 0   // the rider's head bob, as in the HUD project's film
        let eyeX: Float = bike ? 0 : -0.42, eyeY: Float = bike ? 1.45 : 1.2
        cam.position = SCNVector3(CGFloat(eyeX) + .random(in: -1...1) * CGFloat(sk) * 0.12 - CGFloat(head.lx) + CGFloat(camAid.x), CGFloat(eyeY + bob) + .random(in: -1...1) * CGFloat(sk) * 0.1 + CGFloat(head.ly) + CGFloat(camAid.y), -0.3 + CGFloat(head.lz) + CGFloat(camAid.z))
        cam.eulerAngles = SCNVector3(CGFloat(-0.04 + head.pitch), CGFloat.pi - CGFloat(head.yaw + yawAid), CGFloat(bike ? -max(-0.3, min(0.3, lean * 0.6)) : 0))   // the bike leans into the bend, capped like the HUD project's film (~17°)
        cam.camera!.colorFringeStrength = CGFloat(0.25 * prefs.f(.retro) + glitchFx * 3 + 0.5 * fast * prefs.f(.blur))
        cam.camera!.vignettingIntensity = CGFloat(0.6 * prefs.f(.retro) + 0.3 * fast * prefs.f(.blur))
        cam.camera!.motionBlurIntensity = CGFloat(prefs.f(.blur) * fast)   // SceneKit blurs by how far each pixel moved since the last frame: the road, rails and hills streak out of the vanishing point, the sky and the car stay sharp
        let el: Float = 0.30   // the moon drifts after the car's heading, lagging through hairpins
        moonAz += wrap(th + 0.12 - moonAz) * (1 - exp(-dt * 0.25))
        sky.position = vec([x, y + air + 1.45, z])
        moon.position = vec([sin(moonAz) * cos(el) * 46, sin(el) * 46, cos(moonAz) * cos(el) * 46])
        // the disco beams flash only on a beat drop in the music (or when you press B): a ~3 s burst, fading in and out
        if flashRequested { flashRequested = false; flashStart = t }
        let fs = Float(t - flashStart), fu = clamp(fs / 0.25), fd = clamp((3.2 - fs) / 1.6)
        if fakeMusic {   // the track plays in the game's own time, not through the speakers
            let n = max(1, min(4096, Int(dt * 48000))); var chunk = [Float](repeating: 0, count: n)
            for i in 0..<n { chunk[i] = fakeMusicSample(fakeClock); fakeClock += 1 / 48000 }
            chunk.withUnsafeBufferPointer { music.process($0.baseAddress!, n, 1, 48000, gate: false) }
        }
        let lights = prefs.on(.light)
        let env: Float = !lights ? 0 : beamsForce ?? (fs >= 0 && fs < 3.2 ? fu * fu * (3 - 2 * fu) * fd * fd * (3 - 2 * fd) : 0)
        let mu = music.frame()   // the analyser's outputs, as late as the sound itself is
        let eb: Float = lights ? mu.b : 0, em: Float = lights ? mu.m : 0, eh: Float = lights ? mu.t : 0
        let et = max(eh, 0.7 * em)   // equaliser: kick and dhol light the bass beams; hi-hats, shakers, bells and the tabla's snap the treble beams
        beatFx = max(eb, 0.8 * eh, 0.6 * em)
        trafficMat.setValue(SCNVector4(CGFloat(beatFx), 0.22, 0, 0), forKey: "fx"); lifeMat.setValue(SCNVector4(CGFloat(beatFx), 1, 1, 0.12), forKey: "fx")   // the glitch of vehicles (a little) and of people and animals (a lot)
        domeMat.setValue(SCNVector4(CGFloat(eb), CGFloat(max(env, eb)), CGFloat(max(env, et)), 0), forKey: "beat")   // the moon's glow throbs with the bass; bass and treble beams
        moonBallMat.setValue(NSNumber(value: boostForce ?? max(eh, 0.8 * em, 0.6 * eb)), forKey: "boost")   // any hit lights the mirror tiles at once, treble hardest
        moonBallMat.setValue(NSNumber(value: eb), forKey: "bassHit"); moonBallMat.setValue(NSNumber(value: mu.seed), forKey: "seed")
        // the ocean far below: it takes the place of the old grid floor, and every kick drops a ring on it where the moon's light lands
        let seaOn = prefs.on(.sea)
        floorNode.isHidden = seaOn
        let kick = ripForce ? Int(t * 1.2) != Int((t - Double(dt)) * 1.2) : eb > 0.55 && ebPrev <= 0.55
        ebPrev = eb
        for i in 0..<6 { rips[i].z = min(rips[i].z + dt, 99) }
        if seaOn && kick {   // every other ring lands where the moon's light does, the rest off to either side, where the road leaves the water in view
            let mDir = SIMD3<Float>(sin(moonAz) * cos(el), sin(el), cos(moonAz) * cos(el)), hh = max(y + air + 1.45 - floorY, 6)
            let side = th + (Bool.random() ? 1 : -1) * Float.random(in: 0.3...1.0)
            let at = ripNext % 2 == 0 ? SIMD2<Float>(x, z) + SIMD2<Float>(mDir.x, mDir.z) * (hh / mDir.y) + SIMD2<Float>(.random(in: -1...1), .random(in: -1...1)) * hh * 0.3
                                      : SIMD2<Float>(x, z) + SIMD2<Float>(sin(side), cos(side)) * (hh * Float.random(in: 2.5...7))
            rips[ripNext] = [at.x, at.y, 0, 0.55 + 0.45 * max(eb, 0.5)]; ripNext = (ripNext + 1) % 6
        }
        for i in 0..<6 { domeMat.setValue(SCNVector4(CGFloat(rips[i].x), CGFloat(rips[i].y), CGFloat(rips[i].z), CGFloat(rips[i].w)), forKey: "rip\(i)") }
        // the horizon visualiser: 16 band levels and their falling peak caps, only while music is playing
        let vzMode = min(prefs.i(.viz), 2), vzOn = vzMode > 0 && music.state == .on
        vizAlpha += ((vzOn ? 1 : 0) - vizAlpha) * min(1, dt * 3)
        if vizAlpha > 0.002 {
            let lv: [Float] = (0..<16).map { k in vizForce.map { clamp($0 * (1 - 0.45 * Float(k) / 15) * (0.75 + 0.25 * sin(Float(k) * 2.1))) } ?? mu.spec[k] }
            for k in 0..<16 { vizCaps[k] = max(lv[k], vizCaps[k] - dt * 0.5) }
            for q in 0..<4 {
                let o = q * 4
                domeMat.setValue(SCNVector4(CGFloat(lv[o]), CGFloat(lv[o + 1]), CGFloat(lv[o + 2]), CGFloat(lv[o + 3])), forKey: "spec\(q)")
                domeMat.setValue(SCNVector4(CGFloat(vizCaps[o]), CGFloat(vizCaps[o + 1]), CGFloat(vizCaps[o + 2]), CGFloat(vizCaps[o + 3])), forKey: "cap\(q)")
            }
            vzHead = wrap(th); vzMaxRows = vzRowsFor[vzMode] * vzP
        }
        domeMat.setValue(SCNVector4(CGFloat(vzHead), CGFloat(vizAlpha), CGFloat(vzMaxRows), 0), forKey: "vz")
        // the northern lights: the equaliser's low / mid / high bands (squared, so the loud parts stand out) plus the hit flashes, smoothed so the curtains
        // swell on a kick and shimmer on the hats instead of strobing; the sky shader gives the lows the hem and the height, the mids the body, the highs the fine rays
        let auStrength: [Float] = [0, 0.65, 1]
        aurAmt += (auStrength[min(prefs.i(.aurora), 2)] - aurAmt) * min(1, dt * 1.5)
        if aurAmt > 0.002 {
            let want = auroraForce.map { SIMD3<Float>(repeating: $0) } ?? (music.state == .on ? auroraWant({ mu.spec[$0] }, [mu.b, mu.m, mu.t]) : [0, 0, 0])
            aurLv = auroraStep(aurLv, want, dt)
        }
        domeMat.setValue(SCNVector4(CGFloat(aurAmt), CGFloat(aurLv.x), CGFloat(aurLv.y), CGFloat(aurLv.z)), forKey: "aur")
        // a wide-angle view stretches things near the screen edge into eggs (radially by 1/cos^2, sideways by 1/cos): undo it for the ball,
        // so it stays round and the same size wherever it is. Shrink along the line from the view axis, and uniformly, by cos(angle off axis).
        let mp = moon.position, ray = normalize(SIMD3<Float>(Float(mp.x), Float(mp.y), Float(mp.z)))
        let fw = cam.worldFront, fwd = SIMD3<Float>(Float(fw.x), Float(fw.y), Float(fw.z)), cs = dot(ray, fwd)
        if cs > 0.2 && cs < 0.9995 {
            let u = normalize(fwd - ray * cs), w = cross(ray, u)
            squashNode.simdOrientation = simd_quatf(simd_float3x3(columns: (u, w, ray)))
            squashNode.simdScale = SIMD3<Float>(cs * cs, cs, cs) * (1 + 0.035 * eb + 0.015 * em)   // and it throbs a little on the kick
        } else { squashNode.simdOrientation = simd_quatf(ix: 0, iy: 0, iz: 0, r: 1); squashNode.simdScale = SIMD3<Float>(repeating: 1 + 0.035 * eb + 0.015 * em) }
        let moonV = SCNVector3(CGFloat(sin(moonAz) * cos(el)), CGFloat(sin(el)), CGFloat(cos(moonAz) * cos(el)))
        domeMat.setValue(moonV, forKey: "moonDir")
        roadMat.setValue(SCNVector4(CGFloat(gaugeAid ?? v), 0, 0, 0), forKey: "drive")   // your speed, for the shoulder rails' gauge
        hoodMat.diffuse.contents = ns(enc(gaugeColor(smooth(0.88, 1.18, (gaugeAid ?? v) / world.cornerSpeed(hint, ahead: 35)))))   // the hood rails: the same gauge, for the bend within 70 m
        let pal = world.palette(at: Float(hint) * world.step)   // the colour zone under the car: sky, fog and the horizon's town lights
        domeMat.setValue(vec(pal.horizon), forKey: "horizonC"); domeMat.setValue(vec(pal.mid), forKey: "midC"); domeMat.setValue(vec(pal.top), forKey: "topC"); domeMat.setValue(vec(pal.wire), forKey: "wireC")
        domeMat.setValue(SCNVector4(CGFloat(prefs.f(.skyline)), CGFloat(prefs.f(.meteors)), CGFloat(meteorAid), seaOn ? 1 : 0), forKey: "misc")
        scene.fogColor = ns(enc(pal.horizon))
        let rt = cam.worldRight, up = cam.worldUp, motes = Int(Float([0, 150, 315, 560][min(prefs.i(.motes), 3)]) * (0.6 + min(v, 50) / 50 * 0.8))
        dust.update(dt: dt, car: [x, y + air, z], heading: th, count: motes, shake: prefs.f(.dustShake) * (vibeForce ?? vibeOf(mu.b, mu.m)),
                    camR: SIMD3<Float>(Float(rt.x), Float(rt.y), Float(rt.z)), camU: SIMD3<Float>(Float(up.x), Float(up.y), Float(up.z)), frame: frames)
        if frames % 30 == 1 { dust.material.multiply.contents = ns(mix3(pal.wire, [1, 1, 1], 0.45)) }
        let target: Float = !prefs.on(.fovAuto) ? prefs.f(.fov) : lid > 0 ? 58 + clamp((lid - 80) / 70) * 42 : 70   // hinge 80° -> 58° FOV, 150° -> 100°; no sensor -> 70°
        hingeFov += (target - hingeFov) * (1 - exp(-dt * 6)); input.fov = hingeFov
        cam.camera!.fieldOfView = CGFloat(min(hingeFov + v * 0.5 * prefs.f(.speedFov), 125))   // +18° at 130 km/h on the default setting (a wider view makes the edges stream past faster)
    }
}


// MARK: - Scenes beside the road: crashes, a rollover, a wreck off the edge, a breakdown, a road fight, cows and dogs
// The world decides where (World.spots, a pure function of the path); the game builds a scene when you get within ~650 m of it and takes it away behind you.
// Vehicles, cows and the fight itself are entries in `traffic` (role 1: never move, role 2: their scene moves them), so drivers queue behind them,
// pull out around them and you can hit them. Everything else (the crowd, twigs, glass) is only a mesh.
let sceneNames = ["pile-up", "rollover", "wreck off the edge", "breakdown", "road fight", "cows", "herd crossing", "dogs", "elephants"]
func herdPose(_ t: Float, _ phase: Float) -> (o: Float, moving: Bool, face: Float) {   // across the road and back at about a metre a second, with a rest at each side
    let period: Float = 40, w: Float = 0.3
    let u = (t / period + phase).truncatingRemainder(dividingBy: 1)
    if u < w { return (-4.8 + 9.6 * (u / w), true, 1) }
    if u < 0.5 { return (4.8, false, 1) }
    if u < 0.5 + w { return (4.8 - 9.6 * ((u - 0.5) / w), true, -1) }
    return (-4.8, false, -1)
}

extension Game {
    func rnd(_ sp: World.Spot, _ k: Int) -> Float { rand01(sp.seed * 31 + k) }
    func rowOf(_ sp: World.Spot, _ ds: Float) -> Float { Float(sp.row) + ds / world.step }

    // A pose in the road's frame: `row` is a (fractional) path row, `o` the offset to the right of the centre line; yaw turns it away from the road's direction (+ = left),
    // pitch (+ = nose up) and roll (+ = onto its right side) tip it, lift raises it off the road.
    func put(_ n: SCNNode, _ row: Float, _ o: Float, yaw: Float = 0, pitch: Float = 0, roll: Float = 0, lift: Float = 0) {
        let i = max(Int(row), 0), f = row - Float(i); world.ensure(i + 3)
        let a = world.path[i], b = world.path[i + 1], th = a.th + wrap(b.th - a.th) * f, fwd: Float = cos(yaw) >= 0 ? 1 : -1
        n.simdPosition = [a.x + (b.x - a.x) * f - cos(th) * o, a.y + (b.y - a.y) * f + lift + 0.02, a.z + (b.z - a.z) * f + sin(th) * o]
        n.simdOrientation = simd_quatf(angle: th + yaw, axis: [0, 1, 0]) * simd_quatf(angle: -(atan((b.y - a.y) / world.step) * fwd + pitch), axis: [1, 0, 0]) * simd_quatf(angle: roll, axis: [0, 0, 1])
    }
    func lifted(_ row: Float, _ o: Float) -> Float {   // how far the ground at offset o stands above (+) or below the road: a verge, the foot of a wall
        guard abs(o) > 4.05 else { return 0 }
        let i = max(Int(row), 0); world.ensure(i + 3)
        return world.ground(i, max(-39, min(39, o))) - world.path[i].y
    }
    func roomFor(_ s: Float, _ o: Float, _ hl: Float, _ hw: Float) -> Bool {   // no vehicle where an animal is about to step: it waits, as a cow does
        !traffic.contains { $0.role == 0 && $0.dead < 0 && abs($0.s - s) < $0.len / 2 + hl + 0.2 && abs($0.o - o) < $0.wid / 2 + hw + 0.2 }
    }
    func setActor(_ node: SCNNode, _ s: Float, _ o: Float) { if let k = traffic.firstIndex(where: { $0.node === node }) { traffic[k].s = s; traffic[k].o = o } }

    // something drivers have to get round (and you can hit): a footprint in the road's frame and how hard hitting it is
    func prop(_ g: SceneGroup, _ sp: World.Spot, _ node: SCNNode, ds: Float, o: Float, hl: Float, hw: Float, crash: Float, role: Int = 1, hazard: Bool = false) {
        var c = Vehicle(s: Float(sp.row) * world.step + ds, o: o, dir: 0, v: 0, free: 0, node: node, kind: 0, o0: o, ph: Float.random(in: 0...6.3))
        c.role = role; c.owner = sp.row; c.hl = hl; c.hw = hw; c.hitK = crash
        if hazard { c.sig = 4; c.indL = node.childNode(withName: "indL", recursively: false); c.indR = node.childNode(withName: "indR", recursively: false) }
        traffic.append(c)
    }
    // a vehicle standing in a scene, with its hazard lights going
    @discardableResult
    func wreck(_ g: SceneGroup, _ sp: World.Spot, _ kind: Int, _ variant: Int, ds: Float, o: Float, yaw yaw0: Float = 0, pitch: Float = 0, roll: Float = 0, lift: Float = 0, hazard: Bool = true, free: Bool = false) -> SCNNode {
        let node = vehicleProtos[kind][variant % vehicleProtos[kind].count].clone(); g.root.addChildNode(node)
        let kd = vKinds[kind], flip: Float = cos(yaw0) < 0 ? .pi : 0, yaw = free ? yaw0 : flip + wrap(yaw0 - flip) * min(1, 5 / kd.len)   // a long vehicle lies close to the road's direction: a bus slewed 20 degrees would block both lanes
        put(node, rowOf(sp, ds), o, yaw: yaw, pitch: pitch, roll: roll, lift: lift)
        let c = abs(cos(yaw)), s = abs(sin(yaw))
        prop(g, sp, node, ds: ds, o: o, hl: c * kd.len / 2 + s * kd.wid / 2, hw: s * kd.len / 2 + c * kd.wid / 2, crash: kd.hit, hazard: hazard)
        return node
    }
    func glow(_ g: SceneGroup, _ sp: World.Spot, _ ds: Float, _ o: Float, _ size: CGFloat, _ m: SCNMaterial = amberGlowMat) {   // a pool of light on the road, so a scene shows from far off
        let frame = SCNNode(), plane = SCNNode(geometry: SCNPlane(width: size, height: size)); plane.geometry!.materials = [m]
        plane.eulerAngles.x = -.pi / 2; plane.position.y = 0.05; frame.addChildNode(plane); g.root.addChildNode(frame)
        put(frame, rowOf(sp, ds), o)
    }
    // onlookers in a loose ring, merged into one mesh. They stand on the road's edges and verges (never in a lane's middle) and keep off the rectangles in `keep` (ds0, ds1, o0, o1).
    func crowd(_ g: SceneGroup, _ sp: World.Spot, _ n: Int, at c: (ds: Float, o: Float), _ r: ClosedRange<Float>, keep: [(Float, Float, Float, Float)], phones: Float = 0.5, seed: Int) {
        let b = Buf(), cols: [SIMD3<Float>] = [[0, 0.95, 1], [1, 0.3, 0.85], [0.5, 1, 0.3], [1, 0.72, 0.02], [0.8, 0.8, 1]]
        var placed = 0
        for k in 0..<n * 8 where placed < n {
            let a = rand01(seed * 3 + k) * 2 * Float.pi, rr = r.lowerBound + (r.upperBound - r.lowerBound) * rand01(seed * 5 + k)
            let ds = c.ds + cos(a) * rr, o = c.o + sin(a) * rr * 0.8
            guard abs(o) > 3.4 && abs(o) < 7.4, !keep.contains(where: { ds > $0.0 - 0.8 && ds < $0.1 + 0.8 && o > $0.2 - 0.8 && o < $0.3 + 0.8 }) else { continue }
            let row = rowOf(sp, ds), p = roadPoint(row * world.step, o), f = roadPoint(Float(sp.row) * world.step + c.ds, c.o)
            b.person([p.x, p.y + lifted(row, o) + 0.02, p.z], atan2(f.x - p.x, f.z - p.z), cols[(k + seed) % cols.count], phone: rand01(seed * 9 + k) < phones)
            placed += 1
        }
        g.root.addChildNode(SCNNode(geometry: animalGeo(b)))
    }
    // the mesh of everything lying around a scene: build it in world coordinates with `fill`, add it once
    func litter(_ g: SceneGroup, _ fill: (Buf) -> Void) { let b = Buf(); fill(b); if !b.P.isEmpty { g.root.addChildNode(SCNNode(geometry: propGeo(b))) } }
    func at(_ sp: World.Spot, _ ds: Float, _ o: Float) -> SIMD3<Float> { roadPoint(Float(sp.row) * world.step + ds, o) + [0, 0.02, 0] }

    // a lorry or bus has run into the back of a small vehicle, spinning it round
    func pileup(_ sp: World.Spot, _ g: SceneGroup) {
        let lane: Float = rnd(sp, 1) < 0.6 ? -2 : 2, toward: Float = lane < 0 ? -1 : 1
        let big = [4, 5, 4, 5, 6][Int(rnd(sp, 2) * 4.99)], small = [0, 1, 2, 3, 2][Int(rnd(sp, 3) * 4.99)], kb = vKinds[big], ks = vKinds[small]
        let spin = (rnd(sp, 4) - 0.5) * 0.9 + (rnd(sp, 5) < 0.3 ? Float.pi : 0), dsBig = -(kb.len + ks.len) / 2 + 1.1
        wreck(g, sp, small, Int(rnd(sp, 6) * 20), ds: 0, o: lane + (rnd(sp, 7) - 0.5) * 0.6, yaw: spin, pitch: -0.05, roll: (rnd(sp, 8) - 0.5) * 0.3)
        wreck(g, sp, big, Int(rnd(sp, 9) * 20), ds: dsBig, o: lane + (rnd(sp, 10) - 0.5) * 0.4, yaw: (rnd(sp, 11) - 0.5) * 0.2, pitch: 0.06, lift: 0.25)
        litter(g) { b in
            b.debris(self.at(sp, dsBig / 2, lane), 5, 40, sp.seed, [[0.5, 1, 1], [1, 0.3, 0.85], [1, 0.6, 0.1], [0.9, 0.9, 1]])
            for d: Float in [26, 38] { b.twigs(self.at(sp, d * toward, lane), sp.seed + Int(d)) }   // twigs laid back down the road, where the traffic comes from
        }
        crowd(g, sp, 3 + Int(rnd(sp, 12) * 3), at: (ds: dsBig / 2, o: lane), 3...7, keep: [(dsBig - kb.len / 2, ks.len / 2, lane - 2, lane + 2)], phones: 0.6, seed: sp.seed)
        glow(g, sp, dsBig / 2, lane, 16)
        waver(g, sp, ds: toward * 18, o: lane < 0 ? -3.7 : 3.7, facing: toward < 0 ? .pi : 0)
    }
    // someone at the edge waving the traffic down
    func waver(_ g: SceneGroup, _ sp: World.Spot, ds: Float, o: Float, facing: Float) {
        let w = makeWalker(walkerColors[1]); g.root.addChildNode(w.node); put(w.node, rowOf(sp, ds), o, yaw: facing)
        let prev = g.anim
        g.anim = { t, dt in prev?(t, dt); w.armR.eulerAngles.x = CGFloat(-2.5 + 0.55 * sin(t * 7)); w.armL.eulerAngles.x = CGFloat(0.1 * sin(t * 3)) }
    }

    // a lorry, bus or tractor-trolley lying on its side, its load all over the road
    func rollover(_ sp: World.Spot, _ g: SceneGroup) {
        let lane: Float = rnd(sp, 1) < 0.6 ? -2 : 2, toward: Float = lane < 0 ? -1 : 1, k = [4, 6, 5, 4][Int(rnd(sp, 2) * 3.99)], sgn: Float = rnd(sp, 3) < 0.5 ? 1 : -1
        let kd = vKinds[k], proto = vehicleProtos[k][Int(rnd(sp, 4) * 20) % vehicleProtos[k].count], h = Float(proto.boundingBox.max.y), yaw = (rnd(sp, 5) - 0.5) * 0.3
        let node = proto.clone(); g.root.addChildNode(node)
        put(node, Float(sp.row), lane - sgn * h / 2, yaw: yaw, roll: sgn * .pi / 2, lift: kd.wid / 2)
        let c = abs(cos(yaw)), s = abs(sin(yaw))
        prop(g, sp, node, ds: 0, o: lane, hl: c * kd.len / 2 + s * h / 2, hw: s * kd.len / 2 + c * h / 2, crash: 1)
        litter(g) { b in
            for j in 0..<(kd.name == "tractor" ? 30 : 14) {   // thrown ahead of it, the way it was going
                let ds = -toward * (1 + 15 * rand01(sp.seed * 7 + j)), p = self.at(sp, ds, lane + (rand01(sp.seed * 11 + j) - 0.5) * 5.5)
                b.rot = simd_float3x3(simd_quatf(angle: rand01(sp.seed * 13 + j) * 6, axis: [0, 1, 0])); b.org = p; b.xf = true
                if kd.name == "tractor" { b.box([0, 0.06, 0], [0.07, 0.07, 2.4], [0.4, 0.95, 0.2]) }   // sugarcane
                else { let z = 0.5 + 0.5 * rand01(sp.seed * 17 + j); b.box([0, z / 2, 0], [z, z, z * 1.2], kd.name == "bus" ? [0.3, 0.2, 0.5] : neons[j % 5] * 0.8) }   // crates, or bags
                b.xf = false
            }
            for d: Float in [30, 42] { b.twigs(self.at(sp, d * toward, lane), sp.seed + Int(d)) }
        }
        crowd(g, sp, 3 + Int(rnd(sp, 6) * 3), at: (ds: 0, o: lane), 3...7, keep: [(-kd.len / 2, kd.len / 2, lane - h / 2, lane + h / 2)], phones: 0.5, seed: sp.seed)
        glow(g, sp, 0, lane, 16)
        waver(g, sp, ds: toward * 18, o: lane < 0 ? -3.7 : 3.7, facing: toward < 0 ? .pi : 0)
    }

    // a vehicle that went over the edge: nose down on the slope below the road. Returns false if this stretch has no drop beside it.
    func cliffWreck(_ sp: World.Spot, _ g: SceneGroup) -> Bool {
        world.ensure(sp.row + 6)
        let p = world.path[sp.row], md = terrainMode(p), side: Float = md.l < md.r ? -1 : 1
        guard min(md.l, md.r) < -0.5 else { return false }
        let o = side * (5.8 + 1.4 * rnd(sp, 1)), k = [2, 3, 1, 2, 4][Int(rnd(sp, 2) * 4.99)], lift = lifted(Float(sp.row), o)
        wreck(g, sp, k, Int(rnd(sp, 3) * 20), ds: 0, o: o, yaw: -side * (.pi / 2 + (rnd(sp, 4) - 0.5) * 0.7), pitch: -0.4, roll: side * 0.15, lift: lift + 0.45, free: true)
        litter(g) { b in
            for d: Float in [-22, 22] { b.twigs(self.at(sp, d, side * 3.3), sp.seed + Int(d)) }
            b.debris(self.at(sp, 0, side * 4.4), 3, 14, sp.seed, [[1, 0.3, 0.85], [0.5, 1, 1], [0.9, 0.9, 1]])
        }
        crowd(g, sp, 2 + Int(rnd(sp, 5) * 2.9), at: (ds: 0, o: side * 4.6), 1.5...3.5, keep: [(-3, 3, min(side * 5, side * 8), max(side * 5, side * 8))], phones: 0.5, seed: sp.seed)
        glow(g, sp, 0, side * 6.5, 12)
        return true
    }

    // a lorry broken down at the roadside with its hazards on, a tyre off, twigs laid out behind it
    func breakdown(_ sp: World.Spot, _ g: SceneGroup) {
        let lane: Float = rnd(sp, 1) < 0.6 ? -2 : 2, toward: Float = lane < 0 ? -1 : 1, k = [4, 5, 4, 6, 2][Int(rnd(sp, 2) * 4.99)], kd = vKinds[k]
        wreck(g, sp, k, Int(rnd(sp, 3) * 20), ds: 0, o: lane + toward * 0.35, yaw: (rnd(sp, 4) - 0.5) * 0.16 + (rnd(sp, 5) < 0.2 ? Float.pi : 0))
        litter(g) { b in
            for d: Float in [20, 34, 48] { b.twigs(self.at(sp, d * toward, lane), sp.seed + Int(d)) }
            b.wheel(self.at(sp, kd.len / 2 + 2, lane * 1.7) + [0, 0.5, 0], 0.5, 0.3, [0.015, 0.015, 0.03], [1, 0.72, 0.02])
        }
        crowd(g, sp, 2 + Int(rnd(sp, 6) * 2.9), at: (ds: kd.len / 2 + 1, o: lane), 3...6, keep: [(-kd.len / 2, kd.len / 2, lane - 1.6, lane + 1.6)], phones: 0.2, seed: sp.seed)
        glow(g, sp, 0, lane, 14)
    }

    // two vehicles stopped nose to tail after a scrape, their drivers out and fighting between them, a crowd round them filming it
    func fight(_ sp: World.Spot, _ g: SceneGroup) {
        let lane: Float = rnd(sp, 1) < 0.65 ? -2 : 2
        let k1 = [3, 2, 5, 3][Int(rnd(sp, 2) * 3.99)], k2 = [1, 2, 0, 1][Int(rnd(sp, 3) * 3.99)], y1 = 0.2 + 0.15 * rnd(sp, 4), y2 = -(0.25 + 0.2 * rnd(sp, 5))
        let d1 = -(vKinds[k1].len / 2 + 1.0), d2 = vKinds[k2].len / 2 + 1.1
        wreck(g, sp, k1, Int(rnd(sp, 6) * 20), ds: d1, o: lane - 0.4, yaw: y1)
        wreck(g, sp, k2, Int(rnd(sp, 7) * 20), ds: d2, o: lane + 0.7, yaw: y2)
        // the fighters, and one trying to pull them apart: real, jointed figures so their arms can fly
        let figs = SCNNode(); g.root.addChildNode(figs)
        let spots: [(ds: Float, o: Float, yaw: Float)] = [(0.1, lane - 0.4, -.pi / 2), (0.3, lane + 0.5, .pi / 2), (-0.6, lane + 0.05, .pi / 2 - 0.5)]
        let ws = spots.enumerated().map { (k, s) -> Walker in
            let w = makeWalker(walkerColors[k % 3]); figs.addChildNode(w.node); put(w.node, rowOf(sp, s.ds), s.o, yaw: s.yaw); return w }
        prop(g, sp, figs, ds: 0, o: lane + 0.05, hl: 1.0, hw: 1.0, crash: 0.5)
        let bases = ws.map { $0.node.simdPosition }
        g.anim = { t, dt in
            let tick = Int(t * 16)
            for (k, w) in ws.enumerated() {
                let ph = t * 5.6 + Float(k) * 2.1, fwd = w.node.simdWorldTransform.columns.2   // its +z in the world
                var lunge: Float = 0
                if k < 2 {
                    let a = pow(max(0, sin(ph)), 2), b = pow(max(0, sin(ph + 2.2)), 2)
                    w.armR.eulerAngles.x = CGFloat(-1.5 * a); w.armL.eulerAngles.x = CGFloat(-1.3 * b)
                    let u = (t / 3.1 + Float(k) * 0.47).truncatingRemainder(dividingBy: 1)
                    lunge = 0.12 * a - 0.5 * smooth(0, 0.05, u) * (1 - smooth(0.05, 0.22, u))   // a step in with each punch, and now and then a stagger back
                } else { w.armR.eulerAngles.x = -1.25; w.armL.eulerAngles.x = CGFloat(-1.1 + 0.25 * sin(ph)) }   // pulling at them
                w.node.simdPosition = bases[k] + SIMD3<Float>(fwd.x, 0, fwd.z) * lunge + [0, 0.03 * sin(ph * 2), 0]
                let torn = rand01(tick &* 7 &+ k &* 13) < 0.03 + 0.5 * self.beatFx   // the same glitch tearing as the walkers, on the beat
                w.torso.position.x = torn ? CGFloat(rand01(tick &+ k &* 3) - 0.5) * 0.5 : 0; w.head.position.x = torn ? CGFloat(rand01(tick &+ k &* 5) - 0.5) * -0.45 : 0
            }
        }
        litter(g) { b in b.debris(self.at(sp, 0, lane), 2.5, 10, sp.seed, [[0.5, 1, 1], [1, 0.6, 0.1]]) }
        crowd(g, sp, 7 + Int(rnd(sp, 8) * 4), at: (ds: 0.2, o: lane), 3.5...8, keep: [(d1 - vKinds[k1].len / 2, d1 + vKinds[k1].len / 2, lane - 1.8, lane + 1.4), (d2 - vKinds[k2].len / 2, d2 + vKinds[k2].len / 2, lane - 1.4, lane + 2.4)], phones: 0.6, seed: sp.seed)
        glow(g, sp, 0.2, lane, 16, craterGlowMat)
    }

    // cows standing or lying in the road, chewing, quite unbothered
    func cows(_ sp: World.Spot, _ g: SceneGroup) {
        let n = 1 + Int(rnd(sp, 1) * 2.99), lane: Float = [-2, 0, 2][Int(rnd(sp, 2) * 2.99)]
        var herd: [Animal] = []
        for k in 0..<n {
            let ds = (Float(k) - Float(n - 1) / 2) * 3.6 + (rnd(sp, 10 + k) - 0.5) * 2, o = lane + (rnd(sp, 20 + k) - 0.5) * (lane == 0 ? 1.4 : 1.8)
            let across = rnd(sp, 40 + k) < 0.4, yaw = (across ? (rnd(sp, 41 + k) < 0.5 ? Float.pi / 2 : -Float.pi / 2) : (rnd(sp, 42 + k) < 0.5 ? 0 : Float.pi)) + (rnd(sp, 43 + k) - 0.5) * 0.4
            let a = makeCow(Int(rnd(sp, 50 + k) * 4)); lieDown(a, rnd(sp, 30 + k) < 0.4, 0.42)
            g.root.addChildNode(a.node); put(a.node, rowOf(sp, ds), o, yaw: yaw)
            let c = abs(cos(yaw)), s = abs(sin(yaw))
            prop(g, sp, a.node, ds: ds, o: o, hl: c * 1.05 + s * 0.4, hw: s * 1.05 + c * 0.4, crash: 0.85)
            herd.append(a)
        }
        g.anim = { t, dt in for (k, a) in herd.enumerated() { a.tail.eulerAngles.z = CGFloat(0.4 * sin(t * 1.6 + Float(k) * 2)); a.head.eulerAngles.x = CGFloat(0.12 + 0.1 * sin(t * 0.9 + Float(k))) } }
        glow(g, sp, 0, lane, 9, craterGlowMat)
    }

    // a herd crossing the road with a herder behind, back and forth
    func herd(_ sp: World.Spot, _ g: SceneGroup) {
        let n = 3 + Int(rnd(sp, 1) * 2.99), base = Float(sp.row) * world.step
        var cows: [(a: Animal, ds: Float, ph: Float)] = []
        for k in 0..<n {
            let a = makeCow(Int(rnd(sp, 50 + k) * 4)), ds = (Float(k) - Float(n - 1) / 2) * 2.8 + (rnd(sp, 10 + k) - 0.5) * 1.2, ph = rnd(sp, 2) + (rnd(sp, 20 + k) - 0.5) * 0.05
            g.root.addChildNode(a.node); prop(g, sp, a.node, ds: ds, o: 0, hl: 0.4, hw: 1.05, crash: 0.85, role: 2); cows.append((a, ds, ph))
        }
        let herder = makeWalker(walkerColors[1]); g.root.addChildNode(herder.node); prop(g, sp, herder.node, ds: 0, o: 0, hl: 0.3, hw: 0.3, crash: 0.5, role: 2)
        var wait = [Float](repeating: 0, count: n + 1)   // how long each has stood waiting for a vehicle to get out of its way
        g.anim = { [unowned self] t, dt in
            for (k, c) in cows.enumerated() {
                var p = herdPose(t - wait[k], c.ph)
                if !self.roomFor(base + c.ds, p.o, 0.4, 1.05) { wait[k] += dt; p = herdPose(t - wait[k], c.ph) }
                let row = self.rowOf(sp, c.ds)
                self.put(c.a.node, row, p.o, yaw: -p.face * .pi / 2, lift: self.lifted(row, p.o)); self.setActor(c.a.node, base + c.ds, p.o)
                gait(c.a, t * 5 + Float(k), p.moving ? 0.5 : 0); c.a.head.eulerAngles.x = CGFloat(p.moving ? 0.05 : 0.5 + 0.1 * sin(t + Float(k)))   // grazing when it stops
                c.a.tail.eulerAngles.z = CGFloat(0.4 * sin(t * 1.6 + Float(k) * 2))
            }
            var p = herdPose(t - wait[n], cows[0].ph - 0.045)   // the herder, a few steps behind
            if !self.roomFor(base + 0.5, p.o, 0.3, 0.3) { wait[n] += dt; p = herdPose(t - wait[n], cows[0].ph - 0.045) }
            let row = self.rowOf(sp, 0.5)
            self.put(herder.node, row, p.o, yaw: -p.face * .pi / 2, lift: self.lifted(row, p.o)); self.setActor(herder.node, base + 0.5, p.o)
            let swing = CGFloat(sin(t * 6) * (p.moving ? 0.6 : 0.03)); herder.legL.eulerAngles.x = swing; herder.legR.eulerAngles.x = -swing; herder.armL.eulerAngles.x = -swing; herder.armR.eulerAngles.x = -1.3   // a stick held out
        }
        glow(g, sp, 0, 0, 14, craterGlowMat)
    }

    // stray dogs: asleep in the road, or loitering at the edge; they get up and run for the verge if you come at them
    func dogs(_ sp: World.Spot, _ g: SceneGroup) {
        let n = 1 + Int(rnd(sp, 1) * 2.4), base = Float(sp.row) * world.step
        var pack: [(a: Animal, ds: Float, o: Float, sleeping: Bool, up: Float)] = []
        for k in 0..<n {
            let a = makeDog(Int(rnd(sp, 50 + k) * 3)), sleeping = rnd(sp, 30 + k) < 0.55, ds = (Float(k) - Float(n - 1) / 2) * 2.4 + (rnd(sp, 10 + k) - 0.5) * 2
            let o = sleeping ? [-2, 0, 2][Int(rnd(sp, 20 + k) * 2.99)] + (rnd(sp, 25 + k) - 0.5) : (rnd(sp, 26 + k) < 0.5 ? -4.9 : 4.9)
            g.root.addChildNode(a.node); lieDown(a, sleeping, 0.3)
            prop(g, sp, a.node, ds: ds, o: o, hl: 0.5, hw: 0.22, crash: 0.12, role: 2)
            pack.append((a, ds, o, sleeping, 0))
        }
        var state = pack.map { ($0.o, $0.sleeping, Float(0), Float(0)) }   // lateral offset, asleep, seconds since it woke, which way it faces
        g.anim = { [unowned self] t, dt in
            let me = self.roadPos()
            for (k, d) in pack.enumerated() {
                var (o, asleep, awake, face) = state[k]
                let dist = base + d.ds - me.s, inPath = abs(o - me.o) < 2.4
                if face != 0 || (inPath && dist > -4 && dist < 30 && abs(o) < 4.6) {   // you are coming at it: up, a moment to think, then off for the nearer verge, and it does not stop till it is there
                    if asleep { asleep = false; lieDown(d.a, false, 0.3); awake = 0 }
                    awake += dt
                    if face == 0 && awake > 0.3 { face = (o > me.o || (o == me.o && o > 0)) ? 1 : -1 }
                    if face != 0 && abs(o) < 5.15 && self.roomFor(base + d.ds, o + face * 6 * dt, 0.5, 0.22) { o += face * 6 * dt; o = max(-5.2, min(5.2, o)) }
                }
                let moving = !asleep && face != 0 && abs(o) < 5.15
                let row = self.rowOf(sp, d.ds)
                self.put(d.a.node, row, o, yaw: moving || face != 0 ? -face * .pi / 2 : (k % 2 == 0 ? 0.6 : -0.6), lift: self.lifted(row, o))
                self.setActor(d.a.node, base + d.ds, o)
                if moving { gait(d.a, t * 16 + Float(k), 0.9); d.a.rig.position.y = CGFloat(0.04 * abs(sin(t * 16))) } else { gait(d.a, 0, 0); d.a.rig.position.y = asleep ? -0.3 : 0 }
                d.a.tail.eulerAngles.z = CGFloat(asleep ? 0 : 0.5 * sin(t * 9 + Float(k))); d.a.head.eulerAngles.x = CGFloat(asleep ? 0.5 : 0.1 * sin(t * 2 + Float(k)))
                state[k] = (o, asleep, awake, face)
            }
        }
    }

    // elephants: a tusker, sometimes with a calf beside it, standing half on the verge and half in a lane: ears fanning, trunk swinging. Nothing moves them.
    func elephants(_ sp: World.Spot, _ g: SceneGroup) {
        let side: Float = rnd(sp, 1) < 0.5 ? -1 : 1, n = rnd(sp, 2) < 0.45 ? 2 : 1
        var herd: [Jumbo] = []
        for k in 0..<n {
            let calf = k == 1, sc: Float = calf ? 0.55 : 1, ds: Float = calf ? 3.6 : 0, o = side * (calf ? 4.5 : 3.5)
            let yaw = side * (Float.pi / 2 - 0.45) + (rnd(sp, 40 + k) - 0.5) * 0.4   // facing the road, a little along it
            let j = makeElephant(Int(rnd(sp, 50 + k) * 6))
            j.a.node.scale = SCNVector3(CGFloat(sc), CGFloat(sc), CGFloat(sc))
            g.root.addChildNode(j.a.node); put(j.a.node, rowOf(sp, ds), o, yaw: yaw, lift: lifted(rowOf(sp, ds), o))
            let c = abs(cos(yaw)), s = abs(sin(yaw))
            prop(g, sp, j.a.node, ds: ds, o: o, hl: (c * 1.9 + s * 0.9) * sc, hw: (s * 1.9 + c * 0.9) * sc, crash: calf ? 0.7 : 1)
            herd.append(j)
        }
        g.anim = { t, dt in
            for (k, e) in herd.enumerated() {
                let f = Float(k) * 1.7
                e.earL.eulerAngles.y = CGFloat(0.3 + 0.3 * sin(t * 1.3 + f)); e.earR.eulerAngles.y = CGFloat(-0.3 - 0.3 * sin(t * 1.3 + f + 0.4))
                e.trunk.eulerAngles.x = CGFloat(0.12 * sin(t * 0.8 + f)); e.trunk.eulerAngles.z = CGFloat(0.18 * sin(t * 0.55 + f))
                e.a.tail.eulerAngles.z = CGFloat(0.35 * sin(t * 1.9 + f)); e.a.head.eulerAngles.x = CGFloat(0.05 * sin(t * 0.6 + f))
            }
        }
        glow(g, sp, 0, side * 2.6, 13, craterGlowMat)
    }

    func roadPos() -> (s: Float, o: Float) {
        let p = world.path[hint]
        return (Float(hint) * world.step + (x - p.x) * sin(p.th) + (z - p.z) * cos(p.th), -(x - p.x) * cos(p.th) + (z - p.z) * sin(p.th))
    }

    func buildScene(_ sp: World.Spot) {
        let a = Float(sp.row) * world.step
        traffic.removeAll { c in if c.role == 0 && abs(c.s - a) < 40 { c.node.removeFromParentNode(); return true }; return false }   // nobody is already standing where it goes
        let g = SceneGroup(); sceneRoot.addChildNode(g.root); scenes[sp.row] = g
        switch sp.kind {
        case 0: pileup(sp, g)
        case 1: rollover(sp, g)
        case 2: if !cliffWreck(sp, g) { pileup(sp, g) }
        case 3: breakdown(sp, g)
        case 4: fight(sp, g)
        case 5: cows(sp, g)
        case 6: herd(sp, g)
        case 7: dogs(sp, g)
        default: elephants(sp, g)
        }
        if debug { print("SCENE \(sceneNames[sp.kind]) at row \(sp.row)"); fflush(stdout) }
    }
    func despawnScene(_ row: Int) {
        guard let g = scenes[row] else { return }
        g.root.removeFromParentNode(); scenes[row] = nil
        traffic.removeAll { c in if c.role > 0 && c.owner == row { c.node.removeFromParentNode(); return true }; return false }
    }
    func clearScenes() { for r in Array(scenes.keys) { despawnScene(r) } }

    func updateScenes(_ t: Double, _ dt: Float) {
        let lo = hint - 30, hi = hint + 290   // a scene appears about 580 m ahead, where the traffic does
        if sceneTick % 10 == 0 {
            building: for b in max(0, lo / 150 - 1)...max(0, hi / 150 + 1) { for sp in world.spots(b) where scenes[sp.row] == nil && sp.row >= lo && sp.row <= hi { buildScene(sp); break building } }   // one a time, so no frame has to build two
            for r in Array(scenes.keys) where r < lo - 40 || r > hi + 60 { despawnScene(r) }
        }
        sceneTick &+= 1
        for (r, g) in scenes where abs(r - hint) < 150 { g.anim?(Float(t), dt) }
    }
}

// MARK: - App
final class AppDel: NSObject, NSApplicationDelegate {
    @objc func openSettings() { toggleSettings() }
    func applicationDidBecomeActive(_ n: Notification) { capture(true) }
    func applicationDidResignActive(_ n: Notification) { capture(false); input.boost = false }   // Shift let go in another app never reaches us
    func applicationWillTerminate(_ n: Notification) { capture(false) }
    func applicationShouldTerminateAfterLastWindowClosed(_ s: NSApplication) -> Bool { true }
}

if flags.contains("--roadinfo") {   // test aid: the segments of this seed's road (use with --seed=N), with the row each starts at
    let w = World(); w.ensure(3000)
    for g in w.segs where g.s0 < 6000 {
        let r = Int(g.s0 / 2)
        print("row \(r)\t\(g.dir == 0 ? "leg    " : "hairpin")\tlen \(Int(g.len)) m\tsigma \(Int(g.sigma))\talt \(Int(w.path[r].y)) m\(g.dir == 0 && g.wig > 0.1 ? (g.ridge > 0 ? "\t(skyway)" : "\t(pass, bendy)") : "")")
    }
    for s in w.strs where s.a < 3000 { print("row \(s.a)-\(s.b)\t\(["", "tunnel ", "gallery", "bridge "][s.kind])\t\((s.b - s.a) * 2) m\talt \(Int(w.path[s.a].y)) m\(s.kind == 3 ? "\ttowers \(w.bridges.first { $0.a == s.a }!.towers)" : "")") }
    for l in w.plines where l.a < 3000 { print("row \(l.a)-\(l.b)\tpower line, \(l.side < 0 ? "left" : "right") side, \((l.b - l.a) / 50 + 1) pylons") }
    for b in 0..<20 { for sp in w.spots(b) { print("row \(sp.row)\tscene: \(sceneNames[sp.kind])") } }
    print("PASS signs at rows \(w.summits.filter { $0 < 3000 }), km posts at rows \((0..<3000).filter { w.kmPostAt($0) })")
    for h in w.hairpins.prefix(12) { print("hairpin #\(h.no + 1) at row \(h.row) turns \(h.dir > 0 ? "left" : "right")") }
    print("gates at rows \((0..<3000).filter { w.gateAt($0) })")
    if flags.contains("--dump") { for i in stride(from: 0, to: 3000, by: 4) { let q = w.path[i]; print("p \(q.x) \(q.z) \(q.y) \(q.sigma)") } }
    exit(0)
}
if flags.contains("--overlaptest") {   // do the zig-zag legs ever run into each other? (the terrain is +-40 m wide, so legs < 70 m apart would collide)
    var broken = 0, worst: Float = 999, info = ""
    for seed in 1...200 {
        worldSeed = seed; road = RoadShape()
        let w = World(); w.ensure(2500)   // 5 km
        var grid: [Int64: [Int]] = [:]
        func key(_ x: Float, _ z: Float) -> Int64 { Int64(Int(floor(x / 50))) &* 100_000 &+ Int64(Int(floor(z / 50))) }
        var closest: Float = 999
        for i in 0..<2500 {
            let p = w.path[i]
            for dx in -1...1 { for dz in -1...1 {
                for j in grid[key(p.x + Float(dx) * 50, p.z + Float(dz) * 50)] ?? [] where i - j > 100 {
                    let q = w.path[j], d = ((p.x - q.x) * (p.x - q.x) + (p.z - q.z) * (p.z - q.z)).squareRoot()
                    if d < closest { closest = d; if d < worst { info = "seed \(seed) rows \(j) and \(i): " + [j, i].map { r in let g = w.segs.first { $0.s0 + $0.len > Float(r) * 2 }!; return "[\(g.dir == 0 ? "leg" : "hairpin R\(Int(g.R))") sigma \(Int(g.sigma)) wig \(g.wig) from s=\(Int(g.s0)) len \(Int(g.len))]" }.joined(separator: " vs ") } }
                }
            } }
            grid[key(p.x, p.z), default: []].append(i)
        }
        if closest < 70 { broken += 1 }
        worst = min(worst, closest)
    }
    print("overlaptest: \(broken) of 200 random roads run to within 70 m of an earlier stretch in their first 5 km (closest ever \(Int(worst)) m) -> \(broken == 0 ? "PASS" : "FAIL")\n  worst pair: \(info)")
    exit(broken == 0 ? 0 : 1)
}
if flags.contains("--headtest") {   // the smoother must be calm: no jitter, no snap, no overshoot, no runaway, and it recentres by itself
    var ok = true
    func check(_ name: String, _ pass: Bool, _ detail: String) { ok = ok && pass; print("\(pass ? "ok  " : "FAIL") \(name): \(detail)") }
    var ch = HeadChannel(), t: Float = 0, worst: Float = 0
    var g = SystemRandomNumberGenerator()
    while t < 10 { let o = ch.feed(Float.random(in: -0.012...0.012, using: &g), present: true, dt: 1.0 / 30, dead: 0.02, gain: 0.8, limit: 0.2, maxRate: 0.5); worst = max(worst, abs(o)); t += 1.0 / 30 }
    check("tracker jitter of +-0.7 degrees", worst < 0.002, String(format: "output never above %.4f rad", worst))
    ch = HeadChannel(); t = 0; var out: Float = 0, prev: Float = 0, maxRate: Float = 0, overshoot = false, t63: Float = -1
    while t < 8 {
        let raw: Float = t < 3 ? 0 : 0.2                      // sit still for 3 s, then turn your head 11 degrees right and hold
        out = ch.feed(raw, present: true, dt: 1.0 / 30, dead: 0.02, gain: 0.8, limit: 0.2, maxRate: 0.5)
        maxRate = max(maxRate, abs(out - prev) * 30); prev = out
        if out > 0.2 * tanh(0.8 * 0.18 / 0.2) * 1.001 { overshoot = true }
        if t63 < 0 && out > 0.63 * 0.2 * tanh(0.8 * 0.18 / 0.2) { t63 = t - 3 }
        t += 1.0 / 30
    }
    check("turning 11 degrees and holding", !overshoot && maxRate <= 0.5 + 0.01 && t63 > 0.3, String(format: "reaches 63%% after %.2f s, peak speed %.2f rad/s, overshoot: %@", t63, maxRate, overshoot ? "yes" : "none"))
    ch = HeadChannel(); t = 0; var late: Float = 0
    while t < 70 { out = ch.feed(0.2, present: true, dt: 1.0 / 30, dead: 0.02, gain: 0.8, limit: 0.2, maxRate: 0.5); if t > 60 { late = max(late, abs(out)) }; t += 1.0 / 30 }
    check("holding one posture for a minute", late < 0.02, String(format: "view drifts back to centre (%.3f rad)", late))
    ch = HeadChannel(); t = 0; var peakBefore: Float = 0, after: Float = 1
    while t < 12 {
        let present = !(t >= 6 && t < 9.5)                    // your face leaves the camera for 3.5 s
        out = ch.feed(t < 3 ? 0 : 0.2, present: present, dt: 1.0 / 30, dead: 0.02, gain: 0.8, limit: 0.2, maxRate: 0.5)
        if t < 6 { peakBefore = max(peakBefore, out) }
        if t > 9 && t < 9.5 { after = abs(out) }
        t += 1.0 / 30
    }
    check("face lost for 3.5 s", peakBefore > 0.05 && after < 0.02, String(format: "was %.3f rad, back to %.3f rad", peakBefore, after))
    exit(ok ? 0 : 1)
}
if flags.contains("--eqtest") {   // synthetic Indian-style music: kick and dhol, tabla, hi-hats, a held drone. Every hit must register, quickly, and a drone never
    var ok = true
    func check(_ name: String, _ pass: Bool, _ detail: String) { ok = ok && pass; print("\(pass ? "ok  " : "FAIL") \(name): \(detail)") }
    let sr: Float = 48000
    var rng: UInt32 = 2463534242
    func noise() -> Float { rng = rng &* 1664525 &+ 1013904223; return Float(rng >> 8) / Float(1 << 24) * 2 - 1 }
    // run `secs` of a signal through a fresh listener in 5 ms steps; returns when each group's flash rose past 0.34 (low, mid, high), and the last spectrum
    func run(_ secs: Float, _ gen: (Float) -> Float) -> (low: [Float], mid: [Float], high: [Float], spec: [Float]) {
        let lis = MusicListener(enabled: false); lis.source = .system; lis.state = .on
        var out = (low: [Float](), mid: [Float](), high: [Float](), spec: [Float]())
        var seen = [0, 0, 0], buf = [Float](repeating: 0, count: 240), t: Float = 0
        while t < secs {
            for i in 0..<240 { buf[i] = gen(t + Float(i) / sr) }
            buf.withUnsafeBufferPointer { lis.process($0.baseAddress!, 240, 1, sr, gate: false) }
            t += 240 / sr
            if lis.hitsLow > seen[0] { seen[0] = lis.hitsLow; out.low.append(t) }
            if lis.hitsMid > seen[1] { seen[1] = lis.hitsMid; out.mid.append(t) }
            if lis.hitsHigh > seen[2] { seen[2] = lis.hitsHigh; out.high.append(t) }
        }
        out.spec = (0..<16).map { lis.spec[$0] }
        return out
    }
    // how many of the onsets (after a 2 s warm-up) were answered within `window`, how late (median), and how many flashes had no onset behind them
    func score(_ onsets: [Float], _ hits: [Float], window: Float) -> (found: Int, total: Int, median: Float, strays: Int) {
        let on = onsets.filter { $0 > 2 }
        var delays: [Float] = [], used = Set<Int>()
        for o in on { if let k = hits.indices.first(where: { hits[$0] >= o && hits[$0] - o < window && !used.contains($0) }) { used.insert(k); delays.append(hits[k] - o) } }
        let strays = hits.filter { h in h > 2 && !on.contains { h >= $0 && h - $0 < 0.12 } }.count
        return (delays.count, on.count, delays.isEmpty ? 9 : delays.sorted()[delays.count / 2], strays)
    }
    func hat(_ t: Float, _ every: Float, _ amp: (Int) -> Float) -> Float {   // short bursts of treble noise
        let k = Int(t / every), u = t - Float(k) * every
        return t < 1 ? 0 : noise() * amp(k) * exp(-u / 0.012) * (u < 0.04 ? 1 : 0)
    }
    var hatLP: Float = 0
    func bright(_ x: Float) -> Float { hatLP += 0.35 * (x - hatLP); return x - hatLP }   // keep only the top end of the noise
    // 1. kicks: 60 Hz, every 0.5 s from 1 s, over a quiet bed
    let kicks = (0..<38).map { 1 + Float($0) * 0.5 }
    var r = run(20) { t in (t < 1 ? 0 : 0.8 * min(1, (t - 1).truncatingRemainder(dividingBy: 0.5) / 0.003) * exp(-((t - 1).truncatingRemainder(dividingBy: 0.5)) / 0.06) * sin(2 * .pi * 60 * (t - 1).truncatingRemainder(dividingBy: 0.5))) + 0.004 * noise() }
    var sc = score(kicks, r.low, window: 0.06)
    check("kicks every half second", sc.found >= sc.total - 1 && sc.strays <= 2 && r.high.filter { $0 > 2 }.count <= 2, "\(sc.found) of \(sc.total) in the bass, median \(Int(sc.median * 1000)) ms late, \(sc.strays) strays, \(r.high.count) in the treble")
    let kickLate = sc.median
    // 2. hi-hats: sixteenth notes every 130 ms, every fourth one accented, over a held bass note
    let hats = (8..<138).map { Float($0) * 0.13 }   // the bursts start on every multiple of 130 ms, from 1.04 s
    r = run(18) { t in hat(t, 0.13) { $0 % 4 == 0 ? 0.5 : 0.22 } * 1 + 0.15 * sin(2 * .pi * 55 * t) }   // (the noise is white; the bank's top bands pick the highs out of it)
    sc = score(hats, r.high, window: 0.05)
    check("hi-hats in sixteenth notes", Float(sc.found) >= 0.85 * Float(sc.total) && sc.strays <= 4, "\(sc.found) of \(sc.total) in the treble, median \(Int(sc.median * 1000)) ms late, \(sc.strays) strays")
    let hatLate = sc.median
    // 3. tabla: 350 Hz tones with a snappy decay, every 190 ms
    let tabla = (0..<90).map { 1 + Float($0) * 0.19 }
    r = run(18) { t in t < 1 ? 0 : 0.5 * exp(-((t - 1).truncatingRemainder(dividingBy: 0.19)) / 0.05) * (sin(2 * .pi * 350 * t) + 0.5 * sin(2 * .pi * 700 * t)) }
    sc = score(tabla, r.mid, window: 0.05)
    check("tabla strokes every 190 ms", Float(sc.found) >= 0.85 * Float(sc.total) && sc.strays <= 4, "\(sc.found) of \(sc.total) in the mids, median \(Int(sc.median * 1000)) ms late, \(sc.strays) strays")
    // 4. a held drone and a steady bed: no hits at all once it has settled
    r = run(16) { t in 0.25 * (sin(2 * .pi * 220 * t) + 0.7 * sin(2 * .pi * 330 * t) + 0.4 * sin(2 * .pi * 1000 * t)) + 0.05 * noise() }
    let drone = (r.low + r.mid + r.high).filter { $0 > 3 }.count
    check("a held drone and a steady bed", drone == 0, "\(drone) flashes after it settled")
    // 5. the spectrum: 1 kHz is band 8 (1.01 kHz); the bands two steps away must be clearly lower
    r = run(2) { t in 0.4 * sin(2 * .pi * 1000 * t) }
    let peak = r.spec.indices.max { r.spec[$0] < r.spec[$1] }!
    check("the spectrum finds a 1 kHz tone", peak == 8 && r.spec[6] < r.spec[8] - 0.25 && r.spec[10] < r.spec[8] - 0.25, "loudest band \(peak), two bands down \(String(format: "%.2f", r.spec[6])) and up \(String(format: "%.2f", r.spec[10])) against \(String(format: "%.2f", r.spec[8]))")
    // 6. the delay inside the analyser (the audio takes longer than this to reach the game at all)
    check("a hit shows within a few milliseconds", kickLate <= 0.045 && hatLate <= 0.03, "kick \(Int(kickLate * 1000)) ms, hi-hat \(Int(hatLate * 1000)) ms (5 ms steps)")
    // 7. what it costs: ten seconds of music through the filter bank and the detectors, against the ten seconds it takes to play
    let tc = ProcessInfo.processInfo.systemUptime
    _ = run(10) { t in fakeMusicSample(t) }
    let used = (ProcessInfo.processInfo.systemUptime - tc) / 10
    check("the analyser is light", used < 0.05, String(format: "%.1f%% of one core, in this test (which also builds the test signal)", used * 100))
    // 8. silence
    r = run(4) { _ in 0 }
    check("silence", (r.low + r.mid + r.high).isEmpty && r.spec.allSatisfy { $0 == 0 }, "no flashes, flat spectrum")
    _ = bright
    exit(ok ? 0 : 1)
}
if flags.contains("--auroratest") {   // the northern lights' levels: a kick lifts the lows only, hats the highs only, silence nothing; quick up, slow down
    var ok = true
    func check(_ name: String, _ pass: Bool, _ detail: String) { ok = ok && pass; print("\(pass ? "ok  " : "FAIL") \(name): \(detail)") }
    func hit(_ r: ClosedRange<Int>, _ flash: SIMD3<Float>) -> SIMD3<Float> { auroraWant({ r.contains($0) ? 0.9 : 0.05 }, flash) }
    let kick = hit(0...3, [1, 0, 0]), hat = hit(11...15, [0, 0, 1]), none = auroraWant({ _ in 0 }, [0, 0, 0])
    check("a kick lifts the lows and little else", kick.x > 0.9 && kick.y < 0.05 && kick.z < 0.05, "\(kick)")
    check("hats lift the highs and little else", hat.z > 0.9 && hat.x < 0.05 && hat.y < 0.05, "\(hat)")
    check("silence lights nothing", none == [0, 0, 0], "\(none)")
    var lv = SIMD3<Float>(0, 0, 0)
    for _ in 0..<4 { lv = auroraStep(lv, [1, 1, 1], 1 / 60) }
    check("it comes up fast", lv.x > 0.55, String(format: "%.2f after 67 ms of a hit", lv.x))
    let peak = lv.x
    for _ in 0..<30 { lv = auroraStep(lv, [0, 0, 0], 1 / 60) }
    check("and goes down slowly", lv.x > 0.2 * peak && lv.x < 0.5 * peak, String(format: "%.2f of %.2f after half a second of quiet", lv.x, peak))
    exit(ok ? 0 : 1)
}
if flags.contains("--rumbletest") {   // the rumble strip: silent off it, a growl that fills the speed's pitch on it, loud enough, never clipping, and the rear axle adds to the front
    var ok = true
    func check(_ name: String, _ pass: Bool, _ detail: String) { ok = ok && pass; print("\(pass ? "ok  " : "FAIL") \(name): \(detail)") }
    let sr: Float = 48000
    func render(_ rate: Float, _ front: Float, _ rear: Float, _ seconds: Float = 1) -> [Float] {
        var r = RumbleSynth(sr: sr); return (0..<Int(sr * seconds)).map { _ in r.next(rate: rate, front: front, rear: rear) }
    }
    func rms(_ a: ArraySlice<Float>) -> Float { (a.reduce(0) { $0 + $1 * $1 } / Float(max(a.count, 1))).squareRoot() }
    func power(_ a: [Float], _ f: Float) -> Float {   // Goertzel: how much of the signal is at f Hz
        var re: Float = 0, im: Float = 0
        for (n, x) in a.enumerated() { let w = 2 * Float.pi * f * Float(n) / sr; re += x * cos(w); im += x * sin(w) }
        return (re * re + im * im).squareRoot() / Float(a.count)
    }
    check("off the strip it is silent", render(60, 0, 0).allSatisfy { $0 == 0 }, "all samples zero")
    for (v, name) in [(8, "29 km/h"), (20, "72 km/h"), (36, "130 km/h")] as [(Float, String)] {
        let rate = v / 0.3, a = render(rate, 1, 0.8, 1.5), body = a[Int(sr * 0.5)...]
        let fine = body.allSatisfy { $0.isFinite && abs($0) < 1.2 }, level = rms(body)
        check("\(name): \(Int(rate)) grooves a second", fine && level > 0.04 && level < 0.5, String(format: "rms %.3f, peak %.2f", level, body.map { abs($0) }.max() ?? 0))
        let tone = power(Array(body), rate), off = [0.63, 1.37].map { power(Array(body), rate * Float($0)) }.max() ?? 0
        check("\(name): the pitch is the speed", tone > off * 1.5, String(format: "%.0f Hz stands %.1f× over its neighbours", rate, tone / max(off, 1e-6)))
    }
    let gains = [26, 40, 66, 90, 119, 150].map { (r: Float) in rms(render(r, 1, 0.8)[Int(sr * 0.3)...]) / rms(render(r, 1, 0)[Int(sr * 0.3)...]) }   // the two axles' pulses add or half cancel, by speed
    check("the rear axle makes it louder, on average", gains.reduce(0, +) / Float(gains.count) > 1.15 && gains.allSatisfy { $0 > 0.9 }, gains.map { String(format: "%.2f×", $0) }.joined(separator: " "))
    exit(ok ? 0 : 1)
}
if flags.contains("--hapticlimit") {   // the governor: bursts play in full, a sustained stream is thinned to one a second, and an hour of non-stop rumbling stays under 3,610 bumps
    var ok = true
    func check(_ name: String, _ pass: Bool, _ detail: String) { ok = ok && pass; print("\(pass ? "ok  " : "FAIL") \(name): \(detail)") }
    var g = HapticGovernor()
    let crash = g.allow(3, at: 100), landing = g.allow(2, at: 100.2)
    check("a crash (3 bumps) then a landing (2) straight after", crash == 3 && landing == 2, "played \(crash) + \(landing)")
    g = HapticGovernor(); var played = 0
    for k in 0..<1200 { played += g.allow(1, at: 100 + Double(k) * 0.05) }   // 20 requests a second for a minute
    check("20 requests a second for 60 s", played >= 55 && played <= 67, "played \(played)")
    g = HapticGovernor(); played = 0
    for k in 0..<72_000 { played += g.allow(1, at: 100 + Double(k) * 0.05) }   // an hour of non-stop rumbling
    check("an hour of non-stop rumbling", played <= 3_610, "played \(played)")
    g = HapticGovernor(); _ = g.allow(6, at: 100); let rested = g.allow(6, at: 110)
    check("after 10 s of quiet the burst is back", rested == 6, "played \(rested)")
    exit(ok ? 0 : 1)
}
if flags.contains("--haptictest") {   // fires each pattern once; you only feel it with a finger resting on the trackpad
    input.touching = true
    Haptics.bump(.generic); DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { Haptics.bump(.alignment) }
    DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) { Haptics.bump(.levelChange, 3, gap: 0.06) }
    RunLoop.main.run(until: Date().addingTimeInterval(1.8)); print("haptictest: fired generic, alignment and a triple levelChange without error"); exit(0)
}
if flags.contains("--droptest") {   // synthetic "music": bass level pattern with kicks; segments are (seconds, kind)
    func run(_ segs: [(Double, String)]) -> [Double] {
        var d = DropDetector(), t = 0.0, out: [Double] = []
        for (dur, kind) in segs {
            let start = t, end = t + dur
            while t < end {
                let beat = 0.5 + 0.5 * max(0, 1 - (t.truncatingRemainder(dividingBy: 0.5)) / 0.25)
                var lvl = 0.0
                switch kind {
                case "music": lvl = beat * 0.05
                case "break": lvl = 0.004
                case "ramp": lvl = (0.004 + (0.05 - 0.004) * (t - start) / dur) * (0.6 + 0.4 * beat)
                default: lvl = 0.0008   // room noise
                }
                if d.feed(lvl, dt: 0.021) { out.append((t * 10).rounded() / 10) }
                t += 0.021
            }
        }
        return out
    }
    var ok = true
    func expect(_ name: String, _ got: [Double], count: Int, near: Double? = nil) {
        let pass = got.count == count && (near == nil || abs(got[0] - near!) < 0.8)
        ok = ok && pass; print("\(pass ? "ok  " : "FAIL") \(name): triggers at \(got)")
    }
    expect("steady music, 40 s: no flash", run([(40, "music")]), count: 0)
    expect("music, 8 s breakdown, drop at 28 s: one flash", run([(20, "music"), (8, "break"), (20, "music")]), count: 1, near: 28)
    expect("a 0.7 s dip between phrases: no flash", run([(20, "music"), (0.7, "break"), (20, "music")]), count: 0)
    expect("second drop only 11 s later: cooldown, one flash", run([(20, "music"), (8, "break"), (6, "music"), (5, "break"), (20, "music")]), count: 1, near: 28)
    expect("slow 8 s fade-in after a breakdown: not a drop", run([(20, "music"), (8, "break"), (8, "ramp"), (20, "music")]), count: 0)
    expect("room noise only, 60 s: no flash", run([(60, "noise")]), count: 0)
    exit(ok ? 0 : 1)
}
if flags.contains("--roadtest") {   // the mountain pass: real hairpins, real climbs, always making progress, nothing absurd
    var ok = true, ends = Set<String>(), tightest: Float = 0.0001, steepest: Float = 0, hairpins = 0, spanSum: Float = 0, arrows = 0, arrowBad = 0
    for seed in 1...40 {
        worldSeed = seed; road = RoadShape()
        let w = World(); w.ensure(2000)   // 4 km
        var maxK: Float = 0, bad = false, maxZ: Float = -1e9, back: Float = 0, lo: Float = 1e9, hi: Float = -1e9, grade: Float = 0
        for i in 1..<2000 {
            let k = abs(w.path[i].th - w.path[i - 1].th) / w.step
            maxK = max(maxK, k); tightest = max(tightest, k)
            grade = max(grade, abs(w.path[i].y - w.path[i - 1].y) / w.step)
            lo = min(lo, w.path[i].y); hi = max(hi, w.path[i].y)
            maxZ = max(maxZ, w.path[i].z); back = max(back, maxZ - w.path[i].z)
            if !w.path[i].x.isFinite || !w.path[i].y.isFinite || !w.path[i].z.isFinite { bad = true }
        }
        let n = w.segs.filter { $0.dir != 0 && $0.s0 < 3900 }.count
        for h in w.hairpins where h.row + 30 < 2000 { arrows += 1; if (wrap(w.path[h.row + 30].th - w.path[h.row].th) > 0) != (h.dir > 0) { arrowBad += 1 } }   // the HUD's arrow (Game.nextBend: th rising = L) agrees with the hairpin signs (dir > 0 = ◀)
        let calmStart = (1..<100).allSatisfy { abs(w.path[$0].th - w.path[$0 - 1].th) / w.step < 0.001 }   // the first 200 m run dead straight
        ends.insert("\(Int(w.path[1000].x / 5)),\(Int(w.path[1000].z / 5))")
        steepest = max(steepest, grade); hairpins += n; spanSum += hi - lo
        if maxK > 1 / 46 || bad || !calmStart || back > 60 || n < 3 || hi - lo < 40 || lo < -40 || grade > 0.3 {
            ok = false; print("FAIL seed \(seed): tightest R \(Int(1 / maxK)) m, nonfinite \(bad), calmStart \(calmStart), slid back \(Int(back)) m, \(n) hairpins, height span \(Int(hi - lo)) m (low \(Int(lo))), steepest \(grade)")
        }
    }
    print("HUD arrows: \(arrows) hairpins, \(arrowBad) pointing the other way from their signs"); if arrowBad > 0 { ok = false }
    print(String(format: "road feel: tightest bend R = %.0f m, steepest grade %.0f%%, %.1f hairpins per 4 km, height span %.0f m on average", 1 / tightest, steepest * 100, Float(hairpins) / 40, spanSum / 40))
    print("roadtest: 40 seeds, \(ends.count) different road shapes by 2 km, hairpin/elevation/progress checks -> \(ok && ends.count >= 36 ? "PASS" : "FAIL")")
    exit(ok && ends.count >= 36 ? 0 : 1)
}
if flags.contains("--scenerytest") {   // the scenery stays where it belongs: shelters on straight stretches with the right walls, no hazards inside, skyways open on both sides, gentle colour drift
    var ok = true, tunnels = 0, galleries = 0, bridgesN = 0, skyways = 0, gates = 0, signs = 0, hairpinsN = 0, pylons = 0, spans = 0, kmPosts = 0, passSigns = 0, maxJump: Float = 0
    func bad(_ m: String) { ok = false; print("FAIL \(m)") }
    for seed in 1...60 {
        worldSeed = seed; road = RoadShape()
        let w = World(); w.ensure(2500)
        for s in w.strs where s.b < 2400 {
            if s.kind == 1 { tunnels += 1 } else if s.kind == 2 { galleries += 1 } else { bridgesN += 1 }
            for i in s.a..<s.b {
                let md = terrainMode(w.path[i]), curv = abs(wrap(w.path[i + 1].th - w.path[i].th)) / w.step
                if curv > 1 / (s.kind == 3 ? 200 : 120) { bad("seed \(seed) row \(i): a \(["", "tunnel", "gallery", "bridge"][s.kind]) on a bend (R \(Int(1 / curv)) m)"); break }
                if s.kind == 1 && abs(w.path[i].sigma) < 0.2 && !(md.l > 0.85 && md.r > 0.85) { bad("seed \(seed) row \(i): a tunnel without a wall on both sides (\(md.l), \(md.r))"); break }
                if s.kind == 2 && !(min(md.l, md.r) < -0.85 && max(md.l, md.r) > 0.85) { bad("seed \(seed) row \(i): a gallery without a wall and a drop (\(md.l), \(md.r))"); break }
                if s.kind == 3 && i >= s.a + 8 && i < s.b - 8 && !(md.l < -6.5 && md.r < -6.5) { bad("seed \(seed) row \(i): a bridge without a ravine under it (\(md.l), \(md.r))"); break }
            }
            for i in s.a..<s.b where w.hazard(i) != nil { bad("seed \(seed): a hazard at row \(i) inside a shelter"); break }
            for o in w.strs where o.a != s.a && o.a < s.b && s.a < o.b { bad("seed \(seed): shelters at rows \(s.a) and \(o.a) overlap") }
        }
        for br in w.bridges where br.b < 2400 {
            let reach = br.towers.map { t in (t - br.a, br.b - t) }
            if br.towers.contains(where: { $0 <= br.a + 20 || $0 >= br.b - 20 }) { bad("seed \(seed): a pylon too close to the end of a bridge \(reach)") }
            for i in br.a - 6...br.b + 6 where w.gateAt(i) { bad("seed \(seed): a gate at row \(i) on a bridge"); break }
            if w.gorgeAt(br.a - 40) > 0.01 || w.gorgeAt(br.b + 40) > 0.01 || w.gorgeAt((br.a + br.b) / 2) < 0.99 { bad("seed \(seed): the ravine of the bridge at \(br.a) does not ease in and out") }
        }
        for l in w.plines where l.b < 2400 {
            for i in stride(from: l.a, through: l.b, by: 50) {
                guard let side = w.pylonSide(i) else { continue }
                pylons += 1
                let md = terrainMode(w.path[i]), g = w.ground(i, side * 10)
                if (side < 0 ? md.l : md.r) < 0.5 || !g.isFinite || abs(g - w.path[i].y) > 40 { bad("seed \(seed): a pylon at row \(i) with no hill under it (\(g) vs road \(w.path[i].y))") }
                if w.pylonSide(i - 50) == side { spans += 1 }
            }
        }
        for i in 0..<2400 where w.kmPostAt(i) {
            kmPosts += 1
            for d in -8...8 where w.structure(i + d) != 0 { bad("seed \(seed): a km post at row \(i) beside a shelter or bridge"); break }
        }
        passSigns += w.summits.filter { $0 < 2400 }.count
        for g in w.segs where g.dir == 0 && g.ridge > 0 && g.s0 + g.len < 4800 {
            skyways += 1
            for i in Int((g.s0 + 150) / w.step)..<Int((g.s0 + g.len) / w.step) - 1 { let md = terrainMode(w.path[i]); if max(md.l, md.r) > -0.5 { bad("seed \(seed) row \(i): a skyway with ground beside it (\(md.l), \(md.r))"); break } }
        }
        for i in 0..<2400 { if w.gateAt(i) { gates += 1 } }
        hairpinsN += w.hairpins.filter { $0.row < 2300 }.count; signs += w.hairpins.filter { $0.row < 2300 && $0.row > 45 }.count
        for i in stride(from: 0, to: 2400, by: 2) {
            let a = w.palette(at: Float(i) * w.step), b = w.palette(at: Float(i + 2) * w.step), d = [b.horizon - a.horizon, b.mid - a.mid, b.wire - a.wire]
            for v in d { maxJump = max(maxJump, max(abs(v.x), abs(v.y), abs(v.z))) }
        }
    }
    for s in 1...40 { worldSeed = s; for k in 0..<20 where zoneIdx(k) == zoneIdx(k + 1) { bad("seed \(s): colour zone \(k) repeats") }; if zoneIdx(0) != 0 { bad("the first zone is not dusk") } }
    print(String(format: "scenery per 4.8 km: %.1f tunnels, %.1f galleries, %.1f bridges, %.1f skyways, %.1f gates, %.1f numbered hairpins, %.1f pylons (%.1f spans), %.1f km posts, %.1f PASS signs; palette moves at most %.4f per row", Float(tunnels) / 60, Float(galleries) / 60, Float(bridgesN) / 60, Float(skyways) / 60, Float(gates) / 60, Float(signs) / 60, Float(pylons) / 60, Float(spans) / 60, Float(kmPosts) / 60, Float(passSigns) / 60, maxJump))
    let short = prefs.i(.road) >= 2   // the Switchback style has short legs: fewer bridges and long power lines fit
    ok = ok && tunnels >= 30 && galleries >= 60 && bridgesN >= (short ? 25 : 60) && skyways >= 15 && gates >= 60 && pylons >= 100 && spans >= (short ? 15 : 60) && kmPosts >= 100 && passSigns >= 40 && maxJump < 0.01
    print("scenerytest: \(ok ? "PASS" : "FAIL")")
    exit(ok ? 0 : 1)
}
if flags.contains("--padtest") {
    var ok = true
    func check(_ name: String, _ got: (steer: Float, throttle: Float, brake: Float), _ want: (Float, Float, Float)) {
        let pass = abs(got.steer - want.0) < 0.02 && abs(got.throttle - want.1) < 0.02 && abs(got.brake - want.2) < 0.02
        ok = ok && pass; print(String(format: "%@ %@: steer %+.2f  throttle %.2f  brake %.2f", pass ? "ok  " : "FAIL", name, got.steer, got.throttle, got.brake))
    }
    check("left half, middle", padInput(0.25, 0.5, zone: 0), (0, 0, 0))
    check("left half, just right of middle (dead zone)", padInput(0.27, 0.5, zone: 0), (0, 0, 0))
    check("left half, far left", padInput(0.02, 0.9, zone: 0), (-1, 0, 0))
    check("left half, far right", padInput(0.47, 0.1, zone: 0), (1, 0, 0))
    check("left half, height does not matter", padInput(0.15, 0.05, zone: 0), padInput(0.15, 0.95, zone: 0))
    check("right half, middle coasts", padInput(0.75, 0.5, zone: 1), (0, 0, 0))
    check("right half, top = full accel", padInput(0.75, 0.95, zone: 1), (0, 1, 0))
    check("right half, bottom = full brake", padInput(0.75, 0.04, zone: 1), (0, 0, 1))
    check("right half, part-way up = partial accel", padInput(0.75, 0.70, zone: 1), (0, 0.375, 0))
    check("right half, part-way down = partial brake", padInput(0.75, 0.30, zone: 1), (0, 0, 0.375))
    exit(ok ? 0 : 1)
}

let app = NSApplication.shared
let del = AppDel()
app.delegate = del
app.setActivationPolicy(.regular)
let menu = NSMenu(), item = NSMenuItem(), sub = NSMenu()
let settingsItem = NSMenuItem(title: "Settings…", action: #selector(AppDel.openSettings), keyEquivalent: ","); settingsItem.target = del
sub.addItem(settingsItem); sub.addItem(.separator())
sub.addItem(withTitle: "Quit", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
item.submenu = sub; menu.addItem(item); app.mainMenu = menu

let game = Game()
let view = GameView(frame: NSRect(x: 0, y: 0, width: 1280, height: 800))
view.scene = game.scene; view.pointOfView = game.cam; view.delegate = game
view.preferredFramesPerSecond = 120; view.antialiasingMode = nomsaa ? .none : .multisampling4X; view.isPlaying = !demo
if let sg = CommandLine.arguments.first(where: { $0.hasPrefix("--song=") }) { NowPlaying.shared.override = String(sg.dropFirst(7)) } else if !auto { NowPlaying.shared.start() }   // the song's name for the HUDs
let cockpit = Cockpit(frame: view.bounds); cockpit.autoresizingMask = [.width, .height]; view.addSubview(cockpit)   // the parts of the cockpit or helmet that never move
let hud = HUD(frame: view.bounds); hud.autoresizingMask = [.width, .height]; view.addSubview(hud)
page = SettingsPage(frame: view.bounds); page.onClose = { toggleSettings() }
Timer.scheduledTimer(withTimeInterval: 1 / 60, repeats: true) { _ in
    hud.needsDisplay = true; cockpit.bike = game.bike
    CATransaction.begin(); CATransaction.setDisableActions(true); cockpit.layer?.setAffineTransform(CGAffineTransform(translationX: CGFloat(game.shakeXY.x), y: CGFloat(game.shakeXY.y))); CATransaction.commit()
}

if let look = CommandLine.arguments.first(where: { $0.hasPrefix("--look=") })?.dropFirst(7) {   // test aid: park the car just before the first crater / walker
    let kind = look == "walker" ? 1 : 0
    var row = 45
    while game.world.hazard(row)?.kind != kind { row += 1 }
    let p = game.world.path[row - 7]
    game.th = p.th; game.x = p.x + cos(p.th) * 2; game.z = p.z - sin(p.th) * 2; game.y = p.y; game.hint = row - 7
    input.kThr = 0
}
if let r = CommandLine.arguments.first(where: { $0.hasPrefix("--at=") }).flatMap({ Int($0.dropFirst(5)) }) {   // test aid: start the car at path row r
    game.world.ensure(r + 80)
    let p = game.world.path[r]
    game.th = p.th; game.x = p.x + cos(p.th) * 2; game.z = p.z - sin(p.th) * 2; game.y = p.y; game.hint = r
}
if let v0 = CommandLine.arguments.compactMap({ $0.hasPrefix("--v0=") ? Float($0.dropFirst(5)) : nil }).first { game.v = v0 }   // test aid: start already doing this speed (m/s; 36 = 130 km/h)
if let name = CommandLine.arguments.first(where: { $0.hasPrefix("--lineup=") })?.dropFirst(9), let k = vKinds.firstIndex(where: { $0.name == name }) {   // test aid: one kind of traffic parked ahead (same-way on the left, oncoming on the right, one more same-way further on); use with --demo --parked --set=traffic=0
    let ps = Float(game.hint) * game.world.step
    let rows: [(Float, Float, Float)] = [(1, -2, 12), (-1, 2, 17), (1, -2, 34)]
    for (i, r) in rows.enumerated() {
        let node = vehicleProtos[k][(i * 3 + 1) % vehicleProtos[k].count].clone(); game.trafficRoot.addChildNode(node)
        var c = Vehicle(s: ps + r.2, o: r.1, dir: r.0, v: 0, free: 0, node: node, kind: k, o0: r.1, ph: 0)
        game.place(&c); game.traffic.append(c)
    }
}
if let r = CommandLine.arguments.first(where: { $0.hasPrefix("--moonrot=") }).flatMap({ Float($0.dropFirst(10)) }),
   let ball = game.moon.childNode(withName: "ball", recursively: true) { ball.eulerAngles.y = CGFloat(r) }   // test aid: freeze the ball at an angle
let lidSensor = LidSensor()
Timer.scheduledTimer(withTimeInterval: 1 / 20, repeats: true) { _ in if let a = lidSensor.angle() { game.lid = a; input.lid = a } }
let head = HeadTracker(enabled: !auto || flags.contains("--head"))   // test copies stay off the camera unless asked with --head
let music = MusicListener(enabled: !auto || flags.contains("--music"))   // test copies (--auto/--demo) stay off the audio unless asked with --music
if fakeMusic { music.state = .on; music.source = .system }
music.onDrop = { game.flashRequested = true; if debug { print("MUSIC DROP"); fflush(stdout) } }
for o in O.allCases where o != .headOn { applyPref(o) }   // push the saved settings into the running game (the head tracker read its own at start)
if !auto { helpUntil = ProcessInfo.processInfo.systemUptime + 18; say("\(ghat.name)   ·   \(ghat.native)   ·   \(ghat.state)", for: 7) }
if let out = CommandLine.arguments.first(where: { $0.hasPrefix("--hudshot=") })?.dropFirst(10) {   // test aid (use with --auto): the HUD with the help card, a line of news and the regen read-out, over a dark page
    helpUntil = .infinity; say("\(ghat.name)   ·   \(ghat.native)   ·   \(ghat.state)", for: 99); input.regen = 3; input.regenKW = 84; input.speed = 6
    let h = HUD(frame: NSRect(x: 0, y: 0, width: 1280, height: 800)), ck = Cockpit(frame: h.frame); ck.bike = game.bike
    game.hudLock.lock(); game.hudNavStore = game.nextBend() ?? (arr: "R", dist: 150, street: "HAIRPIN 7/36"); game.hudLock.unlock()
    let under = CommandLine.arguments.first(where: { $0.hasPrefix("--over=") }).flatMap { NSImage(contentsOfFile: String($0.dropFirst(7))) }   // test aid: draw over a demo frame instead of the dark page
    if under != nil { helpUntil = 0; say("", for: 0) }
    let img = NSImage(size: h.bounds.size, flipped: false) { r in NSColor(red: 0.05, green: 0.03, blue: 0.12, alpha: 1).setFill(); r.fill(); under?.draw(in: r); if let ci = ck.image(scale: 1) { NSGraphicsContext.current?.cgContext.draw(ci, in: r) }; h.draw(r); return true }
    let rep = NSBitmapImageRep(data: img.tiffRepresentation!)!
    try? rep.representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: String(out))); exit(0)
}
if !auto { _ = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { e in if e.keyCode == 53 { toggleSettings(); return nil }; return e } }   // Esc opens/closes the settings page even while a control has focus
if flags.contains("--settingstest") {   // every row works end to end: control -> saved value -> running game; defaults; saving
    var ok = true
    func check(_ name: String, _ pass: Bool, _ detail: String = "") { ok = ok && pass; print("\(pass ? "ok  " : "FAIL") \(name) \(detail)") }
    let p = SettingsPage(frame: NSRect(x: 0, y: 0, width: 1280, height: 800)); p.sync()
    var bad = 0
    for o in O.allCases {   // push every control to a non-default value through its real target/action, as a click would
        let s = spec(o), c = p.controls[o]!
        var want = s.def
        switch s.kind {
        case .toggle: want = s.def == 1 ? 0 : 1; (c as! NSSegmentedControl).selectedSegment = Int(want)
        case .choice(let n): want = s.def == 0 ? Double(n.count - 1) : 0; (c as! NSSegmentedControl).selectedSegment = Int(want)
        case .slider(let lo, let hi, _): want = s.def == lo ? hi : lo; (c as! NSSlider).doubleValue = want
        }
        p.roadChanged = false
        _ = c.sendAction(c.action, to: c.target)
        if abs(prefs[o] - want) > 1e-9 || p.roadChanged != s.road { bad += 1; print("     \(o): wanted \(want), got \(prefs[o]), road flag \(p.roadChanged)") }
    }
    check("\(O.allCases.count) rows: control -> saved value, and only road options flag a new road", bad == 0, "(\(bad) wrong)")
    check("haptics off reaches Haptics", !Haptics.on)
    check("regen 0 reaches the car and the HUD", game.regen == 0 && input.regen == 0)
    check("head tracking on + flipped axes reach the tracker", head.enabled && head.invYaw && head.invPitch)
    check("flash threshold reaches the music listener", abs(music.thr - 0.3) < 1e-5, "(\(music.thr))")
    check("neon glow 0 reaches the camera", game.cam.camera!.bloomIntensity == 0)
    check("edge smoothing off / 60 fps reach the view", view.antialiasingMode == .none && view.preferredFramesPerSecond == 60)
    p.restoreDefaults()
    check("defaults restore every option", O.allCases.allSatisfy { prefs[$0] == spec($0).def } && Haptics.on && game.regen == 2 && !head.enabled && p.roadChanged)
    let suite = UserDefaults(suiteName: "ghatroads.settingstest")!
    suite.removePersistentDomain(forName: "ghatroads.settingstest")
    let a = Prefs(store: suite); a[.bloom] = 0.7; a[.theme] = 2; a[.vehicle] = 1
    let b = Prefs(store: suite)
    check("saved settings come back on the next launch", b[.bloom] == 0.7 && b[.theme] == 2 && b[.vehicle] == 1 && b[.vol] == spec(.vol).def)
    suite.removePersistentDomain(forName: "ghatroads.settingstest")
    exit(ok ? 0 : 1)
}
if flags.contains("--traffictest") {   // Indian traffic: right sizes, a believable mix, no vehicles driving through each other, and a bike hurts less than a lorry
    var ok = true
    func check(_ name: String, _ pass: Bool, _ detail: String) { ok = ok && pass; print("\(pass ? "ok  " : "FAIL") \(name): \(detail)") }
    var badSize = 0
    for (k, kd) in vKinds.enumerated() {
        for node in vehicleProtos[k] {
            let (lo, hi) = node.boundingBox, len = Float(hi.z - lo.z), wid = Float(hi.x - lo.x)
            if abs(len - kd.len) > 0.9 || abs(wid - kd.wid) > 0.6 { badSize += 1; print("     \(kd.name): \(len) x \(wid) m, expected \(kd.len) x \(kd.wid)") }
        }
    }
    check("\(vehicleProtos.reduce(0) { $0 + $1.count }) models match their lengths and widths", badSize == 0, "(\(badSize) off)")
    prefs[.traffic] = 3; prefs[.manners] = 2; prefs[.incidents] = 3; prefs[.strays] = 3   // heavy, wild, and as many scenes as there can be
    worldSeed = 5; road = RoadShape(); game.world = World(); game.world.ensure(200)
    game.reset(); game.v = 20
    var seen = [Int](repeating: 0, count: vKinds.count), most = 0, overlaps = 0, headOns = 0, nan = 0, fastest: Float = 0
    var spent = 0.0
    var counted = Set<ObjectIdentifier>(), passers = Set<ObjectIdentifier>(), wrongShown = Set<ObjectIdentifier>(), habits = [Int](repeating: 0, count: 5), wrongWay = Set<ObjectIdentifier>()
    for step in 0..<12_000 {   // 200 s of driving with heavy traffic
        game.drive(1 / 60)
        let t0 = ProcessInfo.processInfo.systemUptime
        game.updateTraffic(1 / 60); game.updateScenes(Double(step) / 60, 1 / 60)
        spent += ProcessInfo.processInfo.systemUptime - t0
        most = max(most, game.traffic.reduce(0) { $0 + ($1.role == 0 ? 1 : 0) })
        for (i, a) in game.traffic.enumerated() {
            let id = ObjectIdentifier(a.node)
            if a.role == 0 && !counted.contains(id) { counted.insert(id); seen[a.kind] += 1; habits[a.sig] += 1 }
            if !a.s.isFinite || !a.o.isFinite { nan += 1 }
            if a.role == 0 { fastest = max(fastest, a.v) }
            if a.ovt == 1 { passers.insert(id) }
            if a.sig == 1 && a.sigHold > 0 { wrongShown.insert(id) }
            if a.wrongWay { wrongWay.insert(id) }
            for b in game.traffic[(i + 1)...] where a.dead < 0 && b.dead < 0 && (a.role == 0 || b.role == 0) {   // any two things, going either way, a prop or a cow included
                if abs(a.s - b.s) < (a.len + b.len) / 2 - 0.9 && abs(a.o - b.o) < (a.wid + b.wid) / 2 - (a.wrongWay || b.wrongWay ? 0.45 : a.role > 0 || b.role > 0 ? 0.5 : 0.2) {   // (a rider coming the wrong way squeezes past along the edge, and drivers squeeze past a prop by a hand's width)
                    if a.dir == b.dir && a.role == 0 { overlaps += 1 } else { headOns += 1 }
                    if debug && overlaps + headOns <= 6 { print(String(format: "OVERLAP step %d: %@ s=%.1f o=%.2f v=%.1f dir=%.0f ovt=%d role=%d | %@ s=%.1f o=%.2f v=%.1f dir=%.0f ovt=%d role=%d | player s=%.1f", step, vKinds[a.kind].name, a.s, a.o, a.v, a.dir, a.ovt, a.role, vKinds[b.kind].name, b.s, b.o, b.v, b.dir, b.ovt, b.role, Float(game.hint) * 2)); fflush(stdout) }
                }
            }
        }
    }
    // the lamps: the left one is on the vehicle's left (+x), and each habit shows the side it should (honest: the way it turns, wrong: the other, none, stuck on one side, hazards)
    var lampsOK = true
    for (k, protos) in vehicleProtos.enumerated() {
        let l = protos[0].childNode(withName: "indL", recursively: false)!.geometry!.boundingBox, r = protos[0].childNode(withName: "indR", recursively: false)!.geometry!.boundingBox
        if !(Float((l.min.x + l.max.x) / 2) > 0.1 && Float((r.min.x + r.max.x) / 2) < -0.1) { lampsOK = false; print("     \(vKinds[k].name): lamps on the wrong sides: left \(l.min.x) ... \(l.max.x), right \(r.min.x) ... \(r.max.x)") }
    }
    game.clock = 0
    for (sig, want, side, expect) in [(0, 1, 1, (false, true)), (0, -1, 1, (true, false)), (1, 1, 1, (true, false)), (1, -1, 1, (false, true)), (2, 1, 1, (false, false)), (3, 0, -1, (true, false)), (3, 0, 1, (false, true)), (4, 0, 1, (true, true))] as [(Int, Int, Int, (Bool, Bool))] {   // (habit, the side it is about to turn to, its stuck side) -> (left lit, right lit)
        let n = vehicleProtos[2][0].clone(); var c = Vehicle(s: 0, o: -2, dir: 1, v: 0, free: 0, node: n, kind: 2, o0: -2, ph: 0)
        c.indL = n.childNode(withName: "indL", recursively: false); c.indR = n.childNode(withName: "indR", recursively: false); c.sig = sig; c.sigWant = want; c.sigSide = side; c.sigHold = 5
        game.signal(&c, 0)
        if (!c.indL!.isHidden, !c.indR!.isHidden) != expect { lampsOK = false; print("     habit \(sig), turning \(want), stuck side \(side): left lit \(!c.indL!.isHidden), right lit \(!c.indR!.isHidden)") }
    }
    check("blinkers: lamps sit on the right sides, and each habit shows what it should", lampsOK, "honest, wrong side, none, stuck on, hazards")
    let mix = zip(vKinds, seen).map { "\($0.name) \($1)" }.joined(separator: ", ")
    check("heavy traffic stays within its cap", most <= 16 && most >= 8, "most at once: \(most)")
    check("vehicles never drive through each other, no bad numbers", overlaps == 0 && headOns == 0 && nan == 0, "same-way overlaps \(overlaps), head-on or into a prop \(headOns), bad numbers \(nan), fastest \(Int(fastest * 3.6)) km/h")
    check("wild drivers crash now and then, but not often", game.aiCrashes <= 10, "\(game.aiCrashes) crashes in 200 s of heavy wild traffic")
    check("the traffic brain and the scenes are cheap", spent / 12_000 < 0.002, String(format: "%.3f ms per frame with heavy wild traffic and scenes everywhere (a 120 fps frame is 8.3 ms)", spent / 12_000 * 1000))
    check("drivers pull out to overtake", passers.count >= 10, "\(passers.count) overtook")
    // what turns up: 600 spawns on an empty road, by kind, by signalling habit, and the riders who come the wrong way
    var kindsSeen = [Int](repeating: 0, count: vKinds.count), habitsSeen = [Int](repeating: 0, count: 5), riders = 0, riderOK = true
    game.reset(); game.world.ensure(400)
    for _ in 0..<600 {
        game.traffic.forEach { $0.node.removeFromParentNode() }; game.traffic = []; game.spawnT = 0
        game.spawnTraffic(Float(game.hint) * game.world.step, 1)
        for c in game.traffic { kindsSeen[c.kind] += 1; habitsSeen[c.sig] += 1; if c.wrongWay { riders += 1; if !(c.dir < 0 && c.o < -3.4 && c.sig == 2 && c.kind <= 1) { riderOK = false } } }
    }
    check("a mix of every kind turns up, bikes more than tractors", kindsSeen.allSatisfy { $0 > 0 } && kindsSeen[0] > kindsSeen[6], zip(vKinds, kindsSeen).map { "\($0.name) \($1)" }.joined(separator: ", "))
    check("indicator habits: honest, wrong side, none, stuck on, hazards", habitsSeen[0] > 0 && habitsSeen[1] > 0 && habitsSeen[2] > 0 && habitsSeen[3] > 0 && habitsSeen[4] > 0, "\(habitsSeen); \(wrongShown.count) showed the wrong side while turning in the long run")
    check("some riders come the wrong way down the left edge, hugging it, without signalling", riders >= 5 && riderOK, "\(riders) of 600 spawns")
    var after: [Float] = []   // a same-way vehicle doing 10 m/s right in front of us at 20 m/s: what is left of our speed after the rear-end
    for k in 0..<vKinds.count {
        game.reset(); game.world.ensure(300); game.traffic.forEach { $0.node.removeFromParentNode() }; game.traffic = []; prefs[.traffic] = 0
        let node = vehicleProtos[k][0].clone(); game.trafficRoot.addChildNode(node)
        var c = Vehicle(s: Float(game.hint) * game.world.step + vKinds[k].len / 2 + 0.6, o: -2, dir: 1, v: 10, free: 10, node: node, kind: k, o0: -2, ph: 0)   // its tail just inside our nose
        game.place(&c); game.traffic = [c]; game.v = 20; game.updateTraffic(1 / 60); after.append(game.v)
    }
    check("a bike costs less speed than a lorry", after[0] > after[4] && after[1] > after[4] && after[4] > 0, "left over: " + zip(vKinds, after).map { "\($0.name) \(String(format: "%.1f", $1))" }.joined(separator: ", "))
    exit(ok ? 0 : 1)
}
if flags.contains("--incidenttest") {   // scenes: where they go, that each kind builds, leaves a way through, can be hit, moves, and goes away behind you
    var ok = true
    func check(_ name: String, _ pass: Bool, _ detail: String) { ok = ok && pass; print("\(pass ? "ok  " : "FAIL") \(name): \(detail)") }
    prefs[.incidents] = 3; prefs[.strays] = 3; prefs[.traffic] = 0
    var kinds = [Int](repeating: 0, count: sceneNames.count), bad = 0, total = 0
    for seed in 1...40 {
        worldSeed = seed; road = RoadShape()
        let w = World(); w.ensure(2600)
        var rows: [Int] = []
        for b in 0..<16 { for sp in w.spots(b) {
            kinds[sp.kind] += 1; total += 1; rows.append(sp.row)
            let calm = (-12...12).allSatisfy { w.structure(sp.row + $0) == 0 && w.gorgeAt(sp.row + $0) < 0.01 } && abs(wrap(w.path[sp.row + 14].th - w.path[sp.row - 14].th)) < 0.12
            if sp.row <= 140 || !calm { bad += 1; print("     seed \(seed): \(sceneNames[sp.kind]) at row \(sp.row) is not on a calm straight") }
        } }
        rows.sort(); for (a, b) in zip(rows, rows.dropFirst()) where b - a < 45 { bad += 1; print("     seed \(seed): scenes only \((b - a) * 2) m apart") }
    }
    check("scenes sit on calm straights, outside shelters and bridges, not at the start, not on top of each other", bad == 0, "\(total) scenes on 40 roads, \(bad) misplaced")
    check("every kind turns up", kinds.allSatisfy { $0 > 0 }, "\(kinds)")
    worldSeed = 7; road = RoadShape(); game.world = World(); game.world.ensure(900); game.reset(); game.world.ensure(900)
    for k in 0..<sceneNames.count {
        game.clearScenes(); game.traffic.forEach { $0.node.removeFromParentNode() }; game.traffic = []
        let nodes0 = game.sceneRoot.childNodes.count, sp = World.Spot(row: 300, kind: k, seed: 4242 + k)
        game.buildScene(sp)
        guard let g = game.scenes[300] else { check("\(sceneNames[k]) builds", false, "no scene"); continue }
        let me = game.world.path[290]; game.th = me.th; game.x = me.x + cos(me.th) * 2; game.z = me.z - sin(me.th) * 2; game.hint = 290; game.y = me.y; game.v = 0
        var worstGap: Float = 9, finite = true, free: Float = 0
        for step in 0..<120 {   // a minute, half a second at a time
            g.anim?(Float(step) * 0.5, 0.5)
            for c in game.traffic where c.owner == 300 { if !(c.s.isFinite && c.o.isFinite && c.node.position.x.isFinite && c.node.position.y.isFinite) { finite = false } }
            if k < 6 && step % 20 == 0 || k == 6 && false {   // a way through: the widest stretch of road not covered by anything in the scene
                var edges: [(Float, Float)] = game.traffic.filter { $0.owner == 300 }.map { ($0.o - $0.hw, $0.o + $0.hw) }.sorted { $0.0 < $1.0 }
                var left: Float = -4.2, best: Float = 0
                for e in edges { best = max(best, e.0 - left); left = max(left, e.1) }
                best = max(best, 4.2 - left); worstGap = min(worstGap, best); free = best; edges = []
            }
        }
        check("\(sceneNames[k]): builds, stays finite, leaves a way through", finite && (k >= 6 || worstGap >= 2.3), String(format: "%d things, widest free strip %.1f m, %d nodes", game.traffic.filter { $0.owner == 300 }.count, k >= 6 ? free : worstGap, game.sceneRoot.childNodes.count - nodes0))
        // hit the first thing in it at 25 m/s: the speed left is what its weight says
        if let c = game.traffic.first(where: { $0.owner == 300 && $0.role > 0 }) {
            let q = game.roadPoint(c.s, c.o); game.x = q.x; game.z = q.z; game.y = q.y; game.v = 25
            var h = game.hint; _ = game.world.sample(game.x, game.z, &h); game.hint = h
            game.updateTraffic(1 / 60)
            let want = game.traffic.filter { $0.owner == 300 && $0.dead >= 0 }.reduce(Float(25)) { $0 * (1 - 0.88 * $1.crash) }   // (a pile-up is two vehicles in one place: both are hit)
            check("\(sceneNames[k]): hitting it costs speed by its weight", abs(game.v - want) < 3 && game.v < 25, String(format: "weight %.2f, left %.1f of 25 m/s (wanted %.1f)", c.crash, game.v, want))
        }
        game.despawnScene(300)
        check("\(sceneNames[k]): goes away behind you", game.traffic.allSatisfy { $0.owner != 300 } && game.sceneRoot.childNodes.count == nodes0, "\(game.sceneRoot.childNodes.count - nodes0) nodes left")
    }
    // dogs run for the verge when you come at them
    game.clearScenes(); game.traffic = []
    game.buildScene(World.Spot(row: 300, kind: 7, seed: 99)); let dogScene = game.scenes[300]!
    let dogs = game.traffic.filter { $0.owner == 300 }.map { $0.node }, start = game.traffic.filter { $0.owner == 300 }.map { $0.o }
    var me = game.world.path[291]; game.th = me.th; game.x = me.x + cos(me.th) * 2; game.z = me.z - sin(me.th) * 2; game.hint = 291
    var t: Float = 0; for _ in 0..<40 { dogScene.anim?(t, 0.1); t += 0.1 }
    let moved = zip(game.traffic.filter { $0.owner == 300 }.map { $0.o }, start).filter { abs($0 - $1) > 1.5 }.count
    check("dogs in your lane run for the verge as you come up", moved >= 1 || start.allSatisfy { abs($0 + 2) > 2.4 }, "\(moved) of \(dogs.count) ran, from \(start) to \(game.traffic.filter { $0.owner == 300 }.map { $0.o })")
    me = game.world.path[0]; _ = me
    exit(ok ? 0 : 1)
}
if flags.contains("--dusttest") {   // the dust: only real bass hits shake it, it shivers in place, drifts gently otherwise, stays around the car, and shows the count asked for
    var ok = true
    func check(_ name: String, _ pass: Bool, _ detail: String) { ok = ok && pass; print("\(pass ? "ok  " : "FAIL") \(name): \(detail)") }
    check("only real hits shake the dust", vibeOf(0.2, 0) == 0 && vibeOf(0.4, 0) > 0.02 && vibeOf(0.4, 0) < 0.6 && vibeOf(1, 0) == 1 && vibeOf(0, 1) > 0 && vibeOf(0, 1) < 1, String(format: "bass 0.2 -> %.2f, 0.4 -> %.2f, 1.0 -> %.2f; a hard tabla stroke alone -> %.2f", vibeOf(0.2, 0), vibeOf(0.4, 0), vibeOf(1, 0), vibeOf(0, 1)))
    let d = Dust(), r: SIMD3<Float> = [1, 0, 0], u: SIMD3<Float> = [0, 1, 0]
    func quads() -> [(c: SIMD3<Float>, w: Float)] {   // centre and width of every quad as the geometry holds it
        let src = d.node.geometry!.sources(for: .vertex)[0], n = src.vectorCount / 4, stride = src.dataStride
        return src.data.withUnsafeBytes { raw in
            (0..<n).map { i in
                func v(_ k: Int) -> SIMD3<Float> { let o = (i * 4 + k) * stride; return [raw.load(fromByteOffset: o, as: Float.self), raw.load(fromByteOffset: o + 4, as: Float.self), raw.load(fromByteOffset: o + 8, as: Float.self)] }
                return ((v(0) + v(1) + v(2) + v(3)) / 4, distance(v(0), v(1)))
            }
        }
    }
    func step(_ f: Int, _ shake: Float, car: SIMD3<Float> = [0, 0, 0], count: Int = 800) { d.update(dt: 1 / 60, car: car, heading: 0, count: count, shake: shake, camR: r, camU: u, frame: f) }
    step(0, 0); let a = quads(); step(1, 0); let b = quads()   // calm: only the slow drift (at most about 1.2 m/s, so 0.02 m a frame)
    let calm = zip(a, b).filter { $0.0.w > 1e-4 && $0.1.w > 1e-4 }.map { distance($0.0.c, $0.1.c) }
    step(2, 1); let c = quads(); step(3, 1); let e = quads()   // a hard bass hit: a fresh random nudge every frame
    let shaken = zip(c, e).filter { $0.0.w > 1e-4 && $0.1.w > 1e-4 }.map { distance($0.0.c, $0.1.c) }
    let shiver = Float(shaken.filter { $0 > 0.03 }.count) / Float(max(shaken.count, 1))
    check("calm dust drifts, it does not shake", (calm.max() ?? 1) < 0.03, String(format: "largest move in a frame %.3f m over %d motes", calm.max() ?? 0, calm.count))
    check("a bass hit makes it shiver in place", shiver > 0.7 && (shaken.max() ?? 0) < 1.3, String(format: "%.0f%% of the motes moved over 3 cm between frames, the most %.2f m", shiver * 100, shaken.max() ?? 0))
    var car: SIMD3<Float> = [0, 0, 0], bad = 0
    for f in 0..<1200 { car.z += 0.5; step(f + 10, 0, car: car) }   // 20 s at 30 m/s
    let now = quads(); var shown = 0
    for q in now where q.w > 1e-4 {
        shown += 1
        let rel = q.c - car
        if !q.c.x.isFinite || !q.c.y.isFinite || !q.c.z.isFinite || rel.z < -32 || length(rel) > 255 { bad += 1 }
    }
    check("it stays around the car as the car drives through it", bad == 0 && shown > 600, "\(shown) motes showing, \(bad) outside the box or not a number")
    step(2000, 0, car: car, count: 150); let few = quads().filter { $0.w > 1e-4 }.count
    check("the count asked for is the count shown", few <= 150 && few > 100, "\(few) of 150 showing")
    let t0 = ProcessInfo.processInfo.systemUptime
    for f in 0..<600 { step(5000 + f, 1, car: car) }
    let ms = (ProcessInfo.processInfo.systemUptime - t0) / 600 * 1000
    check("800 motes shaking cost a small part of a frame", ms < 2, String(format: "%.2f ms a frame (a 120 fps frame is 8.3 ms)", ms))
    exit(ok ? 0 : 1)
}
if flags.contains("--striptest") {   // the orange centre dashes are a rumble strip: loud with a wheel on a dash, silent in the gap, in your own lane, standing still or in the air
    var ok = true
    func level(_ row: Int, _ lat: Float, v: Float = 25, air: Float = 0) -> Float {
        let p = game.world.path[row]
        game.th = p.th; game.x = p.x - cos(p.th) * lat; game.z = p.z + sin(p.th) * lat; game.y = p.y; game.hint = row; game.v = v; game.air = air; game.vy = 0; game.grip = 1
        game.snd.rumble = 0; game.snd.rumbleR = 0
        game.drive(1 / 60)
        return max(game.snd.rumble, game.snd.rumbleR)
    }
    func check(_ name: String, _ pass: Bool, _ detail: String) { ok = ok && pass; print("\(pass ? "ok  " : "FAIL") \(name): \(detail)") }
    worldSeed = 1; road = RoadShape(); game.world = World(); game.world.ensure(600)
    let on = level(67, 0.8), pitch = game.snd.rumbleF   // rows 66...68 are a dash, 69...71 the gap after it
    check("a wheel on a dash", on > 0.3, String(format: "level %.2f", on))
    check("the pitch is the speed over a 30 cm groove", abs(pitch - 25 / 0.3) < 1, String(format: "%.1f grooves a second at 25 m/s", pitch))
    check("straddling the line, over a dash", level(67, 0.1) > 0.3, "the car's centre on the strip")
    check("a wheel in the gap between two dashes", level(70, 0.8) < 0.02, "silent")
    check("in your own lane", level(67, -2) < 0.02, "silent")
    check("on the far side of the road", level(67, 3.5) < 0.02, "silent")
    check("standing still", level(67, 0.8, v: 0.2) < 0.02, "silent")
    check("in the air", level(67, 0.8, air: 0.3) < 0.02, "silent")
    exit(ok ? 0 : 1)
}
if flags.contains("--walltest") {   // the walls of a tunnel or gallery and a bridge's parapet hold the car on the road: it scrapes along them and slows, instead of driving off
    var ok = true, tried = 0
    for seed in 1...20 {
        worldSeed = seed; road = RoadShape(); game.world = World(); game.world.ensure(3000)
        for kind in 1...3 {
            guard let s = game.world.strs.first(where: { $0.kind == kind && $0.b < 2800 }) else { continue }
            let r = (s.a + s.b) / 2, p = game.world.path[r]
            for side: Float in [-1, 1] {   // thrown at the wall on either side at 72 km/h
                game.th = p.th; game.x = p.x - cos(p.th) * side * 5; game.z = p.z + sin(p.th) * side * 5; game.y = p.y; game.hint = r; game.v = 20; game.air = 0; game.vy = 0
                game.drive(1 / 60)
                var h = game.hint; let lat = game.world.sample(game.x, game.z, &h).lat
                tried += 1
                if abs(lat) > 4.4 || game.v >= 20 { ok = false; print("FAIL seed \(seed) \(["", "tunnel", "gallery", "bridge"][kind]) side \(side): lat \(lat), v \(game.v)") }
            }
        }
    }
    // A car that slides off the road onto the shoulder of a ravine's approach must be able to drive back. An early version of the ravine was a ditch
    // (the drop was multiplied by 7 right at the road edge) that a car could never climb out of: now its first two metres are exactly a normal drop edge.
    var shallow = true, rescued = 0
    for lat: Float in [4.5, 5, 5.5, 6] where abs(sideH(lat, -7, 54) - sideH(lat, -1, 54)) > 1e-4 || abs(sideH(-lat, -7, 54) - sideH(-lat, -1, 54)) > 1e-4 { shallow = false; print("FAIL the ravine shoulder at \(lat) m is steeper than a normal drop edge") }
    for seed in 1...10 {
        worldSeed = seed; road = RoadShape(); game.world = World(); game.world.ensure(3000)
        for br in game.world.bridges where br.b < 2800 {
            let r = br.a - 8, p = game.world.path[r]
            for side: Float in [-1, 1] {   // sliding off at 43 km/h, just past the edge
                game.th = p.th; game.x = p.x - cos(p.th) * side * 5; game.z = p.z + sin(p.th) * side * 5; game.y = p.y; game.hint = r; game.v = 12; game.air = 0; game.vy = 0; game.grip = 1
                for _ in 0..<300 { game.drive(1 / 60) }
                var h = game.hint; let lat = game.world.sample(game.x, game.z, &h).lat
                if abs(lat) < 4.4 && game.v > 2 { rescued += 1 } else { ok = false; print("FAIL seed \(seed) bridge at row \(br.a), side \(side): stuck at lat \(lat), v \(game.v)") }
            }
        }
    }
    ok = ok && shallow && tried >= 40 && rescued >= 10
    print("walltest: \(tried) cars thrown at a wall or parapet are held on the road and slowed; ravine shoulders as shallow as a normal edge: \(shallow); \(rescued) cars sliding onto a ravine's shoulder drive back -> \(ok ? "PASS" : "FAIL")")
    exit(ok ? 0 : 1)
}
if let out = CommandLine.arguments.first(where: { $0.hasPrefix("--signshot=") })?.dropFirst(11) {   // test aid: every kind of sign and board, for every ghat, drawn to one PNG (do the scripts of the south render?)
    var texts: [(String, Int)] = []
    for g in ghats { texts += [("\(g.townNative)\n27", 0), ("\(g.town)\n28 km", 0), ("\(g.name)\n1240 m", 0), ("HAIRPIN BEND\n\(g.bends > 0 ? "7/\(g.bends)" : "7") ◀", 0)] }
    texts += roadBoards.map { ($0, 2) } + [("ELEPHANT\nCROSSING", 0)]
    let cols = 8, rows = (texts.count + cols - 1) / cols
    let img = NSImage(size: NSSize(width: cols * 256, height: rows * 128), flipped: true) { _ in
        for (k, t) in texts.enumerated() { NSImage(cgImage: signMat(t.0, style: t.1).diffuse.contents as! CGImage, size: NSSize(width: 512, height: 256)).draw(in: NSRect(x: (k % cols) * 256, y: (k / cols) * 128, width: 256, height: 128)) }
        return true }
    let rep = NSBitmapImageRep(data: img.tiffRepresentation!)!
    try? rep.representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: String(out))); exit(0)
}
if let out = CommandLine.arguments.first(where: { $0.hasPrefix("--settingsshot=") })?.dropFirst(15) {   // test aid: draw the settings page to a PNG and quit
    let p = SettingsPage(frame: NSRect(x: 0, y: 0, width: 1280, height: 800)); p.sync(); p.layoutSubtreeIfNeeded()
    let rep = p.bitmapImageRepForCachingDisplay(in: p.bounds)!; p.cacheDisplay(in: p.bounds, to: rep)
    try? rep.representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: String(out))); exit(0)
}

if demo {   // dump what the view renders, for headless checks
    var simT = 0.0   // the display link doesn't tick when the screen is off, so step the sim by hand at 3x
    Timer.scheduledTimer(withTimeInterval: 1 / 60, repeats: true) { _ in for _ in 0..<3 { simT += 0.04; game.renderer(view, updateAtTime: simT) } }
    Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { _ in print(String(format: "v=%.1f row=%d", game.v, game.hint)); fflush(stdout) }
    let shotTimes = CommandLine.arguments.compactMap { $0.hasPrefix("--shots=") ? $0.dropFirst(8).split(separator: ",").compactMap { Double($0) } : nil }.first ?? [7.0, 13.0]
    for (i, secs) in shotTimes.enumerated() {
        Timer.scheduledTimer(withTimeInterval: secs, repeats: false) { _ in
            let img = view.snapshot(), rep = NSBitmapImageRep(data: img.tiffRepresentation!)!
            try? rep.representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: "/tmp/ghat\(i).png"))
        }
    }
}

let window = NSWindow(contentRect: view.frame, styleMask: [.titled, .closable, .resizable, .miniaturizable], backing: .buffered, defer: false)
window.title = "Ghat Roads"; window.contentView = view; window.center()
window.collectionBehavior = .fullScreenPrimary
if overlay { window.level = .floating; window.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]; window.orderFrontRegardless() }
else { window.makeKeyAndOrderFront(nil); window.orderFrontRegardless(); app.activate(ignoringOtherApps: true) }   // orderFrontRegardless: even when the focus cannot be handed over, the window shows above the others
if let caps = CommandLine.arguments.first(where: { $0.hasPrefix("--livecap=") }) {   // test aid: photograph the live window at these seconds (--auto, not --demo) to /tmp/liveN.png: the headless snapshot has no motion blur
    for (i, secs) in caps.dropFirst(10).split(separator: ",").compactMap({ Double($0) }).enumerated() {
        DispatchQueue.main.asyncAfter(deadline: .now() + secs) {
            let p = Process(); p.executableURL = URL(fileURLWithPath: "/usr/sbin/screencapture")
            p.arguments = ["-x", "-o", "-l", String(window.windowNumber), "/tmp/live\(i).png"]; try? p.run()
        }
    }
}
if flags.contains("--openpage") { DispatchQueue.main.asyncAfter(deadline: .now() + 2.5) { toggleSettings() } }   // test aid: open the settings page by itself (use with --auto --overlay)
app.run()
