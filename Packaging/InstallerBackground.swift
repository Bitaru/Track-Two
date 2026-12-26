import AppKit
import Foundation

enum BackgroundError: Error { case arguments, bitmap, context, gradient, png }

// Allow for different Finder title bar heights without stretching the image.
let canvas = NSSize(width: 680, height: 408)

func color(_ red: CGFloat, _ green: CGFloat, _ blue: CGFloat, _ alpha: CGFloat = 1) -> NSColor {
    NSColor(srgbRed: red, green: green, blue: blue, alpha: alpha)
}

func centeredText(_ text: String, atY centerY: CGFloat, font: NSFont, color: NSColor) {
    let attributes: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: color]
    let size = (text as NSString).size(withAttributes: attributes)
    (text as NSString).draw(at: NSPoint(x: (canvas.width - size.width) / 2, y: centerY - size.height / 2),
                            withAttributes: attributes)
}

// Coordinates are measured from the top left of the Finder content area.
func drawBackground() throws {
    guard let gradient = NSGradient(colors: [
        color(0.965, 0.982, 0.998),
        color(0.925, 0.961, 0.993),
        color(0.949, 0.975, 0.997)
    ]) else { throw BackgroundError.gradient }
    gradient.draw(in: NSRect(origin: .zero, size: canvas), angle: 90)

    // Faint flowing lines stay at the edges, away from the Finder icons and labels.
    let accents = NSBezierPath()
    accents.lineWidth = 2
    accents.lineCapStyle = .round
    accents.move(to: NSPoint(x: -38, y: 121))
    accents.curve(to: NSPoint(x: 100, y: -18),
                  controlPoint1: NSPoint(x: 38, y: 105), controlPoint2: NSPoint(x: 25, y: 14))
    accents.move(to: NSPoint(x: -29, y: 139))
    accents.curve(to: NSPoint(x: 117, y: -12),
                  controlPoint1: NSPoint(x: 57, y: 118), controlPoint2: NSPoint(x: 44, y: 19))
    accents.move(to: NSPoint(x: 714, y: 254))
    accents.curve(to: NSPoint(x: 566, y: 425),
                  controlPoint1: NSPoint(x: 643, y: 269), controlPoint2: NSPoint(x: 649, y: 357))
    accents.move(to: NSPoint(x: 711, y: 236))
    accents.curve(to: NSPoint(x: 548, y: 419),
                  controlPoint1: NSPoint(x: 625, y: 258), controlPoint2: NSPoint(x: 629, y: 356))
    color(0.30, 0.63, 0.91, 0.09).setStroke()
    accents.stroke()

    centeredText("Better together.", atY: 54,
                 font: .systemFont(ofSize: 30, weight: .bold), color: color(0.10, 0.19, 0.29))
    centeredText("One Mac. Two pairs of headphones. One shared moment.", atY: 85,
                 font: .systemFont(ofSize: 15, weight: .medium), color: color(0.31, 0.40, 0.49))

    let arrow = NSBezierPath()
    arrow.lineWidth = 2.5
    arrow.lineCapStyle = .round
    arrow.move(to: NSPoint(x: 286, y: 188))
    arrow.line(to: NSPoint(x: 391, y: 188))
    let dash: [CGFloat] = [0, 7]
    arrow.setLineDash(dash, count: dash.count, phase: 0)
    color(0.24, 0.53, 0.80, 0.75).setStroke()
    arrow.stroke()

    let chevron = NSBezierPath()
    chevron.lineWidth = 2.5
    chevron.lineCapStyle = .round
    chevron.lineJoinStyle = .round
    chevron.move(to: NSPoint(x: 386, y: 180))
    chevron.line(to: NSPoint(x: 394, y: 188))
    chevron.line(to: NSPoint(x: 386, y: 196))
    chevron.stroke()

    centeredText("Drag Track Two into Applications to install.", atY: 325,
                 font: .systemFont(ofSize: 15, weight: .medium), color: color(0.25, 0.35, 0.45))
}

func render(scale: Int, to url: URL) throws {
    guard let bitmap = NSBitmapImageRep(bitmapDataPlanes: nil,
                                        pixelsWide: Int(canvas.width) * scale,
                                        pixelsHigh: Int(canvas.height) * scale,
                                        bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true,
                                        isPlanar: false, colorSpaceName: .deviceRGB,
                                        bytesPerRow: 0, bitsPerPixel: 0) else { throw BackgroundError.bitmap }
    guard let bitmapContext = NSGraphicsContext(bitmapImageRep: bitmap) else { throw BackgroundError.context }
    let context = NSGraphicsContext(cgContext: bitmapContext.cgContext, flipped: true)
    NSGraphicsContext.saveGraphicsState()
    defer { NSGraphicsContext.restoreGraphicsState() }
    NSGraphicsContext.current = context
    context.cgContext.translateBy(x: 0, y: canvas.height * CGFloat(scale))
    context.cgContext.scaleBy(x: CGFloat(scale), y: -CGFloat(scale))
    try drawBackground()
    context.flushGraphics()
    guard let data = bitmap.representation(using: .png, properties: [:]) else { throw BackgroundError.png }
    try data.write(to: url)
}

guard CommandLine.arguments.count == 2, CommandLine.arguments[1].hasPrefix("/") else {
    throw BackgroundError.arguments
}
let directory = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
try render(scale: 1, to: directory.appendingPathComponent("background.png"))
try render(scale: 2, to: directory.appendingPathComponent("background@2x.png"))
