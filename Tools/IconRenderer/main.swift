import AppKit

// Renders the app icon into an .iconset directory: a folder with a zipper down its front.
let out = URL(fileURLWithPath: CommandLine.arguments[1])
try? FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)

func render(_ px: Int) -> Data {
    let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: px, pixelsHigh: px, bitsPerSample: 8,
                               samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
                               bytesPerRow: 0, bitsPerPixel: 0)!
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
    let s = CGFloat(px)
    let inset = s * 0.1
    let bg = NSBezierPath(roundedRect: NSRect(x: inset, y: inset, width: s - 2 * inset, height: s - 2 * inset),
                          xRadius: s * 0.18, yRadius: s * 0.18)
    NSGradient(starting: NSColor(calibratedRed: 0.98, green: 0.80, blue: 0.35, alpha: 1),
               ending: NSColor(calibratedRed: 0.93, green: 0.55, blue: 0.16, alpha: 1))!.draw(in: bg, angle: -90)

    // Folder
    let fx = s * 0.2, fw = s * 0.6, fy = s * 0.24, fh = s * 0.44
    let tab = NSBezierPath(roundedRect: NSRect(x: fx, y: fy + fh - s * 0.02, width: fw * 0.42, height: s * 0.1),
                           xRadius: s * 0.03, yRadius: s * 0.03)
    NSColor(calibratedWhite: 1, alpha: 0.85).setFill()
    tab.fill()
    let body = NSBezierPath(roundedRect: NSRect(x: fx, y: fy, width: fw, height: fh), xRadius: s * 0.04, yRadius: s * 0.04)
    NSColor.white.setFill()
    body.fill()

    // Zipper
    let cx = s * 0.5, tooth = s * 0.032
    NSColor(calibratedRed: 0.35, green: 0.25, blue: 0.15, alpha: 1).setFill()
    var y = fy + s * 0.05
    var left = true
    while y < fy + fh - s * 0.04 {
        NSBezierPath(rect: NSRect(x: left ? cx - tooth * 1.6 : cx, y: y, width: tooth * 1.6, height: tooth * 0.8)).fill()
        y += tooth
        left.toggle()
    }
    let pull = NSBezierPath(roundedRect: NSRect(x: cx - s * 0.035, y: fy + s * 0.02, width: s * 0.07, height: s * 0.09),
                            xRadius: s * 0.015, yRadius: s * 0.015)
    pull.fill()
    NSGraphicsContext.restoreGraphicsState()
    return rep.representation(using: .png, properties: [:])!
}

for size in [16, 32, 128, 256, 512] {
    try! render(size).write(to: out.appendingPathComponent("icon_\(size)x\(size).png"))
    try! render(size * 2).write(to: out.appendingPathComponent("icon_\(size)x\(size)@2x.png"))
}
