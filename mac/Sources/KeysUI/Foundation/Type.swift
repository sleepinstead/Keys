import AppKit
import SwiftUI

/// Inter and Geist Mono, the same variable fonts and features (cv11, ss01) the web UI loads.
enum Type {
    private static let sets = ["latin", "latin-ext", "cyrillic", "cyrillic-ext", "greek", "greek-ext", "vietnamese", "symbols2"]
    private static func load(_ family: String) -> [CTFontDescriptor] {
        sets.compactMap { set in
            guard let url = Bundle.keys.url(forResource: "\(family)-\(set)-wght-normal", withExtension: "woff2", subdirectory: "Resources"),
                  let data = try? Data(contentsOf: url),
                  let all = CTFontManagerCreateFontDescriptorsFromData(data as CFData) as? [CTFontDescriptor] else { return nil }
            return all.first
        }
    }
    private static let inter = load("inter"), geist = load("geist-mono")

    struct Key: Hashable { var size: CGFloat, weight: CGFloat, mono: Bool, tabular: Bool }
    private static var cache: [Key: NSFont] = [:]
    private static let wght = 2003265652 // 'wght'

    static func ns(_ size: CGFloat, _ weight: CGFloat = 400, mono: Bool = false, tabular: Bool = false) -> NSFont {
        let key = Key(size: size, weight: weight, mono: mono, tabular: tabular)
        if let f = cache[key] { return f }
        let faces = mono ? geist : inter
        let system = mono ? NSFont.monospacedSystemFont(ofSize: size, weight: .regular) : NSFont.systemFont(ofSize: size)
        guard let first = faces.first else { return system }
        var features = ["cv11", "ss01"].map { [kCTFontOpenTypeFeatureTag: $0, kCTFontOpenTypeFeatureValue: 1] as [CFString: Any] }
        if tabular { features.append([kCTFontOpenTypeFeatureTag: "tnum", kCTFontOpenTypeFeatureValue: 1]) }
        if mono { features.append([kCTFontOpenTypeFeatureTag: "liga", kCTFontOpenTypeFeatureValue: 0]) }
        let variation: [CFString: Any] = [kCTFontVariationAttribute: [wght: weight]]
        let rest = faces.dropFirst().map { CTFontDescriptorCreateCopyWithAttributes($0, variation as CFDictionary) }
        let attributes: [CFString: Any] = [
            kCTFontVariationAttribute: [wght: weight], kCTFontFeatureSettingsAttribute: features,
            kCTFontCascadeListAttribute: rest + [CTFontCopyFontDescriptor(system)],
        ]
        let font = CTFontCreateWithFontDescriptor(CTFontDescriptorCreateCopyWithAttributes(first, attributes as CFDictionary), size, nil) as NSFont
        cache[key] = font
        return font
    }

    /// Height of a line box and where its baseline sits, as WebKit lays out `line-height`.
    static func line(_ size: CGFloat, _ ratio: CGFloat, mono: Bool) -> (height: CGFloat, baseline: CGFloat) {
        let f = ns(size, mono: mono)
        let up = f.ascender.rounded(), down = (-f.descender).rounded()
        let height = (size * ratio + 0.001).rounded(.down)
        return (height, ((height - up - down) / 2).rounded(.down) + up)
    }
}

extension Bundle {
    /// The resources, beside the app's binary when packaged and in the build folder otherwise.
    static let keys: Bundle = {
        if let url = Bundle.main.resourceURL?.appendingPathComponent("Keys_KeysUI.bundle"), let b = Bundle(url: url) { return b }
        return .module
    }()
}

/// Gives text the size and baseline its CSS line box would have.
private struct LineBox: Layout {
    var height: CGFloat, baseline: CGFloat, natural: CGFloat

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        guard let text = subviews.first else { return .zero }
        let size = text.sizeThatFits(ProposedViewSize(width: proposal.width, height: nil))
        let lines = max(1, ((size.height + max(0, height - natural)) / max(height, natural)).rounded())
        return CGSize(width: size.width, height: lines * height)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        guard let text = subviews.first else { return }
        let inner = ProposedViewSize(width: bounds.width, height: nil)
        let d = text.dimensions(in: inner)
        text.place(at: CGPoint(x: bounds.minX, y: bounds.minY + baseline - d[.firstTextBaseline]), proposal: inner)
    }

    func explicitAlignment(of guide: VerticalAlignment, in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGFloat? {
        guide == .firstTextBaseline ? baseline : guide == .lastTextBaseline ? bounds.height - height + baseline : nil
    }
}

/// Text with the web UI's metrics. `lh` is the CSS line-height ratio, `ls` letter-spacing in em.
struct Txt: View {
    var text: Text
    var size: CGFloat, weight: CGFloat, color: RGBA?
    var lh: CGFloat, ls: CGFloat, mono: Bool, tabular: Bool, lines: Int?, align: TextAlignment

    init(_ string: String, _ size: CGFloat = 14, _ weight: CGFloat = 400, _ color: RGBA? = nil, lh: CGFloat = 1.45, ls: CGFloat = 0,
         mono: Bool = false, tabular: Bool = false, lines: Int? = nil, align: TextAlignment = .leading) {
        self.init(Text(verbatim: string), size, weight, color, lh: lh, ls: ls, mono: mono, tabular: tabular, lines: lines, align: align)
    }

    init(_ text: Text, _ size: CGFloat = 14, _ weight: CGFloat = 400, _ color: RGBA? = nil, lh: CGFloat = 1.45, ls: CGFloat = 0,
         mono: Bool = false, tabular: Bool = false, lines: Int? = nil, align: TextAlignment = .leading) {
        (self.text, self.size, self.weight, self.color) = (text, size, weight, color)
        (self.lh, self.ls, self.mono, self.tabular, self.lines, self.align) = (lh, ls, mono, tabular, lines, align)
    }

    @Environment(\.pal) private var pal

    var body: some View {
        let font = Type.ns(size, weight, mono: mono, tabular: tabular)
        let line = Type.line(size, lh, mono: mono)
        let natural = font.ascender - font.descender + font.leading
        LineBox(height: line.height, baseline: line.baseline, natural: natural) {
            text
                .font(Font(font as CTFont))
                .tracking(ls * size)
                .foregroundStyle((color ?? pal.text).color)
                .lineSpacing(max(0, line.height - natural))
                .lineLimit(lines)
                .truncationMode(.tail)
                .multilineTextAlignment(align)
        }
    }
}

/// h1–h3: 600, line-height 1.2, -0.015em.
func Heading(_ s: String, _ size: CGFloat, _ weight: CGFloat = 600, ls: CGFloat = -0.015, lines: Int? = nil, _ color: RGBA? = nil) -> some View {
    Txt(s, size, weight, color, lh: 1.2, ls: ls, lines: lines).accessibilityAddTraits(.isHeader)
}
