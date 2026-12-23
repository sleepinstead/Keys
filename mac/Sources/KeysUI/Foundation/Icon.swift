import SwiftUI

/// Lucide outlines on their 24-unit grid (Resources/icons.json, from scripts/assets.mjs).
enum Icons {
    struct Part { var path: Path; var filled: Bool }
    private static let source: [String: [[Any]]] = {
        guard let url = Bundle.keys.url(forResource: "icons", withExtension: "json", subdirectory: "Resources"), let data = try? Data(contentsOf: url) else { return [:] }
        return (try? JSONSerialization.jsonObject(with: data)) as? [String: [[Any]]] ?? [:]
    }()
    private static var cache: [String: [Part]] = [:]
    static func parts(_ name: String) -> [Part] {
        if let p = cache[name] { return p }
        let parts = (source[name] ?? []).map { Part(path: Path(svg: $0[0] as? String ?? ""), filled: $0[1] as? Bool ?? false) }
        assert(!parts.isEmpty, "no icon \(name)")
        cache[name] = parts
        return parts
    }
    /// [id, label, search words]
    static let chooser: [[String]] = {
        guard let url = Bundle.keys.url(forResource: "iconset", withExtension: "json", subdirectory: "Resources"), let data = try? Data(contentsOf: url) else { return [] }
        return (try? JSONDecoder().decode([[String]].self, from: data)) ?? []
    }()
}

struct Icon: View {
    var name: String
    var size: CGFloat
    var stroke: CGFloat
    var color: RGBA?
    var fill: RGBA?

    init(_ name: String, _ size: CGFloat = 16, stroke: CGFloat = 2, color: RGBA? = nil, fill: RGBA? = nil) {
        (self.name, self.size, self.stroke, self.color, self.fill) = (name, size, stroke, color, fill)
    }

    var body: some View {
        Canvas(rendersAsynchronously: false) { ctx, box in
            let k = box.width / 24
            ctx.scaleBy(x: k, y: k)
            let ink: GraphicsContext.Shading = color.map { .color($0.color) } ?? .foreground
            for part in Icons.parts(name) {
                if let fill { ctx.fill(part.path, with: .color(fill.color)) }
                if part.filled { ctx.fill(part.path, with: ink) }
                ctx.stroke(part.path, with: ink, style: StrokeStyle(lineWidth: stroke, lineCap: .round, lineJoin: .round))
            }
        }
        .frame(width: size, height: size)
        .accessibilityHidden(true)
    }
}

extension Path {
    /// SVG path data: every command, relative or absolute, arcs included.
    init(svg d: String) {
        self.init()
        let s = Array(d.utf8)
        var i = 0, command: UInt8 = 0
        var at = CGPoint.zero, start = CGPoint.zero, control = CGPoint.zero, last: UInt8 = 0
        func skip() { while i < s.count, s[i] == 32 || s[i] == 44 || s[i] == 10 || s[i] == 9 { i += 1 } }
        func number() -> CGFloat {
            skip()
            let from = i
            if i < s.count, s[i] == 45 || s[i] == 43 { i += 1 }
            var dot = false
            while i < s.count {
                if s[i] == 46 { if dot { break }; dot = true } else if s[i] == 101 || s[i] == 69 { i += 1; if i < s.count, s[i] == 45 || s[i] == 43 { i += 1 }; continue } else if !(48 ... 57).contains(s[i]) { break }
                i += 1
            }
            return CGFloat(Double(String(decoding: s[from ..< i], as: UTF8.self)) ?? 0)
        }
        func flag() -> Bool { skip(); defer { i += 1 }; return i < s.count && s[i] == 49 }
        while true {
            skip()
            guard i < s.count else { break }
            if (65 ... 90).contains(s[i]) || (97 ... 122).contains(s[i]) { command = s[i]; i += 1 } else if command == 109 { command = 108 } else if command == 77 { command = 76 }
            let rel = command >= 97
            func point() -> CGPoint { let x = number(), y = number(); return rel ? CGPoint(x: at.x + x, y: at.y + y) : CGPoint(x: x, y: y) }
            let op = command | 32
            switch op {
            case 109: at = point(); start = at; move(to: at)
            case 108: at = point(); addLine(to: at)
            case 104: let x = number(); at.x = rel ? at.x + x : x; addLine(to: at)
            case 118: let y = number(); at.y = rel ? at.y + y : y; addLine(to: at)
            case 99:
                let a = point(), b = point(), e = point()
                addCurve(to: e, control1: a, control2: b); control = b; at = e
            case 115:
                let a = last == 99 || last == 115 ? CGPoint(x: 2 * at.x - control.x, y: 2 * at.y - control.y) : at
                let b = point(), e = point()
                addCurve(to: e, control1: a, control2: b); control = b; at = e
            case 113:
                let c = point(), e = point()
                addQuadCurve(to: e, control: c); control = c; at = e
            case 116:
                let c = last == 113 || last == 116 ? CGPoint(x: 2 * at.x - control.x, y: 2 * at.y - control.y) : at
                let e = point()
                addQuadCurve(to: e, control: c); control = c; at = e
            case 97:
                let rx = number(), ry = number(), turn = number(), large = flag(), sweep = flag(), e = point()
                arc(from: at, to: e, rx: rx, ry: ry, turn: turn, large: large, sweep: sweep); at = e
            case 122: closeSubpath(); at = start
            default: return
            }
            last = op
        }
    }

    /// SVG's endpoint arc as Béziers.
    private mutating func arc(from p: CGPoint, to q: CGPoint, rx: CGFloat, ry: CGFloat, turn: CGFloat, large: Bool, sweep: Bool) {
        guard p != q else { return }
        var rx = abs(rx), ry = abs(ry)
        guard rx > 0, ry > 0 else { return addLine(to: q) }
        let f = turn * .pi / 180, c = cos(f), s = sin(f)
        let dx = (p.x - q.x) / 2, dy = (p.y - q.y) / 2
        let x = c * dx + s * dy, y = -s * dx + c * dy
        let over = x * x / (rx * rx) + y * y / (ry * ry)
        if over > 1 { rx *= sqrt(over); ry *= sqrt(over) }
        let top = max(0, rx * rx * ry * ry - rx * rx * y * y - ry * ry * x * x), bottom = rx * rx * y * y + ry * ry * x * x
        let k = (large == sweep ? -1 : 1) * sqrt(top / bottom)
        let cx = k * rx * y / ry, cy = -k * ry * x / rx
        let a0 = atan2((y - cy) / ry, (x - cx) / rx), a1 = atan2((-y - cy) / ry, (-x - cx) / rx)
        var sweepBy = a1 - a0
        if sweep, sweepBy < 0 { sweepBy += 2 * .pi }
        if !sweep, sweepBy > 0 { sweepBy -= 2 * .pi }
        let n = Int((abs(sweepBy) / (.pi / 2) - 1e-9).rounded(.up)), step = sweepBy / CGFloat(max(1, n)), t = 4 / 3 * tan(step / 4)
        let mid = CGPoint(x: c * cx - s * cy + (p.x + q.x) / 2, y: s * cx + c * cy + (p.y + q.y) / 2)
        func on(_ u: CGFloat, _ v: CGFloat) -> CGPoint { CGPoint(x: mid.x + c * rx * u - s * ry * v, y: mid.y + s * rx * u + c * ry * v) }
        for i in 0 ..< max(1, n) {
            let a = a0 + CGFloat(i) * step, b = a + step
            addCurve(to: i == n - 1 ? q : on(cos(b), sin(b)), control1: on(cos(a) - t * sin(a), sin(a) + t * cos(a)), control2: on(cos(b) + t * sin(b), sin(b) - t * cos(b)))
        }
    }
}
