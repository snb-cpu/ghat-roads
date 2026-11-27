// The HUD project's layout, as in its demo film, for both vehicles:
//   car:  roof, A-pillars, rear-view mirror and dash, a steering wheel on the right that turns with yours, the car HUD's 32 x 8 orange LED
//         panel, small and low on the windshield (the speed, and the song's name for a moment when a new one starts);
//   bike: the helmet's brow, visor streaks and chin bar, the helmet HUD's 128 x 64 OLED on the visor, and its three status LEDs.
// The LED and OLED pictures come from the HUD project's own code (HUDAssets.swift: led.js, oled.js, its U8g2 glyphs), run unchanged in
// JavaScriptCore, so they match the real firmware. The parts that never move are drawn once into the Cockpit view's layer; the HUD view
// draws the moving parts every frame. All drawing here uses canvas coordinates: points, y down.
import AppKit
import JavaScriptCore

final class HudCode {
    static let shared = HudCode()
    private let ctx = JSContext()!
    private var ledKey = "", ledRows = [String](repeating: String(repeating: "0", count: 32), count: 8)
    private var oledKey = "", oledBuf = [UInt8](repeating: 0, count: 1024)
    private init() {
        ctx.exceptionHandler = { _, e in print("HUD code error: \(e?.toString() ?? "?")"); fflush(stdout) }
        ctx.evaluateScript("var window = this;")
        ctx.evaluateScript(hudLedJS); ctx.evaluateScript(hudOledJS)
        ctx.setObject(hudGlyphsJSON, forKeyedSubscript: "GLYPHS" as NSString)
        ctx.evaluateScript("var OL = OLED.make(JSON.parse(GLYPHS)); function oledBytes(s, now) { var b = OL.render(s, now), o = ''; for (var i = 0; i < 1024; i++) o += String.fromCharCode(b[i]); return o; }")
        ctx.evaluateScript(hudSongJS); ctx.evaluateScript("HUDSONG.init(JSON.parse(GLYPHS));")
    }
    func led(_ msg: String) -> [String] {   // the HUD project's own LED screen, here "S|87" (the speed): 8 rows of 32 "0"/"1"
        if msg != ledKey, let rows = ctx.objectForKeyedSubscript("LED")?.invokeMethod("frame", withArguments: [msg])?.toArray() as? [String], rows.count == 8 { ledKey = msg; ledRows = rows }
        return ledRows
    }
    func songCols(_ title: String) -> Int {   // the song's name on the LED panel, in columns (5 per letter plus a gap); 0 when none of it can be shown
        max(0, (ctx.objectForKeyedSubscript("HUDSONG")?.invokeMethod("clean", withArguments: [title])?.toString() ?? "").count * 6 - 1)
    }
    func songLED(_ title: String, now: Double) -> [String] {   // the same panel as a marquee of the song's name (song.js)
        let key = "song|\(title)|\(Int(now / 80))"
        if key != ledKey, let rows = ctx.objectForKeyedSubscript("HUDSONG")?.invokeMethod("led", withArguments: [title, now])?.toArray() as? [String], rows.count == 8 { ledKey = key; ledRows = rows }
        return ledRows
    }
    func oled(_ s: [String: Any], now: Double, key: String) -> [UInt8] {   // the firmware's page buffer: 8 pages x 128 columns, bit 0 = the page's top row
        if key != oledKey, let str = ctx.objectForKeyedSubscript("oledBytes")?.call(withArguments: [s, now])?.toString() {
            let b = str.unicodeScalars.map { UInt8($0.value & 255) }; if b.count == 1024 { oledKey = key; oledBuf = b }
        }
        return oledBuf
    }
}

func hudDist(_ d: Float) -> String { d >= 995 ? String(format: "%.1fk", d / 1000) : (d < 100 ? "\(max(10, Int((d / 10).rounded()) * 10))m" : "\(Int((d / 50).rounded()) * 50)m") }
private let srgb = CGColorSpace(name: CGColorSpace.sRGB)!
private func col(_ r: CGFloat, _ g: CGFloat, _ b: CGFloat, _ a: CGFloat = 1) -> CGColor { CGColor(srgbRed: r / 255, green: g / 255, blue: b / 255, alpha: a) }
private func gradient(_ stops: [(CGFloat, CGColor)]) -> CGGradient { CGGradient(colorsSpace: srgb, colors: stops.map { $0.1 } as CFArray, locations: stops.map { $0.0 })! }
private func poly(_ g: CGContext, _ pts: [(CGFloat, CGFloat)]) { g.beginPath(); g.move(to: CGPoint(x: pts[0].0, y: pts[0].1)); for p in pts.dropFirst() { g.addLine(to: CGPoint(x: p.0, y: p.1)) }; g.closePath() }
private func upright(_ g: CGContext, _ img: CGImage, _ r: CGRect) { g.saveGState(); g.translateBy(x: r.minX, y: r.maxY); g.scaleBy(x: 1, y: -1); g.draw(img, in: CGRect(origin: .zero, size: r.size)); g.restoreGState() }
private func sprite(_ c: CGColor, _ n: Int) -> CGImage {   // a soft round glow
    let g = CGContext(data: nil, width: n, height: n, bitsPerComponent: 8, bytesPerRow: 0, space: srgb, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
    let m = CGPoint(x: n / 2, y: n / 2); g.drawRadialGradient(gradient([(0, c), (0.35, c.copy(alpha: 0.66)!), (1, c.copy(alpha: 0)!)]), startCenter: m, startRadius: 0, endCenter: m, endRadius: CGFloat(n) / 2, options: [])
    return g.makeImage()!
}

// The parts of the cockpit or the helmet that never move, drawn once per size and vehicle.
final class Cockpit: NSView {
    var bike = false { didSet { if bike != oldValue { rebuild() } } }
    private var built = NSSize.zero, builtBike = false
    override init(frame: NSRect) { super.init(frame: frame); wantsLayer = true; layer?.contentsGravity = .resize }
    required init?(coder: NSCoder) { nil }
    override func hitTest(_ p: NSPoint) -> NSView? { nil }
    override func setFrameSize(_ s: NSSize) { super.setFrameSize(s); rebuild() }
    override func viewDidMoveToWindow() { super.viewDidMoveToWindow(); built = .zero; rebuild() }
    func image(scale: CGFloat) -> CGImage? {
        let W = bounds.width, H = bounds.height; guard W > 10, H > 10 else { return nil }
        guard let g = CGContext(data: nil, width: Int(W * scale), height: Int(H * scale), bitsPerComponent: 8, bytesPerRow: 0, space: srgb, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        g.scaleBy(x: scale, y: scale); g.translateBy(x: 0, y: H); g.scaleBy(x: 1, y: -1)
        if bike { visor(g, W, H) } else { cockpit(g, W, H) }
        return g.makeImage()
    }
    func rebuild() {
        guard bounds.size != built || bike != builtBike || layer?.contents == nil else { return }
        built = bounds.size; builtBike = bike; layer?.contents = image(scale: window?.backingScaleFactor ?? 2)
    }
    private func visor(_ g: CGContext, _ W: CGFloat, _ H: CGFloat) {
        g.saveGState(); g.clip(to: CGRect(x: 0, y: 0, width: W, height: H * 0.16))
        g.drawLinearGradient(gradient([(0, col(2, 4, 10, 0.96)), (1, col(2, 4, 10, 0))]), start: .zero, end: CGPoint(x: 0, y: H * 0.16), options: []); g.restoreGState()
        let m = CGPoint(x: W / 2, y: H * 0.48)
        g.drawRadialGradient(gradient([(0, col(0, 0, 0, 0)), (1, col(0, 0, 0, 0.62))]), startCenter: m, startRadius: H * 0.45, endCenter: m, endRadius: H * 0.95, options: [.drawsAfterEndLocation])
        g.setFillColor(col(255, 255, 255, 0.025))
        for (a, w) in [(CGFloat(0.16), CGFloat(0.05)), (0.7, 0.025)] { poly(g, [(W * a, 0), (W * (a + w), 0), (W * (a + w - 0.12), H), (W * (a - 0.12), H)]); g.fillPath() }
        let chin = CGMutablePath(); chin.move(to: CGPoint(x: 0, y: H)); chin.addLine(to: CGPoint(x: 0, y: H * 0.9)); chin.addQuadCurve(to: CGPoint(x: W, y: H * 0.9), control: CGPoint(x: W * 0.5, y: H * 0.8)); chin.addLine(to: CGPoint(x: W, y: H)); chin.closeSubpath()
        g.addPath(chin); g.setFillColor(col(4, 6, 12)); g.fillPath()
        let rim = CGMutablePath(); rim.move(to: CGPoint(x: 0, y: H * 0.9)); rim.addQuadCurve(to: CGPoint(x: W, y: H * 0.9), control: CGPoint(x: W * 0.5, y: H * 0.8))
        g.addPath(rim); g.setStrokeColor(col(150, 180, 255, 0.28)); g.setLineWidth(2); g.strokePath()
        let o = HudLayout.oledBox(W, H)
        g.saveGState(); g.clip(to: CGRect(x: o.x - 14, y: o.y - 20, width: o.w + 28, height: o.h + 30))
        g.drawLinearGradient(gradient([(0, col(4, 8, 20, 0)), (0.3, col(4, 8, 20, 0.55)), (1, col(4, 8, 20, 0.7))]), start: CGPoint(x: 0, y: o.y - 20), end: CGPoint(x: 0, y: o.y + o.h + 10), options: []); g.restoreGState()
        g.setStrokeColor(col(160, 190, 255, 0.18)); g.setLineWidth(1); g.stroke(CGRect(x: o.x - 6.5, y: o.y - 6.5, width: o.w + 13, height: o.h + 13))
    }
    private func cockpit(_ g: CGContext, _ W: CGFloat, _ H: CGFloat) {
        g.setFillColor(col(5, 7, 13)); g.fill(CGRect(x: 0, y: 0, width: W, height: H * 0.06))
        g.setFillColor(col(7, 10, 20)); poly(g, [(0, 0), (W * 0.15, 0), (W * 0.035, H * 0.72), (0, H * 0.72)]); g.fillPath(); poly(g, [(W, 0), (W * 0.87, 0), (W * 0.965, H * 0.72), (W, H * 0.72)]); g.fillPath()
        g.setFillColor(col(10, 14, 24)); g.fill(CGRect(x: W * 0.45, y: H * 0.015, width: W * 0.1, height: H * 0.06)); g.setFillColor(col(4, 6, 11)); g.fill(CGRect(x: W * 0.498, y: 0, width: W * 0.004, height: H * 0.02))
        g.setFillColor(col(255, 255, 255, 0.03)); poly(g, [(W * 0.1, H * 0.06), (W * 0.3, H * 0.06), (W * 0.1, H * 0.72)]); g.fillPath()
        let dash = CGMutablePath(); dash.move(to: CGPoint(x: 0, y: H)); dash.addLine(to: CGPoint(x: 0, y: H * 0.82)); dash.addQuadCurve(to: CGPoint(x: W, y: H * 0.82), control: CGPoint(x: W * 0.5, y: H * 0.72)); dash.addLine(to: CGPoint(x: W, y: H)); dash.closeSubpath()
        g.saveGState(); g.addPath(dash); g.clip(); g.drawLinearGradient(gradient([(0, col(14, 19, 34)), (1, col(5, 7, 13))]), start: CGPoint(x: 0, y: H * 0.74), end: CGPoint(x: 0, y: H), options: [.drawsBeforeStartLocation]); g.restoreGState()
        let edge = CGMutablePath(); edge.move(to: CGPoint(x: 0, y: H * 0.82)); edge.addQuadCurve(to: CGPoint(x: W, y: H * 0.82), control: CGPoint(x: W * 0.5, y: H * 0.72))
        g.addPath(edge); g.setStrokeColor(col(150, 180, 255, 0.16)); g.setLineWidth(2); g.strokePath()
    }
}

// The moving parts, drawn by the HUD view every frame.
enum HudLayout {
    static func oledBox(_ W: CGFloat, _ H: CGFloat) -> (x: CGFloat, y: CGFloat, w: CGFloat, h: CGFloat, s: CGFloat) { let s = W * 0.0018; return (W * 0.535 - 64 * s, H * 0.855 - 64 * s, 128 * s, 64 * s, s) }
    static let glow = sprite(col(255, 106, 43), 64), core = sprite(col(255, 160, 112), 32)
    struct State { var bike: Bool, song: String, kmh: Int, nav: (arr: String, dist: Float, street: String)?, regen: Int, regenOn: Bool, danger: Float, steer: Float, title: String, banner: String, bannerUntil: Double }
    // g: the HUD view's context, already flipped to canvas coordinates
    static func draw(_ g: CGContext, _ W: CGFloat, _ H: CGFloat, _ st: State) {
        let now = ProcessInfo.processInfo.systemUptime * 1000
        if st.bike { visor(g, W, H, st, now) } else { cockpit(g, W, H, st, now) }
    }
    private static var song = "", songAt = -1e9, songScroll = 0.0, songMs = 0.0   // the car HUD's last song, when its name went up, how long it scrolls and shows
    private static func cockpit(_ g: CGContext, _ W: CGFloat, _ H: CGFloat, _ st: State, _ now: Double) {
        g.saveGState(); g.translateBy(x: W * 0.66, y: H * 1.08); g.rotate(by: CGFloat(st.steer) * .pi)   // the wheel (right-hand drive), turned with yours
        let rim = CGMutablePath(); rim.addArc(center: .zero, radius: 1, startAngle: .pi * 1.06, endAngle: .pi * 1.94, clockwise: false, transform: CGAffineTransform(scaleX: W * 0.2, y: H * 0.3))
        g.addPath(rim); g.setStrokeColor(col(12, 16, 32)); g.setLineWidth(W * 0.016); g.strokePath()
        g.setFillColor(col(46, 230, 214, 0.55)); g.fill(CGRect(x: -W * 0.004, y: -H * 0.3 - W * 0.012, width: W * 0.008, height: W * 0.014)); g.restoreGState()
        // the speed (the HUD project's speed screen); when a new song starts, its name once (held, scrolled to its end, held), then the speed again
        if !st.song.isEmpty && st.song != song {
            let cols = HudCode.shared.songCols(st.song)   // 0: a title in a script the LED font lacks (Tamil, Kannada...), so the speed stays
            song = st.song; songAt = now; songScroll = Double(max(0, cols - 32)) * 80; songMs = cols == 0 ? 0 : cols <= 32 ? 4000 : 800 + songScroll + 1500
        }
        let t = now - songAt
        let rows = (t < songMs ? HudCode.shared.songLED(song, now: min(max(t - 800, 0), songScroll)) : HudCode.shared.led("S|\(st.kmh)")).map { Array($0.utf8) }
        let pitch = W * 0.0036, rx = W * 0.5 - 16 * pitch, ry = H * 0.6   // small and low on the windshield, lit LEDs only
        g.setBlendMode(.plusLighter)
        for j in 0..<8 { for i in 0..<32 where rows[j].count == 32 && rows[j][i] == 49 {
            let x = rx + CGFloat(i) * pitch + pitch / 2, y = ry + CGFloat(j) * pitch + pitch / 2
            g.setAlpha(0.55); g.draw(glow, in: CGRect(x: x - pitch * 1.1, y: y - pitch * 1.1, width: pitch * 2.2, height: pitch * 2.2))
            g.setAlpha(0.9); g.draw(core, in: CGRect(x: x - pitch * 0.45, y: y - pitch * 0.45, width: pitch * 0.9, height: pitch * 0.9))
        } }
        g.setAlpha(1); g.setBlendMode(.normal)
    }
    private static var lowCtx = CGContext(data: nil, width: 32, height: 16, bitsPerComponent: 8, bytesPerRow: 0, space: srgb, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
    private static func visor(_ g: CGContext, _ W: CGFloat, _ H: CGFloat, _ st: State, _ now: Double) {
        let o = oledBox(W, H), banner = now < st.bannerUntil ? st.banner : ""
        let s: [String: Any] = ["connected": true, "playing": true, "title": st.title, "artist": "", "vol": st.regen * 15 / 4, "navSpd": "\(st.kmh)", "navDist": st.nav.map { hudDist($0.dist) } ?? "",
                                "navStreet": st.nav?.street ?? "", "navArr": st.nav?.arr ?? "", "navAt": now, "bannerText": banner, "bannerUntil": banner.isEmpty ? 0 : st.bannerUntil, "mirX": false, "mirY": false, "status": "R\(st.regen)"]
        let key = "\(st.kmh)|\(st.nav?.arr ?? "")|\(s["navDist"]!)|\(st.nav?.street ?? "")|\(banner)|\(st.regen)|\(Int(now / 40))"
        let buf = HudCode.shared.oled(s, now: now, key: key)
        var px = [UInt8](repeating: 0, count: 128 * 64 * 4)
        for p in 0..<8 { for c in 0..<128 { let v = buf[p * 128 + c]; if v == 0 { continue }; for k in 0..<8 where (v >> UInt8(k)) & 1 == 1 { let i = ((p * 8 + k) * 128 + c) * 4; px[i] = 234; px[i + 1] = 242; px[i + 2] = 255; px[i + 3] = 255 } } }
        guard let prov = CGDataProvider(data: Data(px) as CFData), let img = CGImage(width: 128, height: 64, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: 512, space: srgb, bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue), provider: prov, decode: nil, shouldInterpolate: false, intent: .defaultIntent) else { return }
        lowCtx.clear(CGRect(x: 0, y: 0, width: 32, height: 16)); lowCtx.interpolationQuality = .high; lowCtx.draw(img, in: CGRect(x: 0, y: 0, width: 32, height: 16))   // the glow: shrunk 4x and stretched back
        g.saveGState(); g.setBlendMode(.plusLighter); g.setAlpha(0.6); g.interpolationQuality = .high
        if let lo = lowCtx.makeImage() { upright(g, lo, CGRect(x: o.x - o.s * 3, y: o.y - o.s * 3, width: o.w + o.s * 6, height: o.h + o.s * 6)) }
        g.restoreGState()
        g.saveGState(); g.interpolationQuality = .none; upright(g, img, CGRect(x: o.x, y: o.y, width: o.w, height: o.h)); g.restoreGState()
        // the three status LEDs: green all well, amber while regen brakes, red and blue when you are too fast for the bend ahead
        let ph = Int(now / 350) % 2 == 1, red = (255.0, 0.0, 0.0), blue = (0.0, 60.0, 255.0), green = (0.0, 255.0, 60.0), amber = (255.0, 150.0, 0.0)
        let C = st.danger > 1.02 ? [ph ? blue : red, ph ? blue : red, ph ? red : blue] : st.regenOn ? [amber, amber, green] : [green, green, green]
        g.setBlendMode(.plusLighter)
        for (i, (fx, fy)) in [(CGFloat(0.84), CGFloat(0.92)), (0.875, 0.94), (0.16, 0.93)].enumerated() {
            let m = CGPoint(x: W * fx, y: H * fy), c = C[i]
            g.drawRadialGradient(gradient([(0, col(c.0, c.1, c.2, 0.9)), (1, col(c.0, c.1, c.2, 0))]), startCenter: m, startRadius: 0, endCenter: m, endRadius: 26, options: [])
            g.setFillColor(col(c.0, c.1, c.2)); g.fill(CGRect(x: m.x - 3, y: m.y - 3, width: 6, height: 6))
        }
        g.setBlendMode(.normal)
    }
}

// The song that is playing, for the HUDs. macOS gives apps no public way to read the system's Now Playing title, so this asks the players
// themselves through AppleScript every 2 s: Spotify, Music, or a YouTube / YouTube Music tab in Brave, Chrome or Safari, only those that are
// running. macOS asks once per player whether Ghat Roads may do this (Info.plist: NSAppleEventsUsageDescription); nothing is kept or sent.
final class NowPlaying {
    static let shared = NowPlaying()
    var override: String? = nil   // test aid: --song=TEXT
    private let lock = NSLock(); private var current = "", timer: DispatchSourceTimer?
    var title: String { if let o = override { return o }; lock.lock(); defer { lock.unlock() }; return current }
    private static func tabs(_ id: String, _ titleKey: String) -> String {
        "tell application id \"\(id)\"\nrepeat with w in windows\nrepeat with t in tabs of w\nset u to URL of t\nif u contains \"music.youtube.com/watch\" or u contains \"youtube.com/watch\" then return \(titleKey) of t\nend repeat\nend repeat\nend tell"
    }
    private static let players: [(id: String, script: String)] = [
        ("com.spotify.client", "tell application id \"com.spotify.client\" to if player state is playing then return (name of current track) & \" - \" & (artist of current track)"),
        ("com.apple.Music", "tell application id \"com.apple.Music\" to if player state is playing then return (name of current track) & \" - \" & (artist of current track)"),
        ("com.brave.Browser", tabs("com.brave.Browser", "title")), ("com.google.Chrome", tabs("com.google.Chrome", "title")), ("com.apple.Safari", tabs("com.apple.Safari", "name")),
    ]
    func start() {
        guard timer == nil else { return }
        let t = DispatchSource.makeTimerSource(queue: DispatchQueue(label: "nowplaying", qos: .utility))
        t.schedule(deadline: .now() + 1, repeating: 2); t.setEventHandler { [weak self] in self?.poll() }; t.resume(); timer = t
    }
    private func poll() {
        let running = Set(NSWorkspace.shared.runningApplications.compactMap { $0.bundleIdentifier })
        var found = ""
        for p in Self.players where running.contains(p.id) { if let out = Self.run(p.script), !out.isEmpty { found = Self.tidy(out); break } }
        lock.lock(); current = found; lock.unlock()
    }
    private static func run(_ src: String) -> String? {
        let p = Process(), out = Pipe(); p.executableURL = URL(fileURLWithPath: "/usr/bin/osascript"); p.arguments = ["-e", src]; p.standardOutput = out; p.standardError = FileHandle.nullDevice
        do { try p.run() } catch { return nil }
        let data = out.fileHandleForReading.readDataToEndOfFile(); p.waitUntilExit()
        return p.terminationStatus == 0 ? String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines) : nil
    }
    static func tidy(_ s: String) -> String {   // "(2) Kolaveri Di (Official Video) | 3 | Dhanush - YouTube" -> "Kolaveri Di": short, so the car HUD gets back to the speed soon
        var t = s
        for suffix in [" - YouTube Music", " - YouTube"] where t.hasSuffix(suffix) { t = String(t.dropLast(suffix.count)) }
        t = t.replacingOccurrences(of: #"\s*[(\[][^)\]]*[)\]]"#, with: "", options: .regularExpression)   // (2), (Official Video), [4K]
        if let p = t.components(separatedBy: " | ").first(where: { p in p.contains { $0.isASCII && $0.isLetter } }) { t = p }   // song | film | cast: the first part the HUD's letters can show
        return t.trimmingCharacters(in: .whitespaces)
    }
}
