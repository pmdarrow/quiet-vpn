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

    // Google's "G" in its own colors, for the Google sign-in windows. It is Google's trademark.
    static var google: NSImage {
        NSImage(data: Data("""
        <svg xmlns="http://www.w3.org/2000/svg" width="48" height="48" viewBox="0 0 48 48">
        <path fill="#EA4335" d="M24 9.5c3.54 0 6.71 1.22 9.21 3.6l6.85-6.85C35.9 2.38 30.47 0 24 0 14.62 0 6.51 5.38 2.56 13.22l7.98 6.19C12.43 13.72 17.74 9.5 24 9.5z"/>
        <path fill="#4285F4" d="M46.98 24.55c0-1.57-.15-3.09-.38-4.55H24v9.02h12.94c-.58 2.96-2.26 5.48-4.78 7.18l7.73 6c4.51-4.18 7.09-10.36 7.09-17.65z"/>
        <path fill="#FBBC05" d="M10.53 28.59c-.48-1.45-.76-2.99-.76-4.59s.27-3.14.76-4.59l-7.98-6.19C.92 16.46 0 20.12 0 24c0 3.88.92 7.54 2.56 10.78l7.97-6.19z"/>
        <path fill="#34A853" d="M24 48c6.48 0 11.93-2.13 15.89-5.81l-7.73-6c-2.15 1.45-4.92 2.3-8.16 2.3-6.26 0-11.57-4.22-13.47-9.91l-7.98 6.19C6.51 42.62 14.62 48 24 48z"/>
        </svg>
        """.utf8)) ?? NSImage()
    }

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
