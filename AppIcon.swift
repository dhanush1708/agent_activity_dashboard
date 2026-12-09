import AppKit

let destination = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
for pointSize in [16, 32, 128, 256, 512] {
    for scale in [1, 2] {
        let pixels = pointSize * scale
        let bitmap = NSBitmapImageRep(
            bitmapDataPlanes: nil, pixelsWide: pixels, pixelsHigh: pixels,
            bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
            colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0
        )!
        let graphics = NSGraphicsContext(bitmapImageRep: bitmap)!
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = graphics
        let context = graphics.cgContext
        context.scaleBy(x: CGFloat(pixels) / 1024, y: CGFloat(pixels) / 1024)
        context.clear(CGRect(x: 0, y: 0, width: 1024, height: 1024))

        let tile = NSBezierPath(roundedRect: CGRect(x: 104, y: 104, width: 816, height: 816),
                                xRadius: 185, yRadius: 185)
        let highlight = NSColor(srgbRed: 0.22, green: 0.35, blue: 0.58, alpha: 1)
        let shadow = NSColor(srgbRed: 0.08, green: 0.12, blue: 0.25, alpha: 1)
        NSGradient(starting: highlight, ending: shadow)!.draw(in: tile, angle: -55)

        context.setStrokeColor(NSColor(white: 1, alpha: 0.18).cgColor)
        context.setLineWidth(32)
        context.setLineCap(.round)
        context.strokeLineSegments(between: [
            CGPoint(x: 250, y: 360), CGPoint(x: 774, y: 360),
            CGPoint(x: 250, y: 512), CGPoint(x: 774, y: 512),
            CGPoint(x: 250, y: 664), CGPoint(x: 774, y: 664)
        ])

        context.setStrokeColor(NSColor(srgbRed: 0.56, green: 0.95, blue: 0.84, alpha: 1).cgColor)
        context.setLineWidth(59)
        context.setLineJoin(.round)
        context.addLines(between: [
            CGPoint(x: 254, y: 512), CGPoint(x: 350, y: 512), CGPoint(x: 426, y: 660),
            CGPoint(x: 541, y: 366), CGPoint(x: 628, y: 512), CGPoint(x: 770, y: 512)
        ])
        context.strokePath()

        NSGraphicsContext.restoreGraphicsState()
        let suffix = scale == 2 ? "@2x" : ""
        let filename = "icon_\(pointSize)x\(pointSize)\(suffix).png"
        try bitmap.representation(using: .png, properties: [:])!.write(to: destination.appendingPathComponent(filename))
    }
}
