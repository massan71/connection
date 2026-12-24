// Draws the app icon: swift scripts/icon.swift OUTPUT.iconset
import AppKit
let out = URL(fileURLWithPath: CommandLine.arguments[1])
try FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
func draw(_ px: Int) -> Data {
    let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: px, pixelsHigh: px, bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
    NSGraphicsContext.saveGraphicsState(); NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
    let s = CGFloat(px) / 1024, t = NSAffineTransform(); t.scale(by: s); t.concat()
    let body = NSBezierPath(roundedRect: NSRect(x: 100, y: 100, width: 824, height: 824), xRadius: 185, yRadius: 185)
    NSGradient(starting: NSColor(srgbRed: 0.10, green: 0.62, blue: 0.62, alpha: 1), ending: NSColor(srgbRed: 0.07, green: 0.22, blue: 0.42, alpha: 1))!.draw(in: body, angle: -70)
    // Two panes joined by a link
    NSColor.white.setFill()
    for x in [210.0, 574.0] { NSBezierPath(roundedRect: NSRect(x: x, y: 322, width: 240, height: 380), xRadius: 44, yRadius: 44).fill() }
    NSColor(srgbRed: 1, green: 0.74, blue: 0.30, alpha: 1).set()
    let bar = NSBezierPath(); bar.lineWidth = 56; bar.lineCapStyle = .round
    bar.move(to: NSPoint(x: 330, y: 512)); bar.line(to: NSPoint(x: 694, y: 512)); bar.stroke()
    for x in [330.0, 694.0] { NSBezierPath(ovalIn: NSRect(x: x - 58, y: 454, width: 116, height: 116)).fill() }
    NSGraphicsContext.restoreGraphicsState()
    return rep.representation(using: .png, properties: [:])!
}
for base in [16, 32, 128, 256, 512] { for k in [1, 2] { try draw(base * k).write(to: out.appendingPathComponent("icon_\(base)x\(base)\(k == 2 ? "@2x" : "").png")) } }
