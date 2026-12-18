// Renders Diskey's app icon: a disk platter with a keyhole ("Disk" + "Key").
// Usage: swift Resources/make-icon.swift Resources/AppIcon.icns
import AppKit

func render(_ size: CGFloat) -> Data {
    let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(size), pixelsHigh: Int(size),
                               bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                               colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
    let ctx = NSGraphicsContext.current!.cgContext
    let s = size / 1024

    // macOS icon grid: 824pt body inset in a 1024 canvas, with a soft shadow.
    let body = CGRect(x: 100 * s, y: 100 * s, width: 824 * s, height: 824 * s)
    let shape = CGPath(roundedRect: body, cornerWidth: 185 * s, cornerHeight: 185 * s, transform: nil)
    ctx.saveGState()
    ctx.setShadow(offset: CGSize(width: 0, height: -10 * s), blur: 24 * s, color: NSColor.black.withAlphaComponent(0.3).cgColor)
    ctx.addPath(shape); ctx.setFillColor(NSColor.black.cgColor); ctx.fillPath()
    ctx.restoreGState()

    ctx.saveGState()
    ctx.addPath(shape); ctx.clip()
    let background = CGGradient(colorsSpace: CGColorSpaceCreateDeviceRGB(), colors: [
        NSColor(srgbRed: 0.33, green: 0.45, blue: 0.98, alpha: 1).cgColor,
        NSColor(srgbRed: 0.10, green: 0.71, blue: 0.80, alpha: 1).cgColor
    ] as CFArray, locations: [0, 1])!
    ctx.drawLinearGradient(background, start: CGPoint(x: body.minX, y: body.maxY), end: CGPoint(x: body.maxX, y: body.minY), options: [])

    // Disk platter.
    let center = CGPoint(x: 512 * s, y: 512 * s)
    let radius = 290 * s
    ctx.setShadow(offset: CGSize(width: 0, height: -8 * s), blur: 20 * s, color: NSColor.black.withAlphaComponent(0.25).cgColor)
    ctx.addEllipse(in: CGRect(x: center.x - radius, y: center.y - radius, width: radius * 2, height: radius * 2))
    ctx.setFillColor(NSColor.white.withAlphaComponent(0.96).cgColor)
    ctx.fillPath()
    ctx.setShadow(offset: .zero, blur: 0, color: nil)

    // Track rings.
    ctx.setStrokeColor(NSColor(srgbRed: 0.33, green: 0.45, blue: 0.98, alpha: 0.18).cgColor)
    ctx.setLineWidth(10 * s)
    for ring in [235, 185] as [CGFloat] {
        let r = ring * s
        ctx.strokeEllipse(in: CGRect(x: center.x - r, y: center.y - r, width: r * 2, height: r * 2))
    }

    // Keyhole.
    let keyhole = CGMutablePath()
    let headRadius = 62 * s
    let head = CGPoint(x: center.x, y: center.y + 42 * s)
    keyhole.addEllipse(in: CGRect(x: head.x - headRadius, y: head.y - headRadius, width: headRadius * 2, height: headRadius * 2))
    keyhole.move(to: CGPoint(x: center.x - 30 * s, y: head.y - 20 * s))
    keyhole.addLine(to: CGPoint(x: center.x - 52 * s, y: center.y - 120 * s))
    keyhole.addQuadCurve(to: CGPoint(x: center.x + 52 * s, y: center.y - 120 * s), control: CGPoint(x: center.x, y: center.y - 132 * s))
    keyhole.addLine(to: CGPoint(x: center.x + 30 * s, y: head.y - 20 * s))
    keyhole.closeSubpath()
    ctx.addPath(keyhole)
    let keyColors = CGGradient(colorsSpace: CGColorSpaceCreateDeviceRGB(), colors: [
        NSColor(srgbRed: 0.20, green: 0.30, blue: 0.80, alpha: 1).cgColor,
        NSColor(srgbRed: 0.05, green: 0.50, blue: 0.62, alpha: 1).cgColor
    ] as CFArray, locations: [0, 1])!
    ctx.clip()
    ctx.drawLinearGradient(keyColors, start: CGPoint(x: center.x, y: center.y + 110 * s), end: CGPoint(x: center.x, y: center.y - 130 * s), options: [])
    ctx.restoreGState()

    NSGraphicsContext.restoreGraphicsState()
    return rep.representation(using: .png, properties: [:])!
}

let output = URL(fileURLWithPath: CommandLine.arguments.count > 1 ? CommandLine.arguments[1] : "AppIcon.icns")
let iconset = FileManager.default.temporaryDirectory.appendingPathComponent("Diskey-\(UUID().uuidString).iconset")
try FileManager.default.createDirectory(at: iconset, withIntermediateDirectories: true)
for base in [16, 32, 128, 256, 512] {
    try render(CGFloat(base)).write(to: iconset.appendingPathComponent("icon_\(base)x\(base).png"))
    try render(CGFloat(base * 2)).write(to: iconset.appendingPathComponent("icon_\(base)x\(base)@2x.png"))
}
let task = Process()
task.executableURL = URL(fileURLWithPath: "/usr/bin/iconutil")
task.arguments = ["-c", "icns", iconset.path, "-o", output.path]
try task.run(); task.waitUntilExit()
try? FileManager.default.removeItem(at: iconset)
exit(task.terminationStatus)
