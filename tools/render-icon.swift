import AppKit

guard CommandLine.arguments.count == 3,
      let image = NSImage(contentsOfFile: CommandLine.arguments[1]),
      let bitmap = NSBitmapImageRep(
        bitmapDataPlanes: nil, pixelsWide: 1024, pixelsHigh: 1024,
        bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true,
        isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0),
      let context = NSGraphicsContext(bitmapImageRep: bitmap) else {
    fatalError("Usage: render-icon.swift source.svg output.png")
}

bitmap.size = NSSize(width: 1024, height: 1024)
NSGraphicsContext.saveGraphicsState()
NSGraphicsContext.current = context
context.imageInterpolation = .high
// macOS 26+ shows icons that are not a full rounded square shrunk on a grey tile, so the art sits on a
// full-bleed tile in the standard 824-point body of the 1024-point icon grid.
let tile = NSRect(x: 100, y: 100, width: 824, height: 824)
let shape = NSBezierPath(roundedRect: tile, xRadius: 185, yRadius: 185)
NSGradient(starting: NSColor(srgbRed: 0x20 / 255.0, green: 0x28 / 255.0, blue: 0x32 / 255.0, alpha: 1),
           ending: NSColor(srgbRed: 0x04 / 255.0, green: 0x06 / 255.0, blue: 0x09 / 255.0, alpha: 1))!
    .draw(in: shape, angle: -90)
image.draw(in: tile.insetBy(dx: 40, dy: 40), from: .zero, operation: .sourceOver, fraction: 1)
NSGraphicsContext.restoreGraphicsState()

guard let png = bitmap.representation(using: .png, properties: [:]) else {
    fatalError("Could not encode application icon")
}
try png.write(to: URL(fileURLWithPath: CommandLine.arguments[2]))
