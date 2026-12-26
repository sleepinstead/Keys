import SwiftUI

/// idle: waiting. ready: setup requirements met. busy: checking. success / error: the answer.
enum DialState { case idle, ready, busy, success, error }

/// The dial's angle over time. Kept by hand so every turn starts from where the last one is.
@MainActor @Observable final class DialSpin {
    private(set) var moving = false
    @ObservationIgnored private var frames: [Double] = [-120]
    @ObservationIgnored private var from = Date.distantPast
    @ObservationIgnored private var seconds = 0.0
    @ObservationIgnored private var curve = UnitCurve.linear
    @ObservationIgnored private var entered = false
    @ObservationIgnored private var run = 0

    func angle(_ at: Date) -> Double {
        guard seconds > 0 else { return frames.last! }
        let t = min(1, max(0, at.timeIntervalSince(from) / seconds))
        let n = Double(frames.count - 1), p = t * n, i = min(frames.count - 2, Int(p))
        return frames[i] + (frames[i + 1] - frames[i]) * curve.value(at: p - Double(i))
    }
    private func go(_ frames: [Double], _ seconds: Double, _ curve: UnitCurve) {
        (self.frames, self.seconds, self.curve, from) = (frames, seconds, curve, Date())
        moving = true
        run += 1
        let mine = run
        DispatchQueue.main.asyncAfter(deadline: .now() + seconds + 0.05) { if mine == self.run { self.moving = false } }
    }
    func set(_ state: DialState, _ turns: Int) {
        let now = angle(Date()), ease = UnitCurve.bezier(startControlPoint: UnitPoint(x: 0.2, y: 0), endControlPoint: UnitPoint(x: 0, y: 1))
        if Motion.reduced { frames = [0]; seconds = 0; moving = false; return }
        switch state {
        case .busy: go([now, now + 7200], 24, .linear)
        case .success: go([now, now + 90], 0.7, ease)
        case .error: go([now, now - 10, now + 8, now - 5, now + 2, now], 0.45, .easeOut)
        default:
            // The first settle is the dial's entrance; after that each key is a short, smooth turn.
            go([now, Double(turns) * 6], entered ? 0.3 : 1, ease)
            entered = true
        }
    }
}

/// Line-art combination dial: one tick per character typed, by the same amount whatever the key.
struct Dial: View {
    var turns: Int
    var state: DialState
    var size: CGFloat = 176
    var iconScale: CGFloat = 1
    /// CSS zoom thickens SVG strokes on top of scaling the drawing.
    var zoom: CGFloat = 1
    /// Waiting for a finger on Touch ID: the hub opens up around its mark.
    var touch: TouchID.Wait?
    @State private var spin = DialSpin()
    @Environment(\.pal) private var pal

    private static func polar(_ r: CGFloat, _ deg: Double) -> CGPoint {
        let a = CGFloat((deg - 90) * .pi / 180)
        return CGPoint(x: 100 + r * cos(a), y: 100 + r * sin(a))
    }
    private struct Arc: Shape {
        var r: CGFloat, gap: Double
        func path(in rect: CGRect) -> Path {
            Path { $0.addArc(center: CGPoint(x: 100, y: 100), radius: r, startAngle: .degrees(gap - 90), endAngle: .degrees(270 - gap), clockwise: false) }
                .applying(CGAffineTransform(scaleX: rect.width / 200, y: rect.width / 200))
        }
    }
    private struct Pointer: Shape {
        func path(in rect: CGRect) -> Path {
            Path { p in p.move(to: CGPoint(x: 93.5, y: 0.5)); p.addLine(to: CGPoint(x: 106.5, y: 0.5)); p.addLine(to: CGPoint(x: 100, y: 10)); p.closeSubpath() }
                .applying(CGAffineTransform(scaleX: rect.width / 200, y: rect.width / 200))
        }
    }

    var body: some View {
        let k = size / 200
        let accent = state == .ready || state == .success ? pal.good : state == .error ? pal.danger : pal.text
        let edge = state == .success ? pal.good : state == .error ? pal.danger : pal.text
        let ink = state == .busy ? pal.text3 : edge
        let touching = touch != nil && (state == .idle || state == .success)
        ZStack {
            Group {
                Arc(r: 97, gap: 6).stroke(accent.color, style: StrokeStyle(lineWidth: 1.5 * k * zoom, lineCap: .round))
                Arc(r: 92.5, gap: 4.5).stroke(accent.color, style: StrokeStyle(lineWidth: k * zoom, lineCap: .round))
                Pointer().fill(accent.color)
            }
            .animation(Motion.ease(0.3), value: accent)
            TimelineView(.animation(paused: !spin.moving)) { t in
                face.rotationEffect(.degrees(spin.angle(t.date)))
            }
            Circle().fill(pal.bg.color)
                .overlay {
                    // inset 0 -2px 4px
                    Circle().stroke(Color.black.opacity(0.05), lineWidth: 4).blur(radius: 2).offset(y: -2).mask(Circle())
                }
                .overlay { Circle().strokeBorder(edge.color, lineWidth: 1) }
                .background { Circle().inset(by: 2).fill(Color.black.opacity(0.18)).blur(radius: 4).offset(y: 3) }
                .overlay {
                    let mark = touching ? "Touch" : state == .success ? "Check" : state == .error ? "X" : "Lock"
                    ZStack {
                        Group {
                            if touching, let touch { TouchMark(wait: touch).id(ObjectIdentifier(touch)).frame(width: TouchID.Wait.size, height: TouchID.Wait.size) } else {
                                Icon(mark, (mark == "Lock" ? 19 : 22) * iconScale, stroke: (mark == "Lock" ? 2 : 2.4) * zoom)
                            }
                        }
                            .id(mark)
                            .transition(Motion.reduced ? .identity : .asymmetric(insertion: touching ? .opacity : .scale(scale: 0.7).combined(with: .opacity), removal: .identity))
                    }
                    .foregroundStyle(ink.color)
                    .animation(Motion.ease(0.2), value: mark)
                }
                .frame(width: size * (touching ? 0.52 : 0.27), height: size * (touching ? 0.52 : 0.27))
                .animation(Motion.reduced ? nil : .spring(duration: 0.45, bounce: 0.25), value: touching)
                .animation(Motion.ease(0.3), value: ink)
        }
        .frame(width: size, height: size)
        .onAppear { spin.set(state, turns) }
        .onChange(of: turns) { _, n in spin.set(state, n) }
        .onChange(of: state) { _, s in spin.set(s, turns) }
        .accessibilityHidden(true)
    }

    private var face: some View {
        Canvas { ctx, box in
            ctx.scaleBy(x: box.width / 200, y: box.width / 200)
            func line(_ a: CGFloat, _ b: CGFloat, _ deg: Double, _ color: RGBA, _ w: CGFloat, _ cap: CGLineCap = .round) {
                ctx.stroke(Path { $0.move(to: Self.polar(a, deg)); $0.addLine(to: Self.polar(b, deg)) }, with: .color(color.color), style: StrokeStyle(lineWidth: w * zoom, lineCap: cap))
            }
            for i in 0 ..< 60 {
                let cardinal = i % 15 == 0, major = i % 5 == 0
                line(86, cardinal ? 74 : major ? 77 : 81.5, Double(i) * 6, pal.text, cardinal ? 2.2 : major ? 1.5 : 0.9)
            }
            let outer = Path(ellipseIn: CGRect(x: 64.5, y: 64.5, width: 71, height: 71))
            ctx.fill(outer, with: .color(pal.bg.color))
            ctx.stroke(outer, with: .color(pal.text.color), lineWidth: zoom)
            for i in 0 ..< 72 { line(35.5, 30, Double(i) * 5, pal.text3, 0.6, .butt) }
            ctx.stroke(Path(ellipseIn: CGRect(x: 70, y: 70, width: 60, height: 60)), with: .color(pal.text.color), lineWidth: zoom)
        }
    }
}
