import AppKit

// Draws the app icon. Run: swift make_icon.swift <folder>.iconset
let folder = URL(fileURLWithPath: CommandLine.arguments[1])
try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)

func draw(pixels: Int) throws -> Data {
    guard let bitmap = NSBitmapImageRep(
        bitmapDataPlanes: nil, pixelsWide: pixels, pixelsHigh: pixels, bitsPerSample: 8, samplesPerPixel: 4,
        hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)
    else { throw CocoaError(.fileWriteUnknown) }
    NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: bitmap)

    // All numbers are on Apple's 1024 point icon grid: an 824 point body with a margin.
    let scale = NSAffineTransform()
    scale.scale(by: CGFloat(pixels) / 1024)
    scale.concat()

    let body = NSBezierPath(roundedRect: NSRect(x: 100, y: 100, width: 824, height: 824), xRadius: 185, yRadius: 185)
    NSGradient(
        starting: NSColor(red: 0.07, green: 0.08, blue: 0.11, alpha: 1),
        ending: NSColor(red: 0.19, green: 0.21, blue: 0.28, alpha: 1)
    )?.draw(in: body, angle: 90)

    let bars: [(height: CGFloat, color: NSColor)] = [
        (300, .systemGreen), (470, .systemBlue), (390, .systemOrange), (560, .systemPink),
    ]
    for (index, bar) in bars.enumerated() {
        bar.color.setFill()
        let rect = NSRect(x: 232 + CGFloat(index) * 150, y: 232, width: 110, height: bar.height)
        NSBezierPath(roundedRect: rect, xRadius: 40, yRadius: 40).fill()
    }

    guard let png = bitmap.representation(using: .png, properties: [:]) else { throw CocoaError(.fileWriteUnknown) }
    return png
}

for size in [16, 32, 128, 256, 512] {
    try draw(pixels: size).write(to: folder.appendingPathComponent("icon_\(size)x\(size).png"))
    try draw(pixels: size * 2).write(to: folder.appendingPathComponent("icon_\(size)x\(size)@2x.png"))
}
