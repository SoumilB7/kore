import Foundation
import SwiftUI

/// Math in a notebook's Markdown, as Jupyter and VS Code read it: `$…$` in a line, `$$…$$` and
/// `\begin{…}…\end{…}` as a block. Before the Markdown is parsed each formula is taken out and a
/// token left in its place (so `_` and `*` inside it aren't emphasis); the views put the typeset
/// formula where its token is (`MathTypeset`). Code spans and fences keep their `$`, and `\$` is
/// a dollar.
enum MarkdownMath {
    /// A formula in a line: `inline`, its number, `close`.
    static let inline: Character = "\u{E000}"
    /// A formula as its own block.
    static let display: Character = "\u{E002}"
    static let close: Character = "\u{E001}"

    struct Extracted: Sendable {
        let text: String
        let formulas: [String]
    }

    private final class Kept: NSObject {
        let extracted: Extracted
        init(_ extracted: Extracted) { self.extracted = extracted }
    }

    nonisolated(unsafe) private static let kept: NSCache<NSString, Kept> = {
        let cache = NSCache<NSString, Kept>()
        cache.countLimit = 400
        return cache
    }()

    /// Whether `text` has a `$` that isn't `\$`.
    static func hasDollar(_ text: String) -> Bool {
        var escaped = false
        for c in text {
            if c == "$", !escaped { return true }
            escaped = c == "\\" && !escaped
        }
        return false
    }

    /// `source` with its formulas taken out (kept: a cell's text is read again on every redraw).
    static func extract(_ source: String) -> Extracted {
        guard hasDollar(source) || source.contains("\\begin{") else { return Extracted(text: source, formulas: []) }
        if let found = kept.object(forKey: source as NSString) { return found.extracted }
        let extracted = scan(source)
        kept.setObject(Kept(extracted), forKey: source as NSString)
        return extracted
    }

    private static func scan(_ source: String) -> Extracted {
        let chars = Array(source)
        var out = ""
        var formulas: [String] = []
        var i = 0
        var lineStart = true
        var fence: String?

        func token(_ kind: Character, _ tex: String) -> String {
            formulas.append(tex)
            return String(kind) + String(formulas.count - 1) + String(close)
        }
        func line(from at: Int) -> String {
            var end = at
            while end < chars.count, chars[end] != "\n" { end += 1 }
            return String(chars[at..<end])
        }
        func find(_ needle: [Character], from at: Int) -> Int? {
            guard needle.count <= chars.count else { return nil }
            var k = at
            while k + needle.count <= chars.count {
                if Array(chars[k..<(k + needle.count)]) == needle { return k }
                // An escaped letter (`\$`) is never the start of what's looked for.
                k += chars[k] == "\\" ? 2 : 1
            }
            return nil
        }

        while i < chars.count {
            let c = chars[i]
            if lineStart {
                let text = line(from: i)
                let bare = text.trimmingCharacters(in: .whitespaces)
                // A fence's lines are copied as they are.
                if let open = fence {
                    if bare.hasPrefix(open) { fence = nil }
                    out += text
                    i += text.count
                    lineStart = false
                    continue
                }
                if bare.hasPrefix("```") || bare.hasPrefix("~~~") {
                    fence = String(bare.prefix(3))
                    out += text
                    i += text.count
                    lineStart = false
                    continue
                }
                // An environment that starts a line runs to its \end.
                if bare.hasPrefix("\\begin{"), let nameEnd = bare.firstIndex(of: "}") {
                    let name = String(bare[bare.index(bare.startIndex, offsetBy: 7)..<nameEnd])
                    let end = Array("\\end{\(name)}")
                    if let at = find(end, from: i + 1) {
                        out += "\n\n" + token(display, String(chars[i..<(at + end.count)])) + "\n\n"
                        i = at + end.count
                        lineStart = false
                        continue
                    }
                }
            }
            lineStart = c == "\n"
            switch c {
            case "\\" where i + 1 < chars.count:
                out.append(c)
                out.append(chars[i + 1])
                lineStart = chars[i + 1] == "\n"
                i += 2
            case "`":
                // A code span: its own run of backticks closes it.
                var run = 0
                while i + run < chars.count, chars[i + run] == "`" { run += 1 }
                let ticks = Array(repeating: Character("`"), count: run)
                var k = i + run
                var closed: Int?
                while k + run <= chars.count {
                    if Array(chars[k..<(k + run)]) == ticks, k + run == chars.count || chars[k + run] != "`" { closed = k; break }
                    k += 1
                }
                let end = closed.map { $0 + run } ?? i + run
                out += String(chars[i..<end])
                i = end
            case "$" where i + 1 < chars.count && chars[i + 1] == "$":
                if let at = find(["$", "$"], from: i + 2) {
                    out += "\n\n" + token(display, String(chars[(i + 2)..<at])) + "\n\n"
                    i = at + 2
                } else {
                    out += "$$"
                    i += 2
                }
            case "$":
                if let at = closingDollar(chars, after: i) {
                    out += token(inline, String(chars[(i + 1)..<at]))
                    i = at + 1
                } else {
                    out.append(c)
                    i += 1
                }
            default:
                out.append(c)
                i += 1
            }
        }
        return Extracted(text: out, formulas: formulas)
    }

    /// The `$` that closes one at `open`, in the same paragraph: the opening one has a letter right
    /// after it, the closing one a letter right before it and no digit after (so "$5 and $10" is
    /// money, not math).
    private static func closingDollar(_ chars: [Character], after open: Int) -> Int? {
        guard open + 1 < chars.count, !chars[open + 1].isWhitespace, chars[open + 1] != "$" else { return nil }
        var k = open + 1
        while k < chars.count {
            let c = chars[k]
            if c == "\\" { k += 2; continue }
            if c == "\n", k + 1 < chars.count, chars[k + 1] == "\n" { return nil }
            if c == "$" {
                let before = chars[k - 1]
                let after = k + 1 < chars.count ? chars[k + 1] : " "
                if !before.isWhitespace, !after.isNumber { return k }
                return nil
            }
            k += 1
        }
        return nil
    }

    /// The formula a block is, when its whole text is a display token.
    static func displayed(_ text: String, in formulas: [String]) -> String? {
        let bare = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard bare.first == display, bare.last == close, let n = Int(bare.dropFirst().dropLast()), formulas.indices.contains(n) else { return nil }
        return formulas[n]
    }

    /// A line's text cut at its tokens: text, then a formula, and so on.
    enum Piece {
        case text(AttributedString)
        case formula(String)
    }

    static func pieces(_ text: AttributedString, formulas: [String]) -> [Piece] {
        var pieces: [Piece] = []
        let characters = text.characters
        var from = characters.startIndex
        while let start = characters[from...].firstIndex(where: { $0 == inline || $0 == display }),
            let end = characters[start...].firstIndex(of: close),
            let n = Int(String(characters[characters.index(after: start)..<end])), formulas.indices.contains(n)
        {
            if start > from { pieces.append(.text(AttributedString(text[from..<start]))) }
            pieces.append(.formula(formulas[n]))
            from = characters.index(after: end)
        }
        if from < characters.endIndex { pieces.append(.text(AttributedString(text[from..<characters.endIndex]))) }
        return pieces
    }
}

private struct MarkdownFormulasKey: EnvironmentKey {
    static let defaultValue: [String]? = nil
}

extension EnvironmentValues {
    /// The formulas a notebook's Markdown took out (`MarkdownMath`); nil outside notebooks.
    var markdownFormulas: [String]? {
        get { self[MarkdownFormulasKey.self] }
        set { self[MarkdownFormulasKey.self] = newValue }
    }
}

/// A line of Markdown with formulas in it: its text, and each formula typeset on its baseline.
struct MathRunText: View {
    let text: AttributedString
    let formulas: [String]
    @Environment(\.self) private var environment

    var body: some View {
        let size = TextStyle.Notebook.mathInlineSize
        let color = Theme.text.resolve(in: environment)
        return MarkdownMath.pieces(text, formulas: formulas).reduce(Text("")) { line, piece in
            switch piece {
            case .text(let words):
                return line + Text(words)
            case .formula(let tex):
                switch MathTypeset.render(tex, display: false, size: size, color: color) {
                case .drawn(let drawn):
                    return line + Text(Image(nsImage: drawn.image)).baselineOffset(-drawn.descent)
                case .failed:
                    return line + Text("$\(tex)$").font(Font(TextStyle.editorFont))
                }
            }
        }
    }
}
