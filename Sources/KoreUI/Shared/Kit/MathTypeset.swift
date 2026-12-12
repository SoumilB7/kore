import AppKit
import SwiftMath
import SwiftUI

package enum MathTypeset {
    struct Drawn {
        let image: NSImage
        let ascent: CGFloat
        let descent: CGFloat
    }

    enum Outcome {
        case drawn(Drawn)
        case failed(String)
    }

    private final class Kept: NSObject {
        let outcome: Outcome
        init(_ outcome: Outcome) { self.outcome = outcome }
    }

    nonisolated(unsafe) private static let kept: NSCache<NSString, Kept> = {
        let cache = NSCache<NSString, Kept>()
        cache.countLimit = 600
        return cache
    }()

    @MainActor static var laidOut = 0
    @MainActor private static var recent: [String] = []

    @MainActor package static func typesetLately(_ tex: String) -> Bool { recent.contains(tex) }

    @MainActor static func render(_ tex: String, display: Bool, size: CGFloat, color: Color.Resolved) -> Outcome {
        let key = "\(display ? "d" : "t")|\(size)|\(color.red),\(color.green),\(color.blue),\(color.opacity)|\(tex)" as NSString
        if let found = kept.object(forKey: key) { return found.outcome }
        laidOut += 1
        let outcome = typeset(tex, display: display, size: size, color: NSColor(red: CGFloat(color.red), green: CGFloat(color.green), blue: CGFloat(color.blue), alpha: CGFloat(color.opacity)))
        if case .drawn = outcome {
            recent.append(tex)
            if recent.count > 256 { recent.removeFirst(recent.count - 256) }
        }
        kept.setObject(Kept(outcome), forKey: key)
        return outcome
    }

    private static func typeset(_ tex: String, display: Bool, size: CGFloat, color: NSColor) -> Outcome {
        guard fontsShipped else { return .failed("Kore's math fonts are missing") }
        let body = tex.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !body.isEmpty else { return .failed("an empty formula") }
        _ = asKaTeXDoes
        var image = MathImage(latex: named(body), fontSize: size, textColor: color, labelMode: display ? .display : .text, textAlignment: .left)
        image.font = .latinModernFont
        let (error, picture, layout) = image.asImage()
        if let error { return .failed(error.localizedDescription) }
        guard let picture, let layout, picture.size.width > 0 else { return .failed("nothing to draw") }
        return .drawn(Drawn(image: picture, ascent: layout.ascent, descent: layout.descent))
    }

    static let colours: [String: String] = [
        "black": "#000000", "white": "#ffffff", "red": "#ff0000", "green": "#008000", "blue": "#0000ff",
        "cyan": "#00ffff", "magenta": "#ff00ff", "yellow": "#ffff00", "orange": "#ffa500", "purple": "#800080",
        "violet": "#ee82ee", "pink": "#ffc0cb", "brown": "#a52a2a", "gray": "#808080", "grey": "#808080",
        "lightgray": "#d3d3d3", "darkgray": "#a9a9a9", "teal": "#008080", "olive": "#808000", "navy": "#000080",
        "maroon": "#800000", "lime": "#00ff00", "aqua": "#00ffff", "fuchsia": "#ff00ff", "silver": "#c0c0c0",
        "gold": "#ffd700", "indigo": "#4b0082", "crimson": "#dc143c", "coral": "#ff7f50", "salmon": "#fa8072",
        "tomato": "#ff6347", "orchid": "#da70d6", "plum": "#dda0dd", "tan": "#d2b48c", "khaki": "#f0e68c",
        "turquoise": "#40e0d0", "skyblue": "#87ceeb", "royalblue": "#4169e1", "steelblue": "#4682b4",
        "darkblue": "#00008b", "darkred": "#8b0000", "darkgreen": "#006400", "darkorange": "#ff8c00",
        "forestgreen": "#228b22", "seagreen": "#2e8b57", "slategray": "#708090", "chocolate": "#d2691e",
    ]

    static func named(_ tex: String) -> String {
        guard tex.contains("color") else { return tex }
        var out = tex
        for command in ["color", "textcolor", "colorbox"] {
            var search = out.startIndex
            while let found = out.range(of: "\\\(command){", range: search..<out.endIndex) {
                guard let close = out[found.upperBound...].firstIndex(of: "}") else { break }
                let name = out[found.upperBound..<close].trimmingCharacters(in: .whitespaces).lowercased()
                var hex = colours[name]
                if hex == nil, name.hasPrefix("#"), name.count == 4 { hex = "#" + name.dropFirst().map { "\($0)\($0)" }.joined() }
                if let hex {
                    out.replaceSubrange(found.upperBound..<close, with: hex)
                    search = out.index(found.upperBound, offsetBy: hex.count)
                } else {
                    search = close
                }
            }
        }
        return out
    }

    private static let asKaTeXDoes: Void = { MTLayoutConventions.current = .tex }()

    private static let fontsShipped: Bool = {
        var places = [Bundle.main.resourceURL, Bundle(for: Kept.self).resourceURL, Bundle.main.bundleURL]
        #if DEBUG
            if let path = ProcessInfo.processInfo.environment["PACKAGE_RESOURCE_BUNDLE_PATH"] { places.insert(URL(fileURLWithPath: path).deletingLastPathComponent(), at: 0) }
        #endif
        guard let bundle = places.lazy.compactMap({ $0.flatMap { Bundle(url: $0.appendingPathComponent("SwiftMath_SwiftMath.bundle")) } }).first,
            let fonts = bundle.url(forResource: "mathFonts", withExtension: "bundle").flatMap(Bundle.init(url:))
        else { return false }
        return fonts.path(forResource: MathFont.latinModernFont.rawValue, ofType: "otf") != nil
            && fonts.url(forResource: MathFont.latinModernFont.rawValue, withExtension: "plist") != nil
    }()

    static func formula(_ source: String) -> (tex: String, display: Bool)? {
        let text = source.trimmingCharacters(in: .whitespacesAndNewlines)
        for (open, close, display) in [("$$", "$$", true), ("\\[", "\\]", true), ("\\(", "\\)", false), ("$", "$", false)]
        where text.hasPrefix(open) && text.hasSuffix(close) && text.count >= open.count + close.count {
            let inner = String(text.dropFirst(open.count).dropLast(close.count))
            return MarkdownMath.hasDollar(inner) ? nil : (inner, display)
        }
        return MarkdownMath.hasDollar(text) ? nil : (text, true)
    }
}

struct MathBlock: View {
    let tex: String
    var size: CGFloat
    var display = true
    var color: Color = Theme.text
    @Environment(\.self) private var environment

    var body: some View {
        switch MathTypeset.render(tex, display: display, size: size, color: color.resolve(in: environment)) {
        case .drawn(let drawn):
            ScrollView(.horizontal, showsIndicators: false) {
                Image(nsImage: drawn.image)
                    .accessibilityLabel(tex)
                    .storyID(StoryID.Notebook.math(tex))
            }
            .scrollBounceBehavior(.basedOnSize, axes: .horizontal)
            .frame(height: drawn.image.size.height)
        case .failed(let why):
            MathAsWritten(tex: tex, why: why)
        }
    }
}

struct MathAsWritten: View {
    let tex: String
    let why: String

    var body: some View {
        VStack(alignment: .leading, spacing: Space.xs) {
            Text(tex)
                .font(Font(TextStyle.editorFont))
                .foregroundStyle(Theme.text)
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
            Text("Couldn't render: \(why)")
                .font(TextStyle.caption)
                .foregroundStyle(Theme.tertiary)
        }
        .storyID(StoryID.Notebook.mathUnrendered(tex))
    }
}
