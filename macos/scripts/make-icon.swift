import AppKit

func render(_ size: Int) -> Data {
    let s = CGFloat(size)
    let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: size, pixelsHigh: size, bitsPerSample: 8,
                               samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
                               bytesPerRow: 0, bitsPerPixel: 0)!
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
    let ctx = NSGraphicsContext.current!.cgContext

    let inset = s * 0.098
    let body = CGRect(x: inset, y: inset, width: s - 2 * inset, height: s - 2 * inset)
    let squircle = NSBezierPath(roundedRect: body, xRadius: body.width * 0.225, yRadius: body.width * 0.225)

    ctx.saveGState()
    ctx.setShadow(offset: CGSize(width: 0, height: -s * 0.012), blur: s * 0.03,
                  color: NSColor.black.withAlphaComponent(0.35).cgColor)
    NSColor.black.setFill()
    squircle.fill()
    ctx.restoreGState()

    ctx.saveGState()
    squircle.addClip()
    let gradient = NSGradient(colors: [NSColor(red: 0.07, green: 0.13, blue: 0.24, alpha: 1),
                                       NSColor(red: 0.02, green: 0.04, blue: 0.10, alpha: 1)])!
    gradient.draw(in: body, angle: -90)

    let center = CGPoint(x: s / 2, y: s / 2)
    let radius = body.width * 0.37
    let disc = CGRect(x: center.x - radius, y: center.y - radius, width: radius * 2, height: radius * 2)

    ctx.saveGState()
    ctx.setShadow(offset: CGSize(width: 0, height: -s * 0.015), blur: s * 0.04,
                  color: NSColor.black.withAlphaComponent(0.5).cgColor)
    NSColor(red: 0.85, green: 0.58, blue: 0.10, alpha: 1).setFill()
    NSBezierPath(ovalIn: disc).fill()
    ctx.restoreGState()

    let rim = NSGradient(colors: [NSColor(red: 1.0, green: 0.88, blue: 0.40, alpha: 1),
                                  NSColor(red: 0.80, green: 0.50, blue: 0.08, alpha: 1)])!
    rim.draw(in: NSBezierPath(ovalIn: disc), angle: -60)

    let faceRadius = radius * 0.80
    let face = NSBezierPath(ovalIn: CGRect(x: center.x - faceRadius, y: center.y - faceRadius,
                                           width: faceRadius * 2, height: faceRadius * 2))
    NSGradient(colors: [NSColor(red: 0.98, green: 0.76, blue: 0.22, alpha: 1),
                        NSColor(red: 0.90, green: 0.62, blue: 0.12, alpha: 1)])!.draw(in: face, angle: 60)
    face.lineWidth = s * 0.008
    NSColor(red: 0.62, green: 0.38, blue: 0.04, alpha: 0.7).setStroke()
    face.stroke()

    let points: [(CGFloat, CGFloat)] = [(-0.55, -0.35), (-0.25, -0.05), (-0.02, -0.22), (0.25, 0.20), (0.55, 0.42)]
    let line = NSBezierPath()
    for (index, point) in points.enumerated() {
        let p = CGPoint(x: center.x + point.0 * faceRadius, y: center.y + point.1 * faceRadius)
        index == 0 ? line.move(to: p) : line.line(to: p)
    }
    line.lineWidth = s * 0.045
    line.lineCapStyle = .round
    line.lineJoinStyle = .round
    NSColor(red: 0.30, green: 0.17, blue: 0.02, alpha: 0.95).setStroke()
    line.stroke()

    let last = points.last!
    let dot = CGPoint(x: center.x + last.0 * faceRadius, y: center.y + last.1 * faceRadius)
    let dotRadius = s * 0.04
    NSColor(red: 0.30, green: 0.17, blue: 0.02, alpha: 1).setFill()
    NSBezierPath(ovalIn: CGRect(x: dot.x - dotRadius, y: dot.y - dotRadius, width: dotRadius * 2, height: dotRadius * 2)).fill()
    ctx.restoreGState()

    NSGraphicsContext.restoreGraphicsState()
    return rep.representation(using: .png, properties: [:])!
}

let out = CommandLine.arguments[1]
try FileManager.default.createDirectory(atPath: out, withIntermediateDirectories: true)
for base in [16, 32, 128, 256, 512] {
    try render(base).write(to: URL(fileURLWithPath: "\(out)/icon_\(base)x\(base).png"))
    try render(base * 2).write(to: URL(fileURLWithPath: "\(out)/icon_\(base)x\(base)@2x.png"))
}
