import AppKit

// A folded page in vermilion. Coordinates use a 1024-unit square at every scale.
enum Mark {
    static let sizes = [16, 32, 128, 256, 512]
    static let ratios = [1, 2]
    static let grid: CGFloat = 1024
    static let tile = NSRect(x: 96, y: 96, width: 832, height: 832)
    static let curve: CGFloat = 192
    static let ink = NSColor(srgbRed: 0.69, green: 0.245, blue: 0.143, alpha: 1)
    static let sun = NSColor(srgbRed: 0.89, green: 0.39, blue: 0.23, alpha: 1)
    static let front = NSColor(srgbRed: 1, green: 0.978, blue: 0.91, alpha: 1)
    static let shade = NSColor(srgbRed: 0.96, green: 0.76, blue: 0.6, alpha: 1)
    static let fold = NSColor(srgbRed: 0.87, green: 0.49, blue: 0.32, alpha: 1)

    static func polygon(_ points: [NSPoint], _ color: NSColor) {
        let path = NSBezierPath()
        path.move(to: points[0])
        points.dropFirst().forEach { path.line(to: $0) }
        path.close()
        color.setFill()
        path.fill()
    }

    static func image(_ pixels: Int) -> Data {
        let bitmap = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: pixels, pixelsHigh: pixels,
            bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
            colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: bitmap)
        let scale = CGFloat(pixels) / grid
        NSGraphicsContext.current?.cgContext.scaleBy(x: scale, y: scale)
        let tilePath = NSBezierPath(roundedRect: tile, xRadius: curve, yRadius: curve)
        NSGraphicsContext.saveGraphicsState()
        let shadow = NSShadow()
        shadow.shadowColor = NSColor.black.withAlphaComponent(0.23)
        shadow.shadowBlurRadius = 19 * scale
        shadow.shadowOffset = NSSize(width: 0, height: -11 * scale)
        shadow.set()
        ink.setFill()
        tilePath.fill()
        NSGraphicsContext.restoreGraphicsState()
        NSGradient(starting: ink, ending: sun)?.draw(in: tilePath, angle: 80)
        polygon([.init(x: 231,y: 360),.init(x: 450,y: 306),.init(x: 792,y: 396),.init(x: 572,y: 460)], shade)
        polygon([.init(x: 231,y: 360),.init(x: 450,y: 445),.init(x: 450,y: 306)], fold)
        polygon([.init(x: 231,y: 360),.init(x: 346,y: 695),.init(x: 529,y: 575),.init(x: 450,y: 445)], front)
        polygon([.init(x: 450,y: 445),.init(x: 529,y: 575),.init(x: 792,y: 717),.init(x: 694,y: 402),.init(x: 450,y: 306)], front)
        polygon([.init(x: 450,y: 445),.init(x: 529,y: 575),.init(x: 450,y: 306)], shade)
        NSGraphicsContext.restoreGraphicsState()
        return bitmap.representation(using: .png, properties: [:])!
    }
}
guard CommandLine.arguments.count == 2 else { exit(EXIT_FAILURE) }
let folder = URL(fileURLWithPath: CommandLine.arguments[1])
for side in Mark.sizes {
    for ratio in Mark.ratios {
        let retina = ratio > 1 ? "@2x" : ""
        let name = "icon_\(side)x\(side)\(retina).png"
        try Mark.image(side * ratio).write(to: folder.appending(path: name))
    }
}
