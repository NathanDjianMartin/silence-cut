import AppKit

// SilenceCut logo: a waveform cut in two, the removed part shown as a gap between two cut marks.
// Drawn in code so the panel and the app icon (Assets/make_icon.swift) share one source.

enum Logo {
    static let ink = NSColor(srgbRed: 0x0a / 255, green: 0x0a / 255, blue: 0x0a / 255, alpha: 1)
    static let gold = NSColor(srgbRed: 0xF5 / 255, green: 0xE6 / 255, blue: 0xA3 / 255, alpha: 1)

    /// Bar heights (0…1) left and right of the cut.
    private static let left: [CGFloat] = [0.22, 0.42, 0.7, 0.5, 0.86]
    private static let right: [CGFloat] = [0.62, 0.9, 0.46, 0.66, 0.28]

    /// Draws the mark in `rect`. `tile` adds the dark rounded square of the app icon.
    static func draw(in rect: CGRect, tile: Bool) {
        let s = min(rect.width, rect.height)
        let box = CGRect(x: rect.midX - s / 2, y: rect.midY - s / 2, width: s, height: s)
        if tile {
            let inset = box.insetBy(dx: s * 0.1, dy: s * 0.1)   // macOS icon grid margin
            ink.setFill()
            NSBezierPath(roundedRect: inset, xRadius: inset.width * 0.225, yRadius: inset.width * 0.225).fill()
            drawMark(in: inset.insetBy(dx: inset.width * 0.17, dy: inset.width * 0.22))
        } else {
            drawMark(in: box)
        }
    }

    /// White mark on a transparent background, the style Final Cut uses for its extension menu (like Frame.io).
    static func drawGlyph(in rect: CGRect) {
        let s = min(rect.width, rect.height)
        let box = CGRect(x: rect.midX - s / 2, y: rect.midY - s / 2, width: s, height: s)
        drawMark(in: box.insetBy(dx: s * 0.04, dy: s * 0.16), color: .white)
    }

    private static func drawMark(in r: CGRect, color: NSColor = gold) {
        let slots = CGFloat(left.count + right.count) + 2.2      // the gap takes 2.2 bar slots
        let step = r.width / slots
        let bar = step * 0.56
        color.setFill()
        func drawBar(_ i: CGFloat, _ h: CGFloat) {
            let height = max(r.height * h, bar)
            let x = r.minX + i * step + (step - bar) / 2
            NSBezierPath(roundedRect: CGRect(x: x, y: r.midY - height / 2, width: bar, height: height),
                         xRadius: bar / 2, yRadius: bar / 2).fill()
        }
        for (i, h) in left.enumerated() { drawBar(CGFloat(i), h) }
        for (i, h) in right.enumerated() { drawBar(CGFloat(left.count) + 2.2 + CGFloat(i), h) }

        // Cut marks on both edges of the gap.
        let gapStart = r.minX + CGFloat(left.count) * step + step * 0.15
        let gapEnd = r.minX + (CGFloat(left.count) + 2.2) * step - step * 0.15
        let line = max(step * 0.12, 1)
        color.withAlphaComponent(0.55).setFill()
        for x in [gapStart, gapEnd] {
            NSBezierPath(rect: CGRect(x: x - line / 2, y: r.minY, width: line, height: r.height)).fill()
        }
    }

    static func image(size: CGFloat, tile: Bool) -> NSImage {
        NSImage(size: NSSize(width: size, height: size), flipped: false) { rect in
            draw(in: rect, tile: tile)
            return true
        }
    }
}
