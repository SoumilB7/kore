import Foundation
import src

/// The readings behind a notebook's outputs (design §2), kept apart from the views so they're
/// tested as plain values: which MIME type shows, terminal text as a terminal leaves it,
/// traceback colours, a DataFrame's HTML as a table, and LaTeX as styled runs.
enum NotebookOutputKit {}

// MARK: - The richest MIME type

/// What one display_data / execute_result shows: the richest type it carries, as VS Code and
/// Jupyter pick it (image, SVG, HTML, Markdown, LaTeX, then text).
enum NotebookRich: Equatable, Sendable {
    static func pick(_ bundle: MimeBundle) -> NotebookRich { pick { bundle.text($0) } }

    case image(Data)
    case svg(String)
    /// A DataFrame (or any HTML table), read into rows.
    case table(NotebookTable)
    /// Other HTML: its text/plain when there is one, else its text without tags.
    case html(String, plain: String)
    case markdown(String)
    case latex(String)
    case text(String)
    case nothing

    /// From a MIME bundle (nbformat `data`): `text` reads a type's value (lists of lines joined).
    static func pick(_ text: (String) -> String?) -> NotebookRich {
        for type in ["image/png", "image/jpeg", "image/gif", "image/webp"] {
            if let encoded = text(type), let bytes = Data(base64Encoded: encoded, options: .ignoreUnknownCharacters) { return .image(bytes) }
        }
        if let svg = text("image/svg+xml") { return .svg(svg) }
        let plain = text("text/plain").map(NotebookTerminal.trimmed) ?? ""
        if let html = text("text/html") {
            if let table = NotebookTable.parse(html) { return .table(table) }
            return .html(html, plain: plain.isEmpty ? NotebookTable.stripTags(html) : plain)
        }
        if let markdown = text("text/markdown") { return .markdown(markdown) }
        if let latex = text("text/latex") { return .latex(latex) }
        if !plain.isEmpty { return .text(plain) }
        return .nothing
    }
}

// MARK: - Terminal text

enum NotebookTerminal {
    /// nbformat keeps the trailing newline of the last line.
    static func trimmed(_ text: String) -> String {
        text.hasSuffix("\n") ? String(text.dropLast()) : text
    }

    /// Stream text as a terminal leaves it: a carriage return starts its line again (tqdm's bar
    /// redraws in place), a backspace takes the character before it.
    static func settled(_ text: String) -> String {
        guard text.contains("\r") || text.contains("\u{8}") else { return text }
        var lines: [String] = []
        var line: [Character] = []
        var column = 0
        for char in text {
            switch char {
            case "\r\n", "\n":
                lines.append(String(line))
                line = []
                column = 0
            case "\r":
                column = 0
            case "\u{8}":
                column = max(0, column - 1)
            default:
                if column < line.count { line[column] = char } else { line.append(char) }
                column += 1
            }
        }
        lines.append(String(line))
        return lines.joined(separator: "\n")
    }

    /// The first `count` lines and how many there are in all.
    static func head(_ text: String, lines count: Int) -> (shown: String, total: Int)? {
        var total = 1
        var cut: String.Index?
        for index in text.indices where text[index] == "\n" {
            if total == count { cut = index }
            total += 1
        }
        guard let cut, total > count else { return nil }
        return (String(text[..<cut]), total)
    }
}

// MARK: - ANSI colours

/// A traceback's terminal colours, as runs Kore colours with its own palette (design §2e).
struct NotebookANSI: Equatable, Sendable {
    enum Tone: Equatable, Sendable { case plain, red, green, yellow, blue, magenta, cyan, dim }

    struct Run: Equatable, Sendable {
        var text: String
        var tone: Tone
        var bold: Bool
    }

    /// SGR sequences read; any other escape is dropped.
    static func runs(_ text: String) -> [Run] {
        var runs: [Run] = []
        var tone = Tone.plain
        var bold = false
        var current = ""
        func flush() {
            guard !current.isEmpty else { return }
            if let last = runs.last, last.tone == tone, last.bold == bold { runs[runs.count - 1].text += current } else {
                runs.append(Run(text: current, tone: tone, bold: bold))
            }
            current = ""
        }
        var chars = Array(text.unicodeScalars)[...]
        while let scalar = chars.first {
            chars = chars.dropFirst()
            guard scalar == "\u{1B}" else {
                current.unicodeScalars.append(scalar)
                continue
            }
            guard chars.first == "[" else { continue }
            chars = chars.dropFirst()
            var body = ""
            while let next = chars.first {
                chars = chars.dropFirst()
                if (0x40...0x7E).contains(next.value) {
                    if next == "m" {
                        flush()
                        apply(body, tone: &tone, bold: &bold)
                    }
                    break
                }
                body.unicodeScalars.append(next)
            }
        }
        flush()
        return runs
    }

    private static func apply(_ body: String, tone: inout Tone, bold: inout Bool) {
        let codes = body.split(separator: ";", omittingEmptySubsequences: false).map { Int($0) ?? 0 }
        var index = 0
        while index < codes.count {
            let code = codes[index]
            switch code {
            case 0: tone = .plain; bold = false
            case 1: bold = true
            case 2: tone = .dim
            case 22: bold = false
            case 39: tone = .plain
            case 30, 37, 90, 97: tone = .plain
            case 31, 91: tone = .red
            case 32, 92: tone = .green
            case 33, 93: tone = .yellow
            case 34, 94: tone = .blue
            case 35, 95: tone = .magenta
            case 36, 96: tone = .cyan
            case 38:
                // 38;5;n or 38;2;r;g;b: the nearest of the eight.
                if index + 2 < codes.count, codes[index + 1] == 5 {
                    tone = Self.tone(of256: codes[index + 2])
                    index += 2
                } else if index + 4 < codes.count, codes[index + 1] == 2 {
                    tone = Self.tone(r: codes[index + 2], g: codes[index + 3], b: codes[index + 4])
                    index += 4
                }
            default: break
            }
            index += 1
        }
    }

    private static func tone(of256 n: Int) -> Tone {
        switch n {
        case 1, 9: .red
        case 2, 10: .green
        case 3, 11: .yellow
        case 4, 12: .blue
        case 5, 13: .magenta
        case 6, 14: .cyan
        case 8, 240...250: .dim
        default: .plain
        }
    }

    private static func tone(r: Int, g: Int, b: Int) -> Tone {
        if r > 160, g < 120, b < 120 { return .red }
        if g > 160, r < 140, b < 140 { return .green }
        if r > 160, g > 140, b < 120 { return .yellow }
        if b > 160, r < 120 { return g > 160 ? .cyan : .blue }
        return .plain
    }

    static func stripped(_ text: String) -> String { runs(text).map(\.text).joined() }
}

// MARK: - HTML tables (DataFrames)

/// An HTML table as pandas writes a DataFrame: header rows, then body rows whose first cells
/// may be `th` (the index). The note pandas adds under a cut frame ("5 rows × 3 columns").
struct NotebookTable: Equatable, Sendable {
    struct Cell: Equatable, Sendable {
        var text: String
        var header: Bool
    }

    var head: [[Cell]]
    var rows: [[Cell]]
    var note: String?

    static func parse(_ html: String) -> NotebookTable? {
        guard let tableStart = html.range(of: "<table", options: .caseInsensitive),
            let tableEnd = html.range(of: "</table>", options: [.caseInsensitive, .backwards])
        else { return nil }
        let table = String(html[tableStart.lowerBound..<tableEnd.upperBound])
        // Nothing but the table and a note: other HTML (a styled report) isn't a frame.
        let outside = stripTags(String(html[..<tableStart.lowerBound]) + String(html[tableEnd.upperBound...]))
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard outside.count < 80, !table.lowercased().contains("<table", after: 1) else { return nil }
        var head: [[Cell]] = []
        var rows: [[Cell]] = []
        let lower = table.lowercased()
        let theadEnd = lower.range(of: "</thead>")
        for (range, cells) in Self.rows(in: table) {
            if let theadEnd, range.lowerBound < theadEnd.lowerBound { head.append(cells) } else { rows.append(cells) }
        }
        // No thead: a first row of only th is the header.
        if theadEnd == nil, let first = rows.first, first.allSatisfy(\.header) {
            head = [first]
            rows.removeFirst()
        }
        guard !head.isEmpty || !rows.isEmpty else { return nil }
        return NotebookTable(head: head, rows: rows, note: outside.isEmpty ? nil : outside)
    }

    private static func rows(in table: String) -> [(Range<String.Index>, [Cell])] {
        var found: [(Range<String.Index>, [Cell])] = []
        var search = table.startIndex..<table.endIndex
        while let open = table.range(of: "<tr", options: .caseInsensitive, range: search),
            let close = table.range(of: "</tr>", options: .caseInsensitive, range: open.upperBound..<table.endIndex)
        {
            let row = String(table[open.upperBound..<close.lowerBound])
            found.append((open.lowerBound..<close.upperBound, cells(in: row)))
            search = close.upperBound..<table.endIndex
        }
        return found
    }

    private static func cells(in row: String) -> [Cell] {
        var cells: [Cell] = []
        var search = row.startIndex..<row.endIndex
        while let open = row.range(of: "<t[hd][\\s>]", options: [.regularExpression, .caseInsensitive], range: search) {
            let header = row[row.index(after: open.lowerBound)...].lowercased().hasPrefix("th")
            guard let tagEnd = row.range(of: ">", range: open.lowerBound..<row.endIndex) else { break }
            let attributes = String(row[open.lowerBound..<tagEnd.lowerBound])
            let closer = header ? "</th>" : "</td>"
            let end = row.range(of: closer, options: .caseInsensitive, range: tagEnd.upperBound..<row.endIndex)
            let content = String(row[tagEnd.upperBound..<(end?.lowerBound ?? row.endIndex)])
            let cell = Cell(text: stripTags(content).trimmingCharacters(in: .whitespacesAndNewlines), header: header)
            // colspan repeats the cell as blanks after it, so columns line up.
            cells.append(cell)
            if let span = Self.span(attributes), span > 1 { cells += Array(repeating: Cell(text: "", header: header), count: span - 1) }
            search = (end?.upperBound ?? row.endIndex)..<row.endIndex
        }
        return cells
    }

    private static func span(_ attributes: String) -> Int? {
        guard let range = attributes.range(of: "colspan=\"?([0-9]+)", options: [.regularExpression, .caseInsensitive]) else { return nil }
        return Int(attributes[range].filter(\.isNumber))
    }

    /// Text without tags, entities decoded, runs of white space as one.
    static func stripTags(_ html: String) -> String {
        var text = html.replacingOccurrences(of: "<br\\s*/?>", with: "\n", options: [.regularExpression, .caseInsensitive])
        text = text.replacingOccurrences(of: "<style[^>]*>[\\s\\S]*?</style>", with: "", options: [.regularExpression, .caseInsensitive])
        text = text.replacingOccurrences(of: "<[^>]+>", with: "", options: .regularExpression)
        return decode(text)
    }

    static func decode(_ text: String) -> String {
        guard text.contains("&") else { return text }
        var out = text
        for (entity, char) in [("&lt;", "<"), ("&gt;", ">"), ("&quot;", "\""), ("&#39;", "'"), ("&apos;", "'"), ("&nbsp;", " "), ("&times;", "×"), ("&hellip;", "…")] {
            out = out.replacingOccurrences(of: entity, with: char)
        }
        // Numeric entities, then the ampersand last.
        while let range = out.range(of: "&#[0-9]+;", options: .regularExpression),
            let code = UInt32(out[range].dropFirst(2).dropLast()), let scalar = Unicode.Scalar(code)
        {
            out.replaceSubrange(range, with: String(Character(scalar)))
        }
        return out.replacingOccurrences(of: "&amp;", with: "&")
    }

    /// The table as tab-separated text (Copy Output), header first.
    var tsv: String {
        (head + rows).map { $0.map(\.text).joined(separator: "\t") }.joined(separator: "\n")
    }

    /// As CSV for Kore's grid ("Open in the grid"): the last header row names the columns.
    var csv: String {
        func quote(_ s: String) -> String { s.contains(where: { $0 == "," || $0 == "\"" || $0 == "\n" }) ? "\"" + s.replacingOccurrences(of: "\"", with: "\"\"") + "\"" : s }
        let width = (head + rows).map(\.count).max() ?? 0
        var names = head.last?.map(\.text) ?? []
        // pandas' second header row names the index alone: fold it into the first.
        if head.count == 2, let first = head.first?.map(\.text), let second = head.last?.map(\.text) {
            names = zip(first, second).map { $0.isEmpty ? $1 : $0 }
        }
        names += Array(repeating: "", count: max(0, width - names.count))
        return ([names] + rows.map { $0.map(\.text) }).map { $0.map(quote).joined(separator: ",") }.joined(separator: "\n") + "\n"
    }
}

private extension String {
    func contains(_ other: String, after count: Int) -> Bool {
        var search = startIndex..<endIndex
        var seen = 0
        while let found = range(of: other, range: search) {
            seen += 1
            if seen > count { return true }
            search = found.upperBound..<endIndex
        }
        return false
    }
}

// MARK: - LaTeX

/// A display formula as styled runs (design §2d): letters italic, digits, operators and
/// `\text{}` upright, `^` and `_` raised and lowered. Commands Kore doesn't know show as
/// written, without the backslash.
enum NotebookLaTeX {
    enum Shift: Equatable, Sendable { case none, up, down }

    struct Run: Equatable, Sendable {
        var text: String
        var italic: Bool
        var shift: Shift
    }

    static let symbols: [String: String] = [
        "alpha": "α", "beta": "β", "gamma": "γ", "delta": "δ", "epsilon": "ε", "varepsilon": "ε", "zeta": "ζ", "eta": "η",
        "theta": "θ", "iota": "ι", "kappa": "κ", "lambda": "λ", "mu": "μ", "nu": "ν", "xi": "ξ", "pi": "π", "rho": "ρ",
        "sigma": "σ", "tau": "τ", "upsilon": "υ", "phi": "φ", "varphi": "φ", "chi": "χ", "psi": "ψ", "omega": "ω",
        "Gamma": "Γ", "Delta": "Δ", "Theta": "Θ", "Lambda": "Λ", "Xi": "Ξ", "Pi": "Π", "Sigma": "Σ", "Phi": "Φ", "Psi": "Ψ", "Omega": "Ω",
        "cdot": "·", "times": "×", "div": "÷", "pm": "±", "mp": "∓", "leq": "≤", "le": "≤", "geq": "≥", "ge": "≥", "neq": "≠", "ne": "≠",
        "approx": "≈", "sim": "∼", "equiv": "≡", "propto": "∝", "infty": "∞", "sum": "∑", "prod": "∏", "int": "∫", "partial": "∂",
        "nabla": "∇", "to": "→", "rightarrow": "→", "leftarrow": "←", "Rightarrow": "⇒", "iff": "⇔", "in": "∈", "notin": "∉",
        "subset": "⊂", "cup": "∪", "cap": "∩", "forall": "∀", "exists": "∃", "ldots": "…", "cdots": "⋯", "log": "log", "ln": "ln",
        "exp": "exp", "sin": "sin", "cos": "cos", "tan": "tan", "max": "max", "min": "min", "lim": "lim", "mathbb{R}": "ℝ",
    ]
    static let accents: [String: String] = ["hat": "\u{302}", "bar": "\u{304}", "tilde": "\u{303}", "dot": "\u{307}", "vec": "\u{20D7}", "overline": "\u{305}"]
    static let spaces: [String: String] = [",": "\u{2009}", ";": "\u{2005}", ":": "\u{2005}", "quad": "\u{2003}", "qquad": "\u{2003}\u{2003}", " ": " ", "!": ""]
    static let words: Set<String> = ["log", "ln", "exp", "sin", "cos", "tan", "max", "min", "lim"]

    static func runs(_ source: String) -> [Run] {
        var tex = source.trimmingCharacters(in: .whitespacesAndNewlines)
        for (open, close) in [("$$", "$$"), ("\\[", "\\]"), ("\\(", "\\)"), ("$", "$")] where tex.hasPrefix(open) && tex.hasSuffix(close) && tex.count >= open.count + close.count {
            tex = String(tex.dropFirst(open.count).dropLast(close.count))
            break
        }
        var reader = Reader(Array(tex))
        var runs: [Run] = []
        reader.read(into: &runs, shift: .none, upright: false, until: nil)
        return merged(runs)
    }

    private static func merged(_ runs: [Run]) -> [Run] {
        var out: [Run] = []
        for run in runs where !run.text.isEmpty {
            if let last = out.last, last.italic == run.italic, last.shift == run.shift { out[out.count - 1].text += run.text } else { out.append(run) }
        }
        return out
    }

    private struct Reader {
        var chars: [Character]
        var at = 0
        init(_ chars: [Character]) { self.chars = chars }

        mutating func read(into runs: inout [Run], shift: Shift, upright: Bool, until end: Character?) {
            while at < chars.count {
                let c = chars[at]
                if let end, c == end { at += 1; return }
                at += 1
                switch c {
                case "\\":
                    command(into: &runs, shift: shift, upright: upright)
                case "^", "_":
                    let next: Shift = c == "^" ? .up : .down
                    script(into: &runs, shift: shift == .none ? next : shift)
                case "{":
                    read(into: &runs, shift: shift, upright: upright, until: "}")
                case "}":
                    continue
                case "-":
                    runs.append(Run(text: "\u{2212}", italic: false, shift: shift))
                case "+", "=", "<", ">", "(", ")", "[", "]", "|", ",", ".", "/", "!", "'":
                    let spaced = ["+", "=", "<", ">"].contains(c) && shift == .none
                    runs.append(Run(text: spaced ? " \(c) " : String(c), italic: false, shift: shift))
                case " ", "\n", "\t", "~", "&":
                    if c == "~" { runs.append(Run(text: " ", italic: false, shift: shift)) }
                default:
                    runs.append(Run(text: String(c), italic: !upright && c.isLetter, shift: shift))
                }
            }
        }

        /// One character or a `{…}` group, raised or lowered.
        mutating func script(into runs: inout [Run], shift: Shift) {
            guard at < chars.count else { return }
            if chars[at] == "{" {
                at += 1
                read(into: &runs, shift: shift, upright: false, until: "}")
            } else if chars[at] == "\\" {
                at += 1
                command(into: &runs, shift: shift, upright: false)
            } else {
                let c = chars[at]
                at += 1
                runs.append(Run(text: c == "-" ? "\u{2212}" : String(c), italic: c.isLetter, shift: shift))
            }
        }

        mutating func name() -> String {
            guard at < chars.count else { return "" }
            if !chars[at].isLetter {
                let one = String(chars[at])
                at += 1
                return one
            }
            var word = ""
            while at < chars.count, chars[at].isLetter {
                word.append(chars[at])
                at += 1
            }
            return word
        }

        mutating func group() -> [Character] {
            while at < chars.count, chars[at] == " " { at += 1 }
            guard at < chars.count else { return [] }
            guard chars[at] == "{" else {
                defer { at += 1 }
                return [chars[at]]
            }
            var depth = 0
            var body: [Character] = []
            while at < chars.count {
                let c = chars[at]
                at += 1
                if c == "{" { depth += 1; if depth == 1 { continue } }
                if c == "}" { depth -= 1; if depth == 0 { break } }
                body.append(c)
            }
            return body
        }

        mutating func command(into runs: inout [Run], shift: Shift, upright: Bool) {
            let word = name()
            if let space = NotebookLaTeX.spaces[word] {
                runs.append(Run(text: space, italic: false, shift: shift))
            } else if word == "left" || word == "right" || word == "big" || word == "Big" || word == "displaystyle" {
                return
            } else if word == "text" || word == "mathrm" || word == "operatorname" || word == "textrm" || word == "mathbf" {
                var inner = Reader(group())
                inner.read(into: &runs, shift: shift, upright: true, until: nil)
            } else if word == "mathbb", let symbol = NotebookLaTeX.symbols["mathbb{\(String(group()))}"] {
                runs.append(Run(text: symbol, italic: false, shift: shift))
            } else if let mark = NotebookLaTeX.accents[word] {
                var inner: [Run] = []
                var reader = Reader(group())
                reader.read(into: &inner, shift: shift, upright: upright, until: nil)
                if !inner.isEmpty { inner[inner.count - 1].text += mark }
                runs += inner
            } else if word == "frac" || word == "dfrac" || word == "tfrac" {
                for (index, part) in [group(), group()].enumerated() {
                    if index == 1 { runs.append(Run(text: "/", italic: false, shift: shift)) }
                    var reader = Reader(part)
                    var inner: [Run] = []
                    reader.read(into: &inner, shift: shift, upright: upright, until: nil)
                    let wrap = inner.map(\.text).joined().count > 1
                    if wrap { runs.append(Run(text: "(", italic: false, shift: shift)) }
                    runs += inner
                    if wrap { runs.append(Run(text: ")", italic: false, shift: shift)) }
                }
            } else if word == "sqrt" {
                runs.append(Run(text: "√(", italic: false, shift: shift))
                var reader = Reader(group())
                reader.read(into: &runs, shift: shift, upright: upright, until: nil)
                runs.append(Run(text: ")", italic: false, shift: shift))
            } else if let symbol = NotebookLaTeX.symbols[word] {
                let spaced = ["leq", "le", "geq", "ge", "neq", "ne", "approx", "equiv", "to", "rightarrow", "Rightarrow", "in", "sim", "pm", "times", "cdot"].contains(word) && shift == .none
                runs.append(Run(text: spaced ? " \(symbol) " : symbol, italic: false, shift: shift))
            } else if ["{", "}", "%", "$", "#", "_", "&"].contains(word) {
                runs.append(Run(text: word, italic: false, shift: shift))
            } else {
                runs.append(Run(text: word, italic: false, shift: shift))
            }
        }
    }
}
