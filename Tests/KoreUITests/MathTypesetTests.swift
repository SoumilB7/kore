import AppKit
import Foundation
import SwiftUI
import Testing

@testable import KoreUI

/// A notebook's LaTeX typeset as VS Code shows it (the owner via Kore-main, 2026-12-03): each
/// formula in the table lays out and matches its picture in Tests/Fixtures/math (2×, within a few
/// pixels: `KORE_RECORD_MATH=1` writes them again); an unknown command is refused with its reason;
/// a formula is laid out once; Markdown's `$…$` and `$$…$$` come out of the text before parsing.
@Suite("Notebook math", .serialized) @MainActor
struct MathTypesetTests {
    /// What a notebook asks for, by name: the picture's file name, and the LaTeX.
    static let table: [(name: String, tex: String)] = [
        ("fraction", #"\frac{a+b}{2}"#),
        ("root", #"\sqrt[3]{x^2+1}"#),
        ("sum", #"\sum_{i=1}^{n} i^2 = \frac{n(n+1)(2n+1)}{6}"#),
        ("integral", #"\int_0^\infty e^{-x^2}\,dx = \frac{\sqrt{\pi}}{2}"#),
        ("limit", #"\lim_{x \to 0} \frac{\sin x}{x} = 1"#),
        ("pmatrix", #"\begin{pmatrix} a & b \\ c & d \end{pmatrix}"#),
        ("bmatrix", #"A = \begin{bmatrix} 1 & 0 \\ 0 & 1 \end{bmatrix}"#),
        ("aligned", #"\begin{aligned} f(x) &= (x+1)^2 \\ &= x^2 + 2x + 1 \end{aligned}"#),
        ("cases", #"|x| = \begin{cases} x & x \ge 0 \\ -x & x < 0 \end{cases}"#),
        ("greek", #"\alpha + \beta = \Gamma(\theta) \cdot \Omega"#),
        ("accents", #"\hat{y} = \bar{x} + \vec{v} + \tilde{z} + \dot{a}"#),
        ("colour", #"\color{red}{x} + \textcolor{blue}{y}"#),
        ("blackboard", #"x \in \mathbb{R}^n"#),
        ("binomial", #"\binom{n}{k} = \frac{n!}{k!(n-k)!}"#),
        ("delimiters", #"\left( \frac{1}{2} \right)^2"#),
        ("words", #"\text{MAPE} \leq 5\%"#),
        ("smoothing", #"\hat{y}_t = \alpha y_t + (1-\alpha)\hat{y}_{t-1}"#),
    ]

    static let folder = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        .appendingPathComponent("Fixtures/math")

    static let white = Color.Resolved(red: 1, green: 1, blue: 1)

    /// SwiftPM looks for SwiftMath's bundle in the test bundle's Resources, not beside it where
    /// the build puts it: a link there, once (the build's own folder).
    init() throws {
        let tests = Bundle(for: Marker.self)
        guard let resources = tests.resourceURL else { return }
        let link = resources.appendingPathComponent("SwiftMath_SwiftMath.bundle")
        guard !FileManager.default.fileExists(atPath: link.path) else { return }
        let built = tests.bundleURL.deletingLastPathComponent().appendingPathComponent("SwiftMath_SwiftMath.bundle")
        try FileManager.default.createDirectory(at: resources, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: built)
    }

    private final class Marker {}

    static func drawn(_ tex: String, display: Bool = true, size: CGFloat = 16) -> MathTypeset.Drawn? {
        if case .drawn(let drawn) = MathTypeset.render(tex, display: display, size: size, color: white) { return drawn }
        return nil
    }

    /// The picture at 2×, as the screen draws it.
    static func pixels(_ drawn: MathTypeset.Drawn) -> NSBitmapImageRep? {
        let size = drawn.image.size
        guard let rep = NSBitmapImageRep(
            bitmapDataPlanes: nil, pixelsWide: Int(size.width * 2), pixelsHigh: Int(size.height * 2), bitsPerSample: 8,
            samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)
        else { return nil }
        rep.size = size
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
        NSColor.black.setFill()
        NSRect(origin: .zero, size: size).fill()
        drawn.image.draw(in: NSRect(origin: .zero, size: size))
        NSGraphicsContext.restoreGraphicsState()
        return rep
    }

    /// Pixels that differ by more than a little, of all.
    static func difference(_ a: NSBitmapImageRep, _ b: NSBitmapImageRep) -> Double? {
        guard a.pixelsWide == b.pixelsWide, a.pixelsHigh == b.pixelsHigh else { return nil }
        var off = 0
        for y in 0..<a.pixelsHigh {
            for x in 0..<a.pixelsWide {
                guard let p = a.colorAt(x: x, y: y), let q = b.colorAt(x: x, y: y) else { continue }
                if abs(p.brightnessComponent - q.brightnessComponent) > 0.25 { off += 1 }
            }
        }
        return Double(off) / Double(a.pixelsWide * a.pixelsHigh)
    }

    @Test func everyFormulaInTheTableIsTypesetAndLooksAsItDid() throws {
        let record = ProcessInfo.processInfo.environment["KORE_RECORD_MATH"] == "1"
        if record { try FileManager.default.createDirectory(at: Self.folder, withIntermediateDirectories: true) }
        for (name, tex) in Self.table {
            let drawn = try #require(Self.drawn(tex), "\(name) wasn't typeset: \(tex)")
            #expect(drawn.image.size.width > 10 && drawn.image.size.height > 8, "\(name): \(drawn.image.size)")
            let rep = try #require(Self.pixels(drawn))
            let file = Self.folder.appendingPathComponent("\(name).png")
            if record {
                try #require(rep.representation(using: .png, properties: [:])).write(to: file)
                continue
            }
            let saved = try #require(NSBitmapImageRep(data: try Data(contentsOf: file)), "no picture for \(name): KORE_RECORD_MATH=1")
            let off = try #require(Self.difference(rep, saved), "\(name): \(rep.pixelsWide)×\(rep.pixelsHigh), was \(saved.pixelsWide)×\(saved.pixelsHigh)")
            #expect(off < 0.01, "\(name): \(Int(off * 1000) / 10)% of its pixels changed")
        }
    }

    @Test func displayStyleStacksWhatTextStyleKeepsInLine() throws {
        // A sum's limits go above and below it, and a fraction is full size, as a block.
        let sum = #"\sum_{i=1}^{n} x_i"#
        let block = try #require(Self.drawn(sum, display: true)), line = try #require(Self.drawn(sum, display: false))
        #expect(block.image.size.height > line.image.size.height + 4)
        #expect(block.image.size.width < line.image.size.width)
        // A fraction is two lines high; a matrix of three rows is three.
        let one = try #require(Self.drawn("x")), fraction = try #require(Self.drawn(#"\frac{a}{b}"#))
        let matrix = try #require(Self.drawn(#"\begin{pmatrix} 1 \\ 2 \\ 3 \end{pmatrix}"#))
        #expect(fraction.image.size.height > one.image.size.height * 1.6)
        #expect(matrix.image.size.height > fraction.image.size.height * 1.3)
        // An inline formula sits on the baseline: what's below it is its descent.
        #expect(line.descent > 0 && line.ascent > line.descent)
    }

    @Test func coloursByNameAreTheHexSwiftMathReads() throws {
        #expect(MathTypeset.named(#"\color{red}{x} + \textcolor{Blue}{y} + \colorbox{#ff0}{z} + \color{#00ff00}{w}"#)
            == #"\color{#ff0000}{x} + \textcolor{#0000ff}{y} + \colorbox{#ffff00}{z} + \color{#00ff00}{w}"#)
        #expect(MathTypeset.named(#"\color{nosuchcolour}{x}"#) == #"\color{nosuchcolour}{x}"#)
        // Red is drawn red: some pixels of the picture are reddish, none of white's.
        let drawn = try #require(Self.drawn(#"\color{red}{M}"#))
        let rep = try #require(Self.pixels(drawn))
        var red = 0
        for y in 0..<rep.pixelsHigh { for x in 0..<rep.pixelsWide { if let c = rep.colorAt(x: x, y: y), c.redComponent > 0.6, c.greenComponent < 0.3 { red += 1 } } }
        #expect(red > 20)
    }

    @Test func anUnknownCommandIsRefusedWithItsReason() {
        guard case .failed(let why) = MathTypeset.render(#"\frobnicate{x} + 1"#, display: true, size: 16, color: Self.white) else {
            Issue.record("an unknown command was typeset")
            return
        }
        #expect(why.contains("frobnicate"), "\(why)")
        guard case .failed = MathTypeset.render(#"\frac{a}{b"#, display: true, size: 16, color: Self.white) else {
            Issue.record("an unclosed brace was typeset")
            return
        }
    }

    @Test func aFormulaIsLaidOutOncePerSizeAndColour() {
        let tex = #"\frac{\partial f}{\partial x} \cdot \#(UUID().uuidString.prefix(4))"#
        let before = MathTypeset.laidOut
        _ = MathTypeset.render(tex, display: true, size: 16, color: Self.white)
        _ = MathTypeset.render(tex, display: true, size: 16, color: Self.white)
        #expect(MathTypeset.laidOut == before + 1)
        _ = MathTypeset.render(tex, display: true, size: 20, color: Self.white)
        _ = MathTypeset.render(tex, display: true, size: 16, color: Color.Resolved(red: 1, green: 0, blue: 0))
        #expect(MathTypeset.laidOut == before + 3)
    }

    // MARK: Delimiters and Markdown

    @Test func aLatexOutputsDelimitersSayHowItShows() {
        #expect(MathTypeset.formula(#"$$\frac{a}{b}$$"#)! == (#"\frac{a}{b}"#, true))
        #expect(MathTypeset.formula(#"\[x^2\]"#)! == ("x^2", true))
        #expect(MathTypeset.formula(#"$\displaystyle x$"#)! == (#"\displaystyle x"#, false))
        #expect(MathTypeset.formula(#"\(y\)"#)! == ("y", false))
        #expect(MathTypeset.formula(#"\begin{aligned} a &= b \end{aligned}"#)! == (#"\begin{aligned} a &= b \end{aligned}"#, true))
        // Words around a formula, or two formulas: Markdown with math in it.
        #expect(MathTypeset.formula(#"The mean is $\mu$ and the spread $\sigma$."#) == nil)
        #expect(MathTypeset.formula(#"$a$ and $b$"#) == nil)
    }

    @Test func markdownGivesUpItsFormulasBeforeItsParsed() {
        let text = #"""
        The loss is $L = \sum_i (y_i - \hat{y}_i)^2$, minimised:

        $$\min_\theta L(\theta)$$

        It costs \$5, or $5 and $10 with tax. In code: `cost = $x$`.

        ```python
        print("$not math$")
        ```

        \begin{aligned} a &= b \\ c &= d \end{aligned}
        """#
        let out = MarkdownMath.extract(text)
        #expect(out.formulas == [#"L = \sum_i (y_i - \hat{y}_i)^2"#, #"\min_\theta L(\theta)"#, #"\begin{aligned} a &= b \\ c &= d \end{aligned}"#])
        #expect(out.text.contains("The loss is \u{E000}0\u{E001}, minimised"))
        #expect(out.text.contains("\n\n\u{E002}1\u{E001}\n\n"))
        #expect(out.text.contains(#"It costs \$5, or $5 and $10 with tax. In code: `cost = $x$`."#))
        #expect(out.text.contains(#"print("$not math$")"#))
        #expect(out.text.contains("\u{E002}2\u{E001}"))
        // A paragraph that is one display token is that formula; text with tokens is cut at them.
        #expect(MarkdownMath.displayed("\u{E002}1\u{E001}", in: out.formulas) == #"\min_\theta L(\theta)"#)
        let pieces = MarkdownMath.pieces(AttributedString("so \u{E000}0\u{E001} holds"), formulas: out.formulas)
        #expect(pieces.count == 3)
        if case .formula(let tex) = pieces[1] { #expect(tex == out.formulas[0]) } else { Issue.record("no formula in the middle") }
        // No math: the text as it was, nothing kept.
        #expect(MarkdownMath.extract("# Plain\nNo math here.").formulas.isEmpty)
    }
}
