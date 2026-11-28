import AppKit
import Design
import SwiftUI

// Repeating motion (Home's pulse, spinner and blinking tags) done by Core Animation: the window server runs a layer animation, so
// the app does no work per frame. A SwiftUI `repeatForever` animation is a SwiftUI update of the whole window on every frame,
// and the window is non-opaque glass, so that costs real CPU for as long as the page is open (see CLAUDE.md, CPU on live pages).

private extension Tone {
    func cgColor(_ appearance: NSAppearance, alpha: CGFloat = 1) -> CGColor {
        let v = hex(dark: appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua)
        return CGColor(srgbRed: CGFloat((v >> 16) & 0xFF) / 255, green: CGFloat((v >> 8) & 0xFF) / 255, blue: CGFloat(v & 0xFF) / 255, alpha: alpha)
    }
}

/// A ring around a round button: `pulse` grows and fades out every 2.4 s (connected); `spin` is a quarter arc going round every
/// 0.9 s on a faint track (connecting).
struct LayerRing: NSViewRepresentable {
    enum Kind { case pulse, spin }
    let kind: Kind
    let tone: Tone

    func makeNSView(context: Context) -> RingView { RingView(kind: kind, tone: tone) }
    func updateNSView(_ v: RingView, context: Context) {}

    final class RingView: NSView {
        private let kind: Kind
        private let tone: Tone
        private let track = CAShapeLayer()
        private let ring = CAShapeLayer()

        init(kind: Kind, tone: Tone) {
            self.kind = kind
            self.tone = tone
            super.init(frame: .zero)
            wantsLayer = true
            for l in [track, ring] { l.fillColor = nil; l.lineCap = .round; layer?.addSublayer(l) }
            track.isHidden = kind == .pulse
        }
        required init?(coder: NSCoder) { fatalError("not used") }

        override func layout() {
            super.layout()
            for l in [track, ring] {
                l.frame = bounds // a sublayer's anchor is its center: it scales and turns about the middle
                l.path = CGPath(ellipseIn: bounds.insetBy(dx: 1.5, dy: 1.5), transform: nil)
            }
            colors()
            animate()
        }

        override func viewDidChangeEffectiveAppearance() { colors() }
        // A layer taken out of a window can lose its animations: add them again when it comes back.
        override func viewDidMoveToWindow() { animate() }

        private func colors() {
            let a = effectiveAppearance
            switch kind {
            case .pulse:
                ring.strokeColor = tone.cgColor(a, alpha: 0.5)
                ring.lineWidth = 2
            case .spin:
                track.strokeColor = tone.cgColor(a, alpha: 0.15)
                ring.strokeColor = tone.cgColor(a)
                track.lineWidth = 3
                ring.lineWidth = 3
                ring.strokeEnd = 0.25
            }
        }

        private func animate() {
            guard window != nil, ring.animation(forKey: "motion") == nil else { return }
            switch kind {
            case .pulse:
                let scale = CABasicAnimation(keyPath: "transform.scale")
                scale.fromValue = 1
                scale.toValue = 1.55
                let fade = CABasicAnimation(keyPath: "opacity")
                fade.fromValue = 0.9
                fade.toValue = 0
                let g = CAAnimationGroup()
                g.animations = [scale, fade]
                g.duration = 2.4
                g.timingFunction = CAMediaTimingFunction(name: .easeOut)
                g.repeatCount = .infinity
                ring.add(g, forKey: "motion")
            case .spin:
                let turn = CABasicAnimation(keyPath: "transform.rotation.z")
                turn.fromValue = 0
                turn.toValue = -2 * Double.pi
                turn.duration = 0.9
                turn.repeatCount = .infinity
                ring.add(turn, forKey: "motion")
            }
        }
    }
}

/// A short bright stretch sliding back and forth along the latency gauge's arc while the first probe is out (no number yet).
/// Core Animation (`strokeStart`/`strokeEnd`), so the app does nothing per frame. The arc is the one `GaugeArc` draws: the top half
/// of a circle in the card's 220 x 124 frame, its centre 22 pt below the top plus the radius.
struct LayerArcSweep: NSViewRepresentable {
    let tone: Tone

    func makeNSView(context: Context) -> SweepView { SweepView(tone: tone) }
    func updateNSView(_ v: SweepView, context: Context) {}

    final class SweepView: NSView {
        private let tone: Tone
        private let arc = CAShapeLayer()

        init(tone: Tone) {
            self.tone = tone
            super.init(frame: .zero)
            wantsLayer = true
            arc.fillColor = nil
            arc.lineWidth = 12
            arc.lineCap = .round
            layer?.addSublayer(arc)
        }
        required init?(coder: NSCoder) { fatalError("not used") }

        override func layout() {
            super.layout()
            arc.frame = bounds
            let radius = min(bounds.width / 2 - 20, bounds.height - 34)
            let p = CGMutablePath()
            // AppKit's y axis points up: from the left end over the top (clockwise) to the right end.
            p.addArc(center: CGPoint(x: bounds.midX, y: bounds.height - (22 + radius)), radius: radius,
                     startAngle: .pi, endAngle: 0, clockwise: true)
            arc.path = p
            colors()
            animate()
        }

        override func viewDidChangeEffectiveAppearance() { colors() }
        override func viewDidMoveToWindow() { animate() }

        private func colors() { arc.strokeColor = tone.cgColor(effectiveAppearance, alpha: 0.9) }

        private func animate() {
            guard window != nil, arc.animation(forKey: "sweep") == nil else { return }
            let start = CABasicAnimation(keyPath: "strokeStart")
            start.fromValue = 0
            start.toValue = 0.75
            let end = CABasicAnimation(keyPath: "strokeEnd")
            end.fromValue = 0.25
            end.toValue = 1
            let g = CAAnimationGroup()
            g.animations = [start, end]
            g.duration = 1.0
            g.autoreverses = true
            g.repeatCount = .infinity
            g.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
            arc.add(g, forKey: "sweep")
        }
    }
}

/// Text or a dot fading to 35 percent and back every `period` seconds (Home's LIVE tags, the connecting dot). Drawn by Core
/// Animation layers, not SwiftUI: a SwiftUI view hosted inside (an `NSHostingView`) re-measured itself on every update of the page
/// and kept the main thread busy.
struct LayerBlink: NSViewRepresentable {
    enum Content: Equatable { case text(String, size: CGFloat, tracking: CGFloat), dot(diameter: CGFloat) }
    let content: Content
    let tone: Tone
    var period: Double = 2

    func makeNSView(context: Context) -> BlinkView { BlinkView(content: content, tone: tone, period: period) }
    func updateNSView(_ v: BlinkView, context: Context) { v.update(content: content, tone: tone) }
    func sizeThatFits(_ proposal: ProposedViewSize, nsView: BlinkView, context: Context) -> CGSize? { nsView.size }

    final class BlinkView: NSView {
        private var content: Content
        private var tone: Tone
        private let period: Double
        private let text = CATextLayer()
        private let dot = CAShapeLayer()
        private(set) var size: CGSize = .zero

        init(content: Content, tone: Tone, period: Double) {
            self.content = content
            self.tone = tone
            self.period = period
            super.init(frame: .zero)
            wantsLayer = true
            layer?.addSublayer(text)
            layer?.addSublayer(dot)
            text.alignmentMode = .left
            apply()
        }
        required init?(coder: NSCoder) { fatalError("not used") }

        func update(content: Content, tone: Tone) {
            guard content != self.content || tone.light != self.tone.light || tone.dark != self.tone.dark else { return }
            self.content = content
            self.tone = tone
            apply()
            invalidateIntrinsicContentSize()
        }

        private static func font(_ size: CGFloat) -> NSFont {
            let d = NSFontDescriptor(fontAttributes: [.family: Fonts.family, .traits: [NSFontDescriptor.TraitKey.weight: NSFont.Weight.semibold]])
            return NSFont(descriptor: d, size: size) ?? .systemFont(ofSize: size, weight: .semibold)
        }

        private func apply() {
            let color = tone.cgColor(effectiveAppearance)
            text.contentsScale = window?.backingScaleFactor ?? 2
            switch content {
            case .text(let s, let fontSize, let tracking):
                let a = NSAttributedString(string: s, attributes: [.font: Self.font(fontSize), .kern: tracking, .foregroundColor: NSColor(cgColor: color) ?? .labelColor])
                text.string = a
                size = CGSize(width: ceil(a.size().width), height: ceil(a.size().height))
                text.isHidden = false
                dot.isHidden = true
            case .dot(let d):
                dot.path = CGPath(ellipseIn: CGRect(x: 0, y: 0, width: d, height: d), transform: nil)
                dot.fillColor = color
                size = CGSize(width: d, height: d)
                text.isHidden = true
                dot.isHidden = false
            }
            needsLayout = true
        }

        override func layout() {
            super.layout()
            text.frame = bounds
            dot.frame = bounds
        }
        override func viewDidChangeEffectiveAppearance() { apply() }
        override func viewDidMoveToWindow() {
            text.contentsScale = window?.backingScaleFactor ?? 2
            guard window != nil, let layer, layer.animation(forKey: "blink") == nil else { return }
            let a = CABasicAnimation(keyPath: "opacity")
            a.fromValue = 1
            a.toValue = 0.35
            a.duration = period / 2
            a.autoreverses = true
            a.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
            a.repeatCount = .infinity
            layer.add(a, forKey: "blink")
        }
    }
}
