import AppKit

// QuietVPN's mark: a shield holding one calm wave. The outline and filled versions share a
// silhouette, so the menu bar icon keeps its shape and only fills in while connected.
enum Icon {
    // Template image for the menu bar, which macOS tints for light and dark menu bars.
    // A phase draws the wave shifted along its cycle, for the busy animation.
    static func menuBar(connected: Bool, phase: CGFloat? = nil, description: String) -> NSImage {
        let image = make(size: 18, filled: connected, color: .black, phase: phase)
        image.isTemplate = true
        image.accessibilityDescription = description
        return image
    }

    // Dialogs show the application icon. The bundle has no icon file, so set this at launch.
    static var application: NSImage { make(size: 512, filled: true, color: .systemBlue) }

    static func make(size: CGFloat, filled: Bool, color: NSColor, phase: CGFloat? = nil) -> NSImage {
        NSImage(size: NSSize(width: size, height: size), flipped: false) { rect in
            guard let context = NSGraphicsContext.current else { return false }
            let cg = context.cgContext
            cg.saveGState()
            cg.scaleBy(x: rect.width / 100, y: rect.height / 100)
            // Draw in a layer so the wave can be cut out of the filled shield.
            cg.beginTransparencyLayer(auxiliaryInfo: nil)
            color.set()
            let line: CGFloat = 8
            let body = shield(), mark = phase.map(flowingWave) ?? wave()
            for path in [body, mark] {
                path.lineWidth = line
                path.lineJoinStyle = .round
                path.lineCapStyle = .round
            }
            if filled {
                body.fill()
                context.compositingOperation = .destinationOut
                mark.lineWidth = line + 1
                mark.stroke()
                context.compositingOperation = .sourceOver
            } else {
                body.stroke()
                mark.stroke()
            }
            cg.endTransparencyLayer()
            cg.restoreGState()
            return true
        }
    }

    // Paths use a 100 by 100 box with y up, leaving room for the outline's stroke.
    private static func shield() -> NSBezierPath {
        let p = NSBezierPath()
        p.move(to: NSPoint(x: 50, y: 95))
        p.curve(to: NSPoint(x: 88, y: 80), controlPoint1: NSPoint(x: 62, y: 88), controlPoint2: NSPoint(x: 76, y: 83))
        p.line(to: NSPoint(x: 88, y: 52))
        p.curve(to: NSPoint(x: 50, y: 5), controlPoint1: NSPoint(x: 88, y: 28), controlPoint2: NSPoint(x: 70, y: 13))
        p.curve(to: NSPoint(x: 12, y: 52), controlPoint1: NSPoint(x: 30, y: 13), controlPoint2: NSPoint(x: 12, y: 28))
        p.line(to: NSPoint(x: 12, y: 80))
        p.curve(to: NSPoint(x: 50, y: 95), controlPoint1: NSPoint(x: 24, y: 83), controlPoint2: NSPoint(x: 38, y: 88))
        p.close()
        return p
    }

    // A ripple moving through the same span. The ends stay on the centre line, as in the still
    // wave, and the height tapers toward them so the wave seems to flow rather than flip.
    private static func flowingWave(_ phase: CGFloat) -> NSBezierPath {
        let p = NSBezierPath()
        let steps = 40
        for step in 0...steps {
            let t = CGFloat(step) / CGFloat(steps)
            let height = 13 * sin(.pi * t)
            let point = NSPoint(x: 28 + 44 * t, y: 50 + height * sin(2 * .pi * t + phase))
            if step == 0 { p.move(to: point) } else { p.line(to: point) }
        }
        return p
    }

    private static func wave() -> NSBezierPath {
        let p = NSBezierPath()
        p.move(to: NSPoint(x: 28, y: 50))
        p.curve(to: NSPoint(x: 50, y: 50), controlPoint1: NSPoint(x: 34, y: 62), controlPoint2: NSPoint(x: 44, y: 62))
        p.curve(to: NSPoint(x: 72, y: 50), controlPoint1: NSPoint(x: 56, y: 38), controlPoint2: NSPoint(x: 66, y: 38))
        return p
    }
}
