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
    let radius = body.width * 0.34
    let ring = NSBezierPath(ovalIn: CGRect(x: center.x - radius, y: center.y - radius, width: radius * 2, height: radius * 2))
    ring.lineWidth = s * 0.028
    NSColor(red: 0.30, green: 0.85, blue: 0.75, alpha: 0.9).setStroke()
    ring.stroke()

    let ticks = NSBezierPath()
    for i in 0..<12 {
        let angle = CGFloat(i) * .pi / 6
        let outer = radius * 1.0, inner = radius * (i % 3 == 0 ? 0.86 : 0.92)
        ticks.move(to: CGPoint(x: center.x + sin(angle) * inner, y: center.y + cos(angle) * inner))
        ticks.line(to: CGPoint(x: center.x + sin(angle) * outer, y: center.y + cos(angle) * outer))
    }
    ticks.lineWidth = s * 0.012
    NSColor(white: 1, alpha: 0.35).setStroke()
    ticks.stroke()

    let points: [(CGFloat, CGFloat)] = [(-0.62, -0.30), (-0.30, -0.08), (-0.08, -0.22), (0.20, 0.14), (0.62, 0.34)]
    let line = NSBezierPath()
    for (index, point) in points.enumerated() {
        let p = CGPoint(x: center.x + point.0 * radius, y: center.y + point.1 * radius)
        index == 0 ? line.move(to: p) : line.line(to: p)
    }
    line.lineWidth = s * 0.04
    line.lineCapStyle = .round
    line.lineJoinStyle = .round
    NSColor(red: 0.40, green: 0.95, blue: 0.55, alpha: 1).setStroke()
    line.stroke()

    let last = points.last!
    let dot = CGPoint(x: center.x + last.0 * radius, y: center.y + last.1 * radius)
    let dotRadius = s * 0.034
    NSColor.white.setFill()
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
