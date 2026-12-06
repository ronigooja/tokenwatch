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
    let gradient = NSGradient(colors: [NSColor(red: 0.13, green: 0.15, blue: 0.19, alpha: 1),
                                       NSColor(red: 0.07, green: 0.08, blue: 0.11, alpha: 1)])!
    gradient.draw(in: body, angle: -90)

    let center = CGPoint(x: s / 2, y: s / 2)
    let radius = body.width * 0.36
    func hexagon(_ r: CGFloat) -> NSBezierPath {
        let path = NSBezierPath()
        for i in 0..<6 {
            let angle = CGFloat(i) * .pi / 3 + .pi / 6
            let p = CGPoint(x: center.x + cos(angle) * r, y: center.y + sin(angle) * r)
            i == 0 ? path.move(to: p) : path.line(to: p)
        }
        path.close()
        path.lineJoinStyle = .round
        return path
    }

    let accent = NSColor(red: 0.42, green: 0.74, blue: 0.70, alpha: 1)
    let outer = hexagon(radius)
    outer.lineWidth = s * 0.03
    accent.withAlphaComponent(0.85).setStroke()
    outer.stroke()

    let inner = hexagon(radius * 0.72)
    inner.lineWidth = s * 0.012
    accent.withAlphaComponent(0.35).setStroke()
    inner.stroke()

    let points: [(CGFloat, CGFloat)] = [(-0.42, -0.26), (-0.18, -0.04), (0.0, -0.16), (0.2, 0.12), (0.42, 0.28)]
    let line = NSBezierPath()
    for (index, point) in points.enumerated() {
        let p = CGPoint(x: center.x + point.0 * radius, y: center.y + point.1 * radius)
        index == 0 ? line.move(to: p) : line.line(to: p)
    }
    line.lineWidth = s * 0.034
    line.lineCapStyle = .round
    line.lineJoinStyle = .round
    NSColor(white: 0.93, alpha: 0.95).setStroke()
    line.stroke()

    let last = points.last!
    let dot = CGPoint(x: center.x + last.0 * radius, y: center.y + last.1 * radius)
    let dotRadius = s * 0.03
    accent.setFill()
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
