import AppKit

/// The menu bar hat. A dot means updates are waiting; a filled hat means something is blocked.
enum HatIcon {
    static let calm = draw(filled: false, dot: false), waiting = draw(filled: false, dot: true), blocking = draw(filled: true, dot: false)

    private static func draw(filled: Bool, dot: Bool) -> NSImage {
        let image = NSImage(size: NSSize(width: 20, height: 18), flipped: false) { _ in
            let crown = NSBezierPath()
            crown.move(to: .init(x: 5.4, y: 4.6)); crown.line(to: .init(x: 4.7, y: 14.2))
            crown.curve(to: .init(x: 15.3, y: 14.2), controlPoint1: .init(x: 7.5, y: 15.8), controlPoint2: .init(x: 12.5, y: 15.8))
            crown.line(to: .init(x: 14.6, y: 4.6))
            let brim = NSBezierPath()
            brim.move(to: .init(x: 1.7, y: 5.6))
            brim.curve(to: .init(x: 18.3, y: 5.6), controlPoint1: .init(x: 5, y: 2.2), controlPoint2: .init(x: 15, y: 2.2))
            NSColor.black.set()
            for p in [crown, brim] { p.lineWidth = 1.5; p.lineCapStyle = .round; p.lineJoinStyle = .round }
            if filled { crown.fill() }
            crown.stroke(); brim.stroke()
            let band = NSBezierPath()
            band.move(to: .init(x: 5.3, y: 7.6)); band.curve(to: .init(x: 14.7, y: 7.6), controlPoint1: .init(x: 8, y: 6.6), controlPoint2: .init(x: 12, y: 6.6))
            band.lineWidth = 1.4
            if filled { NSGraphicsContext.current?.compositingOperation = .destinationOut }
            band.stroke()
            if dot {
                NSGraphicsContext.current?.compositingOperation = .destinationOut
                NSBezierPath(ovalIn: .init(x: 12.2, y: 10.2, width: 7.6, height: 7.6)).fill()
                NSGraphicsContext.current?.compositingOperation = .sourceOver
                NSBezierPath(ovalIn: .init(x: 13.5, y: 11.5, width: 5, height: 5)).fill()
            }
            return true
        }
        image.isTemplate = true
        return image
    }
}
