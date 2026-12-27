import AppKit
import SwiftUI

/// An sRGB colour that can be mixed the way CSS `color-mix` does.
struct RGBA: Hashable {
    var r, g, b: Double
    var a = 1.0

    init(_ r: Double, _ g: Double, _ b: Double, _ a: Double = 1) { (self.r, self.g, self.b, self.a) = (r, g, b, a) }
    init(_ hex: UInt32, _ a: Double = 1) { self.init(Double(hex >> 16 & 255) / 255, Double(hex >> 8 & 255) / 255, Double(hex & 255) / 255, a) }
    /// `oklch(L% C H)`
    init(l: Double, c: Double, h: Double, a: Double = 1) {
        self.init(lab: (l / 100, c * cos(h * .pi / 180), c * sin(h * .pi / 180)), a: a)
    }

    private init(lab: (Double, Double, Double), a: Double) {
        let (L, A, B) = lab
        let l = pow(L + 0.3963377774 * A + 0.2158037573 * B, 3)
        let m = pow(L - 0.1055613458 * A - 0.0638541728 * B, 3)
        let s = pow(L - 0.0894841775 * A - 1.2914855480 * B, 3)
        func gamma(_ v: Double) -> Double {
            let c = min(1, max(0, v))
            return c <= 0.0031308 ? 12.92 * c : 1.055 * pow(c, 1 / 2.4) - 0.055
        }
        self.init(gamma(4.0767416621 * l - 3.3077115913 * m + 0.2309699292 * s),
                  gamma(-1.2684380046 * l + 2.6097574011 * m - 0.3413193965 * s),
                  gamma(-0.0041960863 * l - 0.7034186147 * m + 1.7076147010 * s), a)
    }

    private var lab: (Double, Double, Double) {
        func linear(_ c: Double) -> Double { c <= 0.04045 ? c / 12.92 : pow((c + 0.055) / 1.055, 2.4) }
        let (r, g, b) = (linear(self.r), linear(self.g), linear(self.b))
        let l = cbrt(0.4122214708 * r + 0.5363325363 * g + 0.0514459929 * b)
        let m = cbrt(0.2119034982 * r + 0.6806995451 * g + 0.1073969566 * b)
        let s = cbrt(0.0883024619 * r + 0.2817188376 * g + 0.6299787005 * b)
        return (0.2104542553 * l + 0.7936177850 * m - 0.0040720468 * s,
                1.9779984951 * l - 2.4285922050 * m + 0.4505937099 * s,
                0.0259040371 * l + 0.7827717662 * m - 0.8086757660 * s)
    }

    /// `color-mix(in oklab, self share, other)`
    func oklab(_ share: Double, _ o: RGBA) -> RGBA {
        let (x, y) = (lab, o.lab)
        return RGBA(lab: (x.0 * share + y.0 * (1 - share), x.1 * share + y.1 * (1 - share), x.2 * share + y.2 * (1 - share)), a: a)
    }

    /// `color-mix(in srgb, self share, other)`
    func srgb(_ share: Double, _ o: RGBA) -> RGBA {
        let k = 1 - share
        return RGBA(r * share + o.r * k, g * share + o.g * k, b * share + o.b * k, a)
    }

    /// `color-mix(…, self share, transparent)`
    func alpha(_ share: Double) -> RGBA { RGBA(r, g, b, a * share) }

    var color: Color { Color(.sRGB, red: r, green: g, blue: b, opacity: a) }
    var ns: NSColor { NSColor(srgbRed: r, green: g, blue: b, alpha: a) }
    var hex: String { String(format: "#%02x%02x%02x", Int((r * 255).rounded()), Int((g * 255).rounded()), Int((b * 255).rounded())) }
    static let clear = RGBA(0, 0, 0, 0)
}

struct Shadow: Hashable {
    var x = 0.0, y: Double, blur: Double, spread = 0.0
    var color: RGBA
}

/// The variables at the top of web/src/styles.css.
struct Palette: Hashable {
    var dark: Bool
    var bg, subtle, muted, hover, active, border, borderStrong: RGBA
    var text, text2, text3, text4: RGBA
    var primary, primaryHover, onPrimary, favorite: RGBA
    var danger, dangerHover, dangerText, dangerSoft, dangerLine: RGBA
    var warnText, warnSoft, warnLine, good, goodText, goodSoft, goodLine: RGBA
    var overlay, tooltipBg, tooltipText, sk, badgeInk: RGBA
    var shadowXS, shadowSM, shadowMD, shadowLG: [Shadow]

    static let light: Palette = {
        let k = RGBA(0x0a0a0a)
        return Palette(
            dark: false, bg: RGBA(0xffffff), subtle: RGBA(0xfafafa), muted: RGBA(0xf4f4f5), hover: RGBA(0xf4f4f5), active: RGBA(0xececee),
            border: RGBA(0xe7e7e9), borderStrong: RGBA(0xd6d6da), text: k, text2: RGBA(0x3f3f46), text3: RGBA(0x71717a), text4: RGBA(0x737379),
            primary: RGBA(0x171717), primaryHover: RGBA(0x2a2a2a), onPrimary: RGBA(0xffffff), favorite: RGBA(0xad7500),
            danger: RGBA(0xdc2626), dangerHover: RGBA(0xc81e1e), dangerText: RGBA(0xb91c1c), dangerSoft: RGBA(0xfef2f2), dangerLine: RGBA(0xfecaca),
            warnText: RGBA(0xa15c07), warnSoft: RGBA(0xfffbeb), warnLine: RGBA(0xfde68a),
            good: RGBA(0x16a34a), goodText: RGBA(0x15803d), goodSoft: RGBA(0xf0fdf4), goodLine: RGBA(0xbbf7d0),
            overlay: k.alpha(0.28), tooltipBg: RGBA(0x171717), tooltipText: RGBA(0xfafafa), sk: RGBA(0xededf0), badgeInk: RGBA(0x000000),
            shadowXS: [Shadow(y: 1, blur: 2, color: k.alpha(0.05))],
            shadowSM: [Shadow(y: 1, blur: 3, color: k.alpha(0.07)), Shadow(y: 1, blur: 2, color: k.alpha(0.04))],
            shadowMD: [Shadow(y: 6, blur: 16, spread: -4, color: k.alpha(0.1)), Shadow(y: 2, blur: 4, spread: -2, color: k.alpha(0.05))],
            shadowLG: [Shadow(y: 24, blur: 48, spread: -12, color: k.alpha(0.18)), Shadow(y: 8, blur: 16, spread: -8, color: k.alpha(0.08))])
    }()

    static let darkMode: Palette = {
        let k = RGBA(0x000000)
        let bg = RGBA(l: 23.1, c: 0.004, h: 264.5), text = RGBA(l: 96.4, c: 0.002, h: 247.8)
        return Palette(
            dark: true, bg: bg, subtle: RGBA(l: 24.3, c: 0.004, h: 264.5), muted: RGBA(l: 26, c: 0.006, h: 271.2),
            hover: RGBA(l: 28.9, c: 0.006, h: 271.2), active: RGBA(l: 31.8, c: 0.007, h: 274.7),
            border: RGBA(l: 30.8, c: 0.006, h: 258.4), borderStrong: RGBA(l: 35.6, c: 0.007, h: 264.5),
            text: text, text2: RGBA(l: 85, c: 0.005, h: 255), text3: RGBA(l: 73.1, c: 0.008, h: 260.7), text4: RGBA(l: 66, c: 0.009, h: 262),
            primary: text, primaryHover: RGBA(l: 88, c: 0.004, h: 250), onPrimary: bg, favorite: RGBA(0xfacc15),
            danger: RGBA(0xd93a40), dangerHover: RGBA(0xef5f63), dangerText: RGBA(0xff8a8a), dangerSoft: RGBA(0x2a1213), dangerLine: RGBA(0x4c1d1f),
            warnText: RGBA(0xf5c26b), warnSoft: RGBA(0x251c0b), warnLine: RGBA(0x4a3612),
            good: RGBA(0x22c55e), goodText: RGBA(0x6ee7a0), goodSoft: RGBA(0x0e2216), goodLine: RGBA(0x1c4a2c),
            overlay: RGBA(l: 12, c: 0.004, h: 264.5, a: 0.6), tooltipBg: RGBA(l: 18.2, c: 0.004, h: 264.5), tooltipText: text,
            sk: RGBA(l: 26, c: 0.006, h: 271.2), badgeInk: RGBA(0xffffff),
            shadowXS: [Shadow(y: 1, blur: 2, color: k.alpha(0.4))],
            shadowSM: [Shadow(y: 1, blur: 3, color: k.alpha(0.5))],
            shadowMD: [Shadow(y: 8, blur: 20, spread: -6, color: k.alpha(0.6))],
            shadowLG: [Shadow(y: 24, blur: 56, spread: -12, color: k.alpha(0.75)), Shadow(y: 0, blur: 0, spread: 1, color: RGBA(0xffffff, 0.04))])
    }()

    /// `prefers-contrast: more`. The dark theme's own colours win over it in the original's stylesheet.
    var contrast: Palette {
        var p = self
        p.border = RGBA(0xb4b4bb)
        p.borderStrong = RGBA(0x8a8a93)
        return p
    }
}

private struct PaletteKey: EnvironmentKey { static let defaultValue = Palette.light }
private struct NarrowKey: EnvironmentKey { static let defaultValue = false }
private struct WindowSizeKey: EnvironmentKey { static let defaultValue = CGSize(width: 1180, height: 780) }
extension EnvironmentValues {
    var pal: Palette { get { self[PaletteKey.self] } set { self[PaletteKey.self] = newValue } }
    /// The web layout's `max-width: 860px`.
    var narrow: Bool { get { self[NarrowKey.self] } set { self[NarrowKey.self] = newValue } }
    var windowSize: CGSize { get { self[WindowSizeKey.self] } set { self[WindowSizeKey.self] = newValue } }
}

/// Puts the palette, window size and layout class in the environment.
struct Themed<Content: View>: View {
    @ViewBuilder var content: Content
    @Environment(\.colorScheme) private var scheme
    @Environment(\.colorSchemeContrast) private var contrast
    var body: some View {
        GeometryReader { geo in
            let base = scheme == .dark ? Palette.darkMode : .light
            content
                .frame(width: geo.size.width, height: geo.size.height)
                .environment(\.pal, contrast == .increased && scheme == .light ? base.contrast : base)
                .environment(\.windowSize, geo.size)
                .environment(\.narrow, geo.size.width <= 860)
        }
    }
}

// ------------------------------------------------------------------ motion

/// web/src/motion.ts. With reduced motion nothing travels or grows: `ease` is instant, and what opens or closes uses `fade`.
enum Motion {
    static var reduced: Bool { NSWorkspace.shared.accessibilityDisplayShouldReduceMotion || forceReduced }
    static var forceReduced = false
    static func ease(_ seconds: Double) -> Animation? { reduced ? nil : .timingCurve(0.2, 0, 0, 1, duration: seconds) }
    /// For opacity alone: the same with reduced motion.
    static func fade(_ seconds: Double) -> Animation { .timingCurve(0.2, 0, 0, 1, duration: seconds) }
    static var quick: Animation? { ease(0.15) }
    static var smooth: Animation? { ease(0.22) }
    static var reveal: Animation? { ease(0.24) }
}

// ------------------------------------------------------------------ shapes

/// CSS `box-shadow` layers behind a rounded box.
struct BoxShadow: View {
    var layers: [Shadow]
    var radius: CGFloat
    var body: some View {
        ZStack {
            ForEach(layers, id: \.self) { s in
                RoundedRectangle(cornerRadius: max(0, radius + s.spread), style: .circular)
                    .inset(by: -s.spread)
                    .fill(s.color.color)
                    .blur(radius: s.blur / 2)
                    .offset(x: s.x, y: s.y)
            }
        }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}

extension View {
    /// `background`, `border`, `border-radius` and `box-shadow` in one, border inside the box as in CSS.
    func box(_ fill: RGBA = .clear, border: RGBA = .clear, width: CGFloat = 1, radius: CGFloat = 0, shadow: [Shadow] = []) -> some View {
        background {
            ZStack {
                if !shadow.isEmpty { BoxShadow(layers: shadow, radius: radius) }
                RoundedRectangle(cornerRadius: radius, style: .circular).fill(fill.color)
            }
        }
        .overlay {
            if border.a > 0 {
                RoundedRectangle(cornerRadius: radius, style: .circular).strokeBorder(border.color, lineWidth: width).allowsHitTesting(false)
            }
        }
    }

    /// `--focus-ring`: 1.5 px of text-3 around the box.
    func ring(_ on: Bool, radius: CGFloat, _ p: Palette) -> some View {
        overlay {
            if on {
                RoundedRectangle(cornerRadius: radius + 1.5, style: .circular).inset(by: -1.5).strokeBorder(p.text3.color, lineWidth: 1.5).allowsHitTesting(false)
            }
        }
    }

    func lineBelow(_ c: RGBA) -> some View { overlay(alignment: .bottom) { c.color.frame(height: 1).allowsHitTesting(false) } }
    func lineAbove(_ c: RGBA) -> some View { overlay(alignment: .top) { c.color.frame(height: 1).allowsHitTesting(false) } }
}
