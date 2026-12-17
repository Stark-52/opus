import AppKit

enum CodexAvatar {
    struct Pose: Equatable {
        let activity: PaneActivity
        var lift: CGFloat = 0
        var glance: CGFloat = 0
        var typing: CGFloat = 0
    }

    static func pose(_ state: PaneActivity, time: Double, reduceMotion: Bool = false) -> Pose {
        var pose = Pose(activity: state)
        guard !reduceMotion else { return pose }
        if state == .working {
            pose.glance = 2.4 * sin(time * 3)
            pose.typing = 1.6 * sin(time * 12)
        } else if state == .needsInput {
            pose.lift = 3 * max(0, sin(time * 5))
        }
        return pose
    }

    // CoreText can abort during a strip redraw even for a two-character mark.
    // The antenna, brackets and punctuation all use the same path geometry.
    static func draw(_ pose: Pose, in box: NSRect) {
        NSGraphicsContext.saveGraphicsState()
        defer { NSGraphicsContext.restoreGraphicsState() }
        let scale = min(box.width, box.height) / 40
        let transform = NSAffineTransform()
        transform.translateX(by: box.midX - 20 * scale, yBy: box.midY - (20 - pose.lift) * scale)
        transform.scale(by: scale)
        transform.concat()

        let state = pose.activity
        let body = OpusTheme.activityColor(state) ?? NSColor(red: 0.53, green: 0.78, blue: 0.71, alpha: 1)
        let ink = NSColor(red: 0.045, green: 0.10, blue: 0.15, alpha: 1)
        let glow = body.blended(withFraction: 0.5, of: .white) ?? body
        func pad(_ x: CGFloat, _ y: CGFloat, _ w: CGFloat, _ h: CGFloat, _ r: CGFloat, _ color: NSColor) {
            color.setFill()
            NSBezierPath(roundedRect: NSRect(x: x, y: y, width: w, height: h), xRadius: r, yRadius: r).fill()
        }
        func trace(_ points: [(CGFloat, CGFloat)], _ width: CGFloat, _ color: NSColor) {
            let path = NSBezierPath()
            for (i, p) in points.enumerated() {
                let point = NSPoint(x: p.0, y: p.1)
                if i == 0 { path.move(to: point) } else { path.line(to: point) }
            }
            color.setStroke()
            path.lineWidth = width
            path.lineJoinStyle = .round
            path.lineCapStyle = .round
            path.stroke()
        }

        let asleep = state == .idle
        let waiting = state == .needsInput
        let happy = state == .done
        let y: CGFloat = asleep ? 4 : 7
        for x: CGFloat in [10, 23] { pad(x, 2, 7, 7, 2.5, body) }
        let tip: CGFloat = asleep ? 10 : 20
        trace([(20, y + 20), (tip, y + 27)], 2.5, body)
        pad(tip - 3, y + 24, 6, 6, 2, glow)
        pad(5, y, 30, 22, 6, body)
        pad(8, y + 4, 24, 15, 4, ink)
        for side: CGFloat in [-1, 1] {
            let x = 20 + side * 5.6 + pose.glance
            if asleep {
                trace([(x - 2.5, y + 10), (x + 2.5, y + 10)], 2.4, body)
            } else if happy {
                trace([(x - 2.6, y + 10), (x, y + 13), (x + 2.6, y + 10)], 2.6, glow)
            } else {
                let w: CGFloat = waiting ? 6 : 4
                pad(x - w / 2, y + 8, w, 8, w / 2, glow)
                if waiting { pad(x - 1.8, y + 10, 3.6, 5, 1.8, ink) }
            }
            let hand = waiting && side > 0 ? y + 13 : y + 8 + pose.typing * side
            let outer = 20 + side * 18
            let inner = 20 + side * 15
            trace([(inner, hand + 4), (outer, hand), (inner, hand - 4)], 3, body)
            if state == .working { pad(17 + 10 * side, 1.5 + pose.typing * side, 7, 4, 1.8, glow) }
        }
        if waiting {
            trace([(33, 34), (33, 31)], 3, glow)
            pad(31.5, 25.8, 3, 3, 1.5, glow)
        } else if happy {
            trace([(30, 32), (36, 32)], 2.5, glow)
            trace([(33, 29), (33, 35)], 2.5, glow)
            trace([(18, y + 8), (20, y + 6.7), (22, y + 8)], 1.5, body)
        }
    }

    static func image(_ pose: Pose, size: CGFloat) -> NSImage {
        NSImage(size: NSSize(width: size, height: size), flipped: false) { rect in
            draw(pose, in: rect)
            return true
        }
    }
}
