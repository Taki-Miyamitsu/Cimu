import Cocoa

let S: CGFloat = 1024
func c(_ hex: UInt32, _ a: CGFloat = 1) -> NSColor {
    NSColor(srgbRed: CGFloat((hex >> 16) & 0xFF) / 255, green: CGFloat((hex >> 8) & 0xFF) / 255, blue: CGFloat(hex & 0xFF) / 255, alpha: a)
}
let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(S), pixelsHigh: Int(S), bitsPerSample: 8, samplesPerPixel: 4,
                           hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
NSGraphicsContext.saveGraphicsState()
NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
let ctx = NSGraphicsContext.current!.cgContext
// top-down coordinates
ctx.translateBy(x: 0, y: S); ctx.scaleBy(x: 1, y: -1)

// --- squircle body (macOS grid: 824 pt body, 100 pt margin) ---
let body = CGRect(x: 100, y: 100, width: 824, height: 824)
let bodyPath = NSBezierPath(roundedRect: body, xRadius: 186, yRadius: 186)

// drop shadow
ctx.saveGState()
ctx.setShadow(offset: CGSize(width: 0, height: -12), blur: 28, color: NSColor.black.withAlphaComponent(0.35).cgColor)
c(0x1A1440).setFill(); bodyPath.fill()
ctx.restoreGState()

ctx.saveGState()
bodyPath.addClip()
// background gradient: indigo -> deep navy
NSGradient(colors: [c(0x4A33A8), c(0x221A66), c(0x0D1236)], atLocations: [0, 0.5, 1], colorSpace: .sRGB)!
    .draw(from: NSPoint(x: 100, y: 100), to: NSPoint(x: 924, y: 924), options: [])
// warm glow behind the lyric strip
let glow = NSGradient(colors: [c(0xFF7A59, 0.45), c(0xFF7A59, 0)])!
glow.draw(fromCenter: NSPoint(x: 430, y: 400), radius: 0, toCenter: NSPoint(x: 430, y: 400), radius: 420, options: [])
// subtle top sheen, fading out downwards
NSGradient(colors: [NSColor.white.withAlphaComponent(0.10), NSColor.white.withAlphaComponent(0)])!
    .draw(from: NSPoint(x: 512, y: 100), to: NSPoint(x: 512, y: 420), options: [])

// --- "menu bar" strip ---
let strip = CGRect(x: 160, y: 300, width: 704, height: 176)
let stripPath = NSBezierPath(roundedRect: strip, xRadius: 88, yRadius: 88)
NSColor.white.withAlphaComponent(0.13).setFill(); stripPath.fill()
NSColor.white.withAlphaComponent(0.22).setStroke(); stripPath.lineWidth = 3; stripPath.stroke()

// music note in the strip
if let note = NSImage(systemSymbolName: "music.note", accessibilityDescription: nil)?
    .withSymbolConfiguration(.init(pointSize: 96, weight: .bold)) {
    let r = CGRect(x: 214, y: 332, width: 82, height: 112)
    let tinted = NSImage(size: note.size, flipped: false) { rect in
        note.draw(in: rect); NSColor.white.set(); rect.fill(using: .sourceAtop); return true }
    ctx.saveGState()
    ctx.translateBy(x: 0, y: r.midY * 2); ctx.scaleBy(x: 1, y: -1)   // undo flip for image drawing
    tinted.draw(in: r)
    ctx.restoreGState()
}

// lyric "words" as pills, karaoke-filled
let words: [CGFloat] = [118, 76, 150, 96]
let pillH: CGFloat = 52, gap: CGFloat = 22
var x: CGFloat = 330
let y = strip.midY - pillH / 2
let sungUntil: CGFloat = 330 + 118 + gap + 76 + gap + 150 * 0.55   // boundary mid-way through word 3
let warm = NSGradient(colors: [c(0xFF5F6D), c(0xFFC371)])!
for w in words {
    let r = CGRect(x: x, y: y, width: w, height: pillH)
    let p = NSBezierPath(roundedRect: r, xRadius: pillH / 2, yRadius: pillH / 2)
    NSColor.white.withAlphaComponent(0.28).setFill(); p.fill()
    if sungUntil > r.minX {
        ctx.saveGState()
        p.addClip()
        NSBezierPath(rect: CGRect(x: r.minX, y: r.minY, width: min(r.width, sungUntil - r.minX), height: r.height)).addClip()
        warm.draw(in: CGRect(x: 330, y: r.minY, width: sungUntil - 330, height: r.height), angle: 0)
        ctx.restoreGState()
    }
    x += w + gap
}
// glowing playhead dot at the boundary
ctx.saveGState()
ctx.setShadow(offset: .zero, blur: 24, color: c(0xFFC371, 0.9).cgColor)
c(0xFFF3E0).setFill()
NSBezierPath(ovalIn: CGRect(x: sungUntil - 9, y: strip.midY - 9, width: 18, height: 18)).fill()
ctx.restoreGState()

// --- equalizer bars below ---
let bars: [CGFloat] = [70, 130, 190, 110, 160, 90, 140, 60]
let barW: CGFloat = 38, barGap: CGFloat = 26
var bx = (S - (CGFloat(bars.count) * barW + CGFloat(bars.count - 1) * barGap)) / 2
let baseY: CGFloat = 744
for (i, h) in bars.enumerated() {
    let r = CGRect(x: bx, y: baseY - h, width: barW, height: h)
    let p = NSBezierPath(roundedRect: r, xRadius: barW / 2, yRadius: barW / 2)
    let lit = i < 4
    if lit { ctx.saveGState(); p.addClip(); warm.draw(in: r, angle: 90); ctx.restoreGState() }
    else { NSColor.white.withAlphaComponent(0.22).setFill(); p.fill() }
    bx += barW + barGap
}
ctx.restoreGState()
// inner edge highlight
NSColor.white.withAlphaComponent(0.10).setStroke()
let edge = NSBezierPath(roundedRect: body.insetBy(dx: 1.5, dy: 1.5), xRadius: 185, yRadius: 185); edge.lineWidth = 3; edge.stroke()

NSGraphicsContext.restoreGraphicsState()
try! rep.representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: CommandLine.arguments[1]))
