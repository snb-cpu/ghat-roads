// Draws the Ghat Roads app icon (1024 x 1024 PNG): a neon ghat road winding up to a pink horizon under the disco moon and the northern lights.
// Usage: swift make-icon.swift icon.png   (build-app.sh turns it into AppIcon.icns)
import AppKit

let S: CGFloat = 1024
let out = CommandLine.arguments.count > 1 ? CommandLine.arguments[1] : "icon.png"
func rgb(_ r: CGFloat, _ g: CGFloat, _ b: CGFloat, _ a: CGFloat = 1) -> NSColor { NSColor(srgbRed: r, green: g, blue: b, alpha: a) }
func glow(_ c: NSColor, _ at: NSPoint, _ rx: CGFloat, _ ry: CGFloat) {   // a soft oval of light
    NSGraphicsContext.saveGraphicsState()
    let t = NSAffineTransform(); t.translateX(by: at.x, yBy: at.y); t.scaleX(by: 1, yBy: ry / rx); t.concat()
    NSGradient(colors: [c, c.withAlphaComponent(0)])!.draw(fromCenter: .zero, radius: 0, toCenter: .zero, radius: rx, options: [])
    NSGraphicsContext.restoreGraphicsState()
}
let img = NSImage(size: NSSize(width: S, height: S), flipped: false) { _ in
    let body = NSRect(x: 100, y: 100, width: 824, height: 824), shape = NSBezierPath(roundedRect: body, xRadius: 186, yRadius: 186)
    NSGraphicsContext.saveGraphicsState()
    let sh = NSShadow(); sh.shadowColor = rgb(0, 0, 0, 0.45); sh.shadowBlurRadius = 28; sh.shadowOffset = NSSize(width: 0, height: -12); sh.set()
    rgb(0.03, 0.02, 0.08).setFill(); shape.fill()
    NSGraphicsContext.restoreGraphicsState()
    NSGraphicsContext.saveGraphicsState(); shape.addClip()
    let horizon: CGFloat = 520
    // the sky: indigo down to a hot pink horizon
    NSGradient(colorsAndLocations: (rgb(0.02, 0.015, 0.09), 0), (rgb(0.16, 0.04, 0.36), 0.45), (rgb(0.62, 0.1, 0.62), 0.8), (rgb(1, 0.3, 0.6), 1))!
        .draw(in: NSRect(x: 100, y: horizon, width: 824, height: 924 - horizon), angle: -90)
    // the northern lights, top of the sky only
    for (x, y, rx, ry, a) in [(300, 850, 120, 150, 0.55), (430, 880, 80, 190, 0.5), (560, 840, 110, 130, 0.4), (250, 800, 70, 120, 0.35)] as [(CGFloat, CGFloat, CGFloat, CGFloat, CGFloat)] {
        glow(rgb(0.0, 0.9, 0.75, a), NSPoint(x: x, y: y), rx, ry)
    }
    glow(rgb(0.2, 0.4, 1, 0.3), NSPoint(x: 420, y: 800), 300, 160)
    // the disco moon
    let moon = NSRect(x: 640, y: 660, width: 150, height: 150)
    glow(rgb(0.7, 0.85, 1, 0.5), NSPoint(x: moon.midX, y: moon.midY), 170, 170)
    NSGraphicsContext.saveGraphicsState(); NSBezierPath(ovalIn: moon).addClip()
    NSGradient(colors: [rgb(0.95, 0.97, 1), rgb(0.6, 0.66, 0.8)])!.draw(in: moon, angle: -60)
    rgb(0.25, 0.28, 0.4, 0.8).setStroke()
    for k in 1..<6 {   // mirror tiles
        let f = CGFloat(k) / 6
        let h = NSBezierPath(); h.move(to: NSPoint(x: moon.minX, y: moon.minY + f * 150)); h.line(to: NSPoint(x: moon.maxX, y: moon.minY + f * 150)); h.lineWidth = 2; h.stroke()
        let v = NSBezierPath(ovalIn: NSRect(x: moon.midX - 75 * abs(1 - 2 * f), y: moon.minY, width: 150 * abs(1 - 2 * f), height: 150)); v.lineWidth = 2; v.stroke()
    }
    NSGraphicsContext.restoreGraphicsState()
    // far hills against the glow
    func ridge(_ pts: [(CGFloat, CGFloat)], _ fill: NSColor, _ edge: NSColor) {
        let p = NSBezierPath(); p.move(to: NSPoint(x: 100, y: horizon - 4))
        for q in pts { p.line(to: NSPoint(x: q.0, y: q.1)) }
        p.line(to: NSPoint(x: 924, y: horizon - 4)); p.close(); fill.setFill(); p.fill()
        let l = NSBezierPath(); l.move(to: NSPoint(x: pts[0].0, y: pts[0].1)); for q in pts.dropFirst() { l.line(to: NSPoint(x: q.0, y: q.1)) }
        edge.setStroke(); l.lineWidth = 4; l.stroke()
    }
    ridge([(100, 560), (200, 612), (290, 580), (390, 640), (480, 590), (560, 606), (660, 570), (760, 600), (850, 566), (924, 590)], rgb(0.3, 0.08, 0.45), rgb(0.85, 0.3, 1, 0.9))
    ridge([(100, 530), (180, 560), (300, 536), (420, 566), (540, 540), (700, 556), (820, 534), (924, 548)], rgb(0.14, 0.04, 0.26), rgb(0.1, 0.85, 1, 0.9))
    // the ground
    NSGradient(colors: [rgb(0.04, 0.02, 0.1), rgb(0.1, 0.03, 0.2)])!.draw(in: NSRect(x: 100, y: 100, width: 824, height: horizon - 100), angle: 90)
    // the road: one hairpin on the way up, wide at the bottom, a thread at the horizon
    func road(_ u: CGFloat) -> (c: NSPoint, w: CGFloat) {   // centre line and half-width along it, 0 (near) ... 1 (horizon)
        let t = min(max(u, 0), 1)
        let y = 100 + (horizon - 100) * (1 - pow(1 - t, 1.7))
        let x = 512 + 250 * sin(t * 2.6 * .pi) * (1 - t) * (1 - t) + 40 * t
        return (NSPoint(x: x, y: y), 190 * pow(1 - t, 1.9) + 5)
    }
    let n = 80, asphalt = NSBezierPath(), left = NSBezierPath(), right = NSBezierPath()
    for k in 0...n { let r = road(CGFloat(k) / CGFloat(n)), p = NSPoint(x: r.c.x - r.w, y: r.c.y); if k == 0 { asphalt.move(to: p); left.move(to: p) } else { asphalt.line(to: p); left.line(to: p) } }
    for k in (0...n).reversed() { let r = road(CGFloat(k) / CGFloat(n)), p = NSPoint(x: r.c.x + r.w, y: r.c.y); asphalt.line(to: p); if k == n { right.move(to: p) } else { right.line(to: p) } }
    asphalt.close(); rgb(0.035, 0.03, 0.07).setFill(); asphalt.fill()
    for (path, _) in [(left, 0), (right, 1)] {   // cyan rails, with their glow
        rgb(0, 0.85, 1, 0.25).setStroke(); path.lineWidth = 26; path.lineJoinStyle = .round; path.stroke()
        rgb(0.1, 0.9, 1).setStroke(); path.lineWidth = 9; path.stroke()
    }
    for k in stride(from: 0, to: n, by: 6) {   // orange centre dashes
        let a = road(CGFloat(k) / CGFloat(n)), b = road(CGFloat(k + 3) / CGFloat(n)), d = NSBezierPath()
        d.move(to: a.c); d.line(to: b.c); d.lineWidth = max(3, a.w * 0.09); d.lineCapStyle = .round; rgb(1, 0.55, 0.05).setStroke(); d.stroke()
    }
    NSGraphicsContext.restoreGraphicsState()
    rgb(1, 1, 1, 0.14).setStroke(); let rim = NSBezierPath(roundedRect: body.insetBy(dx: 2, dy: 2), xRadius: 184, yRadius: 184); rim.lineWidth = 4; rim.stroke()
    return true
}
let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(S), pixelsHigh: Int(S), bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
rep.size = NSSize(width: S, height: S)
NSGraphicsContext.saveGraphicsState(); NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
img.draw(in: NSRect(x: 0, y: 0, width: S, height: S)); NSGraphicsContext.restoreGraphicsState()
try! rep.representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: out))
