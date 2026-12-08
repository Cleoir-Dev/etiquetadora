import AppKit

// Gera os PNGs do iconset: uma etiqueta branca com código de barras.
let folder = CommandLine.arguments[1]
let sizes: [(String, Int)] = [("16x16", 16), ("16x16@2x", 32), ("32x32", 32), ("32x32@2x", 64), ("128x128", 128),
                              ("128x128@2x", 256), ("256x256", 256), ("256x256@2x", 512), ("512x512", 512), ("512x512@2x", 1024)]
func draw(_ px: Int) -> Data {
    let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: px, pixelsHigh: px, bitsPerSample: 8, samplesPerPixel: 4,
                               hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
    let s = CGFloat(px)
    NSColor(calibratedRed: 0.93, green: 0.30, blue: 0.18, alpha: 1).setFill()
    NSBezierPath(roundedRect: NSRect(x: s * 0.09, y: s * 0.09, width: s * 0.82, height: s * 0.82), xRadius: s * 0.18, yRadius: s * 0.18).fill()
    NSColor.white.setFill()
    NSBezierPath(roundedRect: NSRect(x: s * 0.27, y: s * 0.17, width: s * 0.46, height: s * 0.66), xRadius: s * 0.03, yRadius: s * 0.03).fill()
    NSColor.black.setFill()
    var x = s * 0.32
    for w in [2.0, 1, 3, 1, 2, 4, 1, 2, 1, 3] as [CGFloat] {
        NSRect(x: x, y: s * 0.27, width: w * s * 0.0115, height: s * 0.2).fill()
        x += (w + 1.4) * s * 0.0115
    }
    NSRect(x: s * 0.32, y: s * 0.54, width: s * 0.2, height: s * 0.2).fill()
    NSColor.white.setFill()
    NSRect(x: s * 0.36, y: s * 0.58, width: s * 0.12, height: s * 0.12).fill()
    NSColor.black.setFill()
    NSRect(x: s * 0.4, y: s * 0.62, width: s * 0.04, height: s * 0.04).fill()
    NSGraphicsContext.restoreGraphicsState()
    return rep.representation(using: .png, properties: [:])!
}
for (name, px) in sizes {
    try! draw(px).write(to: URL(fileURLWithPath: "\(folder)/icon_\(name).png"))
}
