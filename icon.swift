import AppKit
// Draws the app icon: a clock-with-arrow symbol on a blue rounded square
let dir = CommandLine.arguments[1]
for (n, px) in [("16x16", 16), ("16x16@2x", 32), ("32x32", 32), ("32x32@2x", 64), ("128x128", 128), ("128x128@2x", 256), ("256x256", 256), ("256x256@2x", 512), ("512x512", 512), ("512x512@2x", 1024)] {
    let r = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: px, pixelsHigh: px, bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
    NSGraphicsContext.saveGraphicsState(); NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: r)
    // Apple icon grid: an 824 rounded square on a 1024 canvas
    let s = CGFloat(px), b = NSRect(x: s * 0.098, y: s * 0.098, width: s * 0.804, height: s * 0.804)
    let shape = NSBezierPath(roundedRect: b, xRadius: s * 0.181, yRadius: s * 0.181)
    NSGradient(starting: NSColor(red: 0.25, green: 0.62, blue: 1, alpha: 1), ending: NSColor(red: 0.10, green: 0.32, blue: 0.92, alpha: 1))!.draw(in: shape, angle: -90)
    let c = NSImage.SymbolConfiguration(pointSize: s * 0.42, weight: .semibold).applying(.init(paletteColors: [.white]))
    if let g = NSImage(systemSymbolName: "clock.arrow.circlepath", accessibilityDescription: nil)?.withSymbolConfiguration(c) {
        g.draw(in: NSRect(x: (s - g.size.width) / 2, y: (s - g.size.height) / 2, width: g.size.width, height: g.size.height))
    }
    NSGraphicsContext.restoreGraphicsState()
    try! r.representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: "\(dir)/icon_\(n).png"))
}
