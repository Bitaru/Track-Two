import AppKit
import Foundation

enum IconError: Error { case arguments, bitmap, context, gradient, png }

// Vector trace of “Staggered white tracks on blue”, in a 1024-point, bottom-up canvas.
func drawIcon() throws {
    let tile = NSBezierPath(roundedRect: NSRect(x: 72, y: 72, width: 880, height: 880),
                            xRadius: 230, yRadius: 230)
    guard let blue = NSGradient(colors: [
        NSColor(srgbRed: 0.055, green: 0.545, blue: 0.98, alpha: 1),
        NSColor(srgbRed: 0.005, green: 0.39, blue: 0.95, alpha: 1),
        NSColor(srgbRed: 0, green: 0.305, blue: 0.88, alpha: 1)
    ]) else { throw IconError.gradient }
    blue.draw(in: tile, angle: -90)

    let tracks = NSBezierPath()
    tracks.lineWidth = 74
    tracks.lineCapStyle = .round
    tracks.move(to: NSPoint(x: 352, y: 644))
    tracks.line(to: NSPoint(x: 726, y: 644))
    tracks.curve(to: NSPoint(x: 796, y: 574),
                 controlPoint1: NSPoint(x: 765, y: 644), controlPoint2: NSPoint(x: 796, y: 613))
    tracks.line(to: NSPoint(x: 796, y: 553))

    tracks.move(to: NSPoint(x: 682, y: 393))
    tracks.line(to: NSPoint(x: 294, y: 393))
    tracks.curve(to: NSPoint(x: 224, y: 463),
                 controlPoint1: NSPoint(x: 255, y: 393), controlPoint2: NSPoint(x: 224, y: 424))
    tracks.line(to: NSPoint(x: 224, y: 482))
    NSColor.white.setStroke()
    tracks.stroke()
}

func render(size: Int, to url: URL) throws {
    guard let bitmap = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: size, pixelsHigh: size,
                                        bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true,
                                        isPlanar: false, colorSpaceName: .deviceRGB,
                                        bytesPerRow: 0, bitsPerPixel: 0) else { throw IconError.bitmap }
    guard let context = NSGraphicsContext(bitmapImageRep: bitmap) else { throw IconError.context }
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = context
    let transform = NSAffineTransform()
    transform.scale(by: CGFloat(size) / 1024)
    transform.concat()
    try drawIcon()
    context.flushGraphics()
    NSGraphicsContext.restoreGraphicsState()
    guard let data = bitmap.representation(using: .png, properties: [:]) else { throw IconError.png }
    try data.write(to: url)
}

func makeIconset() throws {
    guard CommandLine.arguments.count == 2 else { throw IconError.arguments }
    let directory = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    for size in [16, 32, 128, 256, 512] {
        for scale in [1, 2] {
            let suffix = scale == 2 ? "@2x" : ""
            try render(size: size * scale, to: directory.appendingPathComponent("icon_\(size)x\(size)\(suffix).png"))
        }
    }
}

try makeIconset()
