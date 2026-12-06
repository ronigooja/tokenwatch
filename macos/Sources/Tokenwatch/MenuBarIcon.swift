import AppKit

enum MenuBarIcon {
    static let normal = make(unread: false)
    static let unread = make(unread: true)

    private static func make(unread: Bool) -> NSImage {
        let image = NSImage(size: NSSize(width: 18, height: 18), flipped: false) { _ in
            let center = CGPoint(x: 9, y: 9)
            let radius: CGFloat = 7
            let hexagon = NSBezierPath()
            for i in 0..<6 {
                let angle = CGFloat(i) * .pi / 3 + .pi / 2
                let point = CGPoint(x: center.x + cos(angle) * radius, y: center.y + sin(angle) * radius)
                i == 0 ? hexagon.move(to: point) : hexagon.line(to: point)
            }
            hexagon.close()
            hexagon.lineWidth = 1.2
            hexagon.lineJoinStyle = .round
            NSColor.black.setStroke()
            hexagon.stroke()

            let offsets: [(CGFloat, CGFloat)] = [(-2.4, -1.4), (-0.8, 0.2), (0.4, -0.3), (2.2, 1.9)]
            let points = offsets.map { CGPoint(x: center.x + $0.0, y: center.y + $0.1) }
            let line = NSBezierPath()
            for (index, point) in points.enumerated() {
                index == 0 ? line.move(to: point) : line.line(to: point)
            }
            line.lineWidth = 1.3
            line.lineCapStyle = .round
            line.lineJoinStyle = .round
            line.stroke()

            let end = points[points.count - 1]
            NSBezierPath(ovalIn: CGRect(x: end.x - 1.1, y: end.y - 1.1, width: 2.2, height: 2.2)).fill()

            if unread {
                NSBezierPath(ovalIn: CGRect(x: 14.2 - 2.4, y: 14.2 - 2.4, width: 4.8, height: 4.8)).fill()
            }
            return true
        }
        image.isTemplate = true
        return image
    }
}
