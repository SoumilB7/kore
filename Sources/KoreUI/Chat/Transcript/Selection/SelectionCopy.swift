import Foundation
import KoreCore

@MainActor
enum SelectionCopy {
    struct Shown {
        enum Kind { case message, answer, plan, notice, summary, thinking, tool, file }
        let entry: TranscriptStore.Entry
        let kind: Kind
        let open: Bool
    }

    static func rows(_ store: TranscriptStore) -> [Shown] {
        var seen = Set<UUID>()
        var out: [Shown] = []
        func add(_ e: TranscriptStore.Entry, _ kind: Shown.Kind, _ open: Bool) {
            if seen.insert(e.id).inserted { out.append(Shown(entry: e, kind: kind, open: open)) }
        }
        for section in store.sections {
            if let header = section.header { add(header, .message, true) }
            for item in section.items {
                switch item.row {
                case .message(let e, _, _): add(e, .message, true)
                case .entry(let e):
                    switch e.kind {
                    case .answer: add(e, .answer, true)
                    case .plan: add(e, .plan, true)
                    case .notice: add(e, .notice, true)
                    case .user, .peer: add(e, .message, true)
                    default: break
                    }
                case .tool(let e, let open): add(e, .tool, open)
                case .thinking(let e, let open): add(e, .thinking, open)
                case .file(let e, let open, _): add(e, .file, open)
                case .summary(let e, let expanded): add(e, .summary, expanded)
                default: break
                }
            }
        }
        return out
    }

    static func text(_ store: TranscriptStore, from start: TextPoint, to end: TextPoint) -> String {
        guard let s = store.index(of: start.entry), let e = store.index(of: end.entry) else { return "" }
        let agent = store.agentName
        var messages: [(who: String, parts: [String])] = []
        for row in rows(store) {
            guard let i = store.index(of: row.entry.id), s <= i, i <= e else { continue }
            let lo = row.entry.id == start.entry ? start : nil
            let hi = row.entry.id == end.entry ? end : nil
            guard let part = text(row, lo, hi), !part.isEmpty else { continue }
            let who = switch row.entry.kind {
            case .user: "You"
            case .peer: row.entry.from ?? "Peer"
            default: agent
            }
            if row.kind != .message, messages.last?.who == who { messages[messages.count - 1].parts.append(part) }
            else { messages.append((who, [part])) }
        }
        if messages.count == 1 { return messages[0].parts.joined(separator: "\n\n") }
        return messages.map { $0.who + ":\n" + $0.parts.joined(separator: "\n\n") }.joined(separator: "\n\n")
    }

    private static func text(_ row: Shown, _ lo: TextPoint?, _ hi: TextPoint?) -> String? {
        let e = row.entry
        let clip = Clip(lo: lo, hi: hi, plainText: true)
        switch row.kind {
        case .message:
            let text = clip.plain(messageText(e.text), [0])
            return text.isEmpty ? nil : text
        case .answer:
            return answer(e, clip)
        case .plan:
            return clip.span([0]).map { clip.inline(planMarkdown(e.text), $0) }
        case .notice:
            return clip.plain(e.text, [0])
        case .summary, .thinking:
            return row.open ? clip.plain(e.text, [0]) : nil
        case .tool:
            let header = ToolItem.isShell(e) ? clip.plain(ToolItem.headerText(e), [-1]) : ""
            guard row.open else { return header.isEmpty ? nil : header }
            let parts = ToolItem.parts(e)
            var blocks = parts.enumerated().compactMap { i, part -> String? in
                let text = clip.plain(TextPrefix.of(part.text, lines: .max, bytes: .max).text, [i])
                guard !text.isEmpty else { return nil }
                return text
            }
            if lo == nil, clip.touches([0]), !parts.contains(where: { $0.label == "IN" }) {
                let command = e.input ?? e.text
                if !command.isEmpty { blocks.insert(command, at: 0) }
            }
            if lo?.path == [-1] || hi?.path == [-1], !header.isEmpty { blocks.insert(header, at: 0) }
            return blocks.isEmpty ? nil : blocks.joined(separator: "\n")
        case .file:
            guard row.open, clip.whole else { return nil }
            return e.changes.compactMap(diff).joined(separator: "\n\n")
        }
    }

    private static func answer(_ e: TranscriptStore.Entry, _ clip: Clip) -> String? {
        markdownText(e.done ? Substring(e.text) : MarkdownParser.settled(e.text), clip, settled: e.done)
    }

    static func markdownText(_ source: Substring, _ clip: Clip, settled: Bool = true) -> String {
        let clip = Clip(lo: clip.lo, hi: clip.hi)
        var blocks = MarkdownParser.parse(source, base: 0, zoom: Zoom.shared.scale)
        if clip.whole { return linkedTables(source, blocks).trimmingCharacters(in: .whitespacesAndNewlines) }
        if !settled, blocks.last?.isOpen == true { blocks.removeLast() }
        if let lo = clip.lo, let hi = clip.hi, lo.path == hi.path {
            return shown(blocks, lo.path[...]).map { Clip.slice($0, lo.offset, hi.offset) } ?? ""
        }
        let utf8 = source.utf8
        var out: [String] = []
        for (i, block) in blocks.enumerated() {
            guard clip.touches([i]) else { continue }
            if clip.covers([i]) {
                let from = utf8.index(utf8.startIndex, offsetBy: block.id)
                let to = i + 1 < blocks.count ? utf8.index(utf8.startIndex, offsetBy: blocks[i + 1].id) : utf8.endIndex
                let text = String(source[from..<to]).trimmingCharacters(in: .whitespacesAndNewlines)
                switch block.kind {
                case .code, .table: out.append(text)
                default: out.append(MarkdownLinks.unlinked(text))
                }
            } else if let part = clip.block(block, [i]) {
                out.append(part)
            }
        }
        return out.joined(separator: "\n\n")
    }

    private static func linkedTables(_ source: Substring, _ blocks: [MarkdownBlock]) -> String {
        guard blocks.contains(where: { if case .table = $0.kind { true } else { false } }) else { return MarkdownLinks.unlinked(String(source)) }
        let utf8 = source.utf8
        var out = "", from = utf8.startIndex
        for (i, block) in blocks.enumerated() {
            guard case .table = block.kind else { continue }
            let start = utf8.index(utf8.startIndex, offsetBy: block.id)
            let end = i + 1 < blocks.count ? utf8.index(utf8.startIndex, offsetBy: blocks[i + 1].id) : utf8.endIndex
            out += MarkdownLinks.unlinked(String(source[from..<start])) + source[start..<end]
            from = end
        }
        return out + MarkdownLinks.unlinked(String(source[from...]))
    }

    static func tableHTML(_ source: Substring, _ clip: Clip, settled: Bool = true) -> String? {
        guard let lo = clip.lo, let hi = clip.hi, lo.path != hi.path else { return nil }
        var blocks = MarkdownParser.parse(source, base: 0, zoom: Zoom.shared.scale)
        if !settled, blocks.last?.isOpen == true { blocks.removeLast() }
        let shown = blocks.indices.filter { clip.touches([$0]) && !(clip.block(blocks[$0], [$0]) ?? "").isEmpty }
        guard shown.count == 1, case .table(let table) = blocks[shown[0]].kind else { return nil }
        return clip.htmlTable(table, [shown[0]])
    }

    static func tableHTML(_ store: TranscriptStore, from start: TextPoint, to end: TextPoint) -> String? {
        guard start.entry == end.entry, let row = rows(store).first(where: { $0.entry.id == start.entry }), row.kind == .answer else { return nil }
        let e = row.entry
        return tableHTML(e.done ? Substring(e.text) : MarkdownParser.settled(e.text), Clip(lo: start, hi: end), settled: e.done)
    }

    static func shown(_ blocks: [MarkdownBlock], _ path: ArraySlice<Int>) -> String? {
        guard let i = path.first, blocks.indices.contains(i) else { return nil }
        let rest = path.dropFirst()
        switch blocks[i].kind {
        case .heading(_, let text), .paragraph(let text): return String(text.characters)
        case .code(_, let text): return text
        case .rule: return nil
        case .quote(let inner): return shown(inner, rest)
        case .list(let list):
            guard let n = rest.first, list.items.indices.contains(n) else { return nil }
            return shown(list.items[n].blocks, rest.dropFirst())
        case .table(let table):
            guard rest.count == 2, let r = rest.first, let c = rest.last, r >= 0, r <= table.rows.count, c >= 0 else { return nil }
            let cells = r == 0 ? table.header : table.rows[r - 1]
            return c < cells.count ? String(cells[c].characters) : ""
        }
    }

    static func messageText(_ text: String) -> String { TextPrefix.of(text, lines: .max, bytes: .max).text }

    nonisolated static func quote(_ text: String) -> String {
        text.split(separator: "\n", omittingEmptySubsequences: false).map { $0.isEmpty ? ">" : "> " + $0 }.joined(separator: "\n")
    }

    nonisolated static func fence(_ text: String, language: String) -> String {
        var longest = 0, run = 0
        for c in text {
            run = c == "`" ? run + 1 : 0
            longest = max(longest, run)
        }
        let ticks = String(repeating: "`", count: max(3, longest + 1))
        return ticks + language + "\n" + text + "\n" + ticks
    }

    private static func diff(_ change: FileChange) -> String? {
        guard !change.hunks.isEmpty else { return nil }
        var lines = ["--- a/\(change.path)", "+++ b/\(change.path)"]
        for hunk in change.hunks {
            let old = hunk.lines.filter { $0.kind != .add }.count
            let new = hunk.lines.filter { $0.kind != .remove }.count
            lines.append("@@ -\(hunk.oldStart),\(old) +\(hunk.newStart),\(new) @@")
            for line in hunk.lines {
                let mark = switch line.kind {
                case .context: " "
                case .add: "+"
                case .remove: "-"
                }
                lines.append(mark + line.text)
            }
        }
        return lines.joined(separator: "\n")
    }
}

struct Clip {
    let lo: TextPoint?
    let hi: TextPoint?
    var plainText = false

    var whole: Bool { lo == nil && hi == nil }

    func span(_ path: [Int]) -> (Int, Int)? {
        if let lo, path.lexicographicallyPrecedes(lo.path) { return nil }
        if let hi, hi.path.lexicographicallyPrecedes(path) { return nil }
        let a = lo?.path == path ? lo!.offset : 0
        let b = hi?.path == path ? hi!.offset : .max
        return a < b ? (a, b) : nil
    }

    func touches(_ prefix: [Int]) -> Bool {
        if let lo, prefix.lexicographicallyPrecedes(lo.path), !lo.path.starts(with: prefix) { return false }
        if let hi, hi.path.lexicographicallyPrecedes(prefix) { return false }
        return true
    }

    func covers(_ prefix: [Int]) -> Bool {
        if let lo {
            let before = lo.path.lexicographicallyPrecedes(prefix) && !lo.path.starts(with: prefix)
            if !before && !(lo.path == prefix && lo.offset == 0) { return false }
        }
        if let hi {
            let after = prefix.lexicographicallyPrecedes(hi.path) && !hi.path.starts(with: prefix)
            if !after { return false }
        }
        return true
    }

    func plain(_ text: String, _ path: [Int]) -> String {
        if whole { return text }
        guard let (a, b) = span(path) else { return "" }
        return Self.slice(text, a, b)
    }

    static func slice(_ s: String, _ lo: Int, _ hi: Int) -> String {
        let units = Array(s.utf16)
        let a = min(max(lo, 0), units.count), b = min(max(hi, a), units.count)
        return String(decoding: units[a..<b], as: UTF16.self)
    }

    func block(_ block: MarkdownBlock, _ path: [Int]) -> String? {
        switch block.kind {
        case .heading(let level, let text):
            return span(path).map { String(repeating: "#", count: level) + " " + inline(text, $0) }
        case .paragraph(let text):
            return span(path).map { inline(text, $0) }
        case .code(let language, let text):
            return span(path).map {
                $0.0 == 0 && $0.1 >= text.utf16.count ? SelectionCopy.fence(text, language: language) : Self.slice(text, $0.0, $0.1)
            }
        case .rule:
            return touches(path) ? "---" : nil
        case .quote(let inner):
            guard touches(path) else { return nil }
            let body = blocks(inner, path).joined(separator: "\n\n")
            return body.isEmpty ? nil : SelectionCopy.quote(body)
        case .list(let list):
            guard touches(path) else { return nil }
            var lines: [String] = []
            for (n, item) in list.items.enumerated() {
                let parts = item.blocks.enumerated().compactMap { j, inner in self.block(inner, path + [n, j]).map { (inner, $0) } }
                let body = parts.enumerated().map { k, part in
                    k == 0 ? part.1 : (part.0.kind.isList ? "\n" : "\n\n") + part.1
                }.joined()
                guard !body.isEmpty else { continue }
                var marker = list.ordered ? "\(list.start + n). " : "- "
                if let task = item.task { marker += task ? "[x] " : "[ ] " }
                let pad = String(repeating: " ", count: marker.count)
                let indented = body.split(separator: "\n", omittingEmptySubsequences: false).enumerated()
                    .map { $0 == 0 ? marker + $1 : ($1.isEmpty ? "" : pad + $1) }
                lines.append(indented.joined(separator: "\n"))
            }
            return lines.isEmpty ? nil : lines.joined(separator: "\n")
        case .table(let table):
            guard touches(path) else { return nil }
            return markdownTable(table, path)
        }
    }

    func markdownTable(_ table: MarkdownTable, _ path: [Int]) -> String {
        let width = max(table.header.count, table.rows.map(\.count).max() ?? 0)
        func cell(_ text: AttributedString, _ span: (Int, Int)) -> String {
            inline(text, span, links: true).replacingOccurrences(of: "|", with: "\\|")
        }
        func row(_ cells: [AttributedString], _ r: Int, all: Bool = false) -> String? {
            let texts = (0..<width).map { c -> String? in
                c < cells.count ? (all ? (0, .max) : span(path + [r, c])).map { cell(cells[c], $0) } : nil
            }
            guard texts.contains(where: { $0 != nil }) else { return nil }
            return "| " + texts.map { $0 ?? "" }.joined(separator: " | ") + " |"
        }
        var out = [row(table.header, 0) ?? row(table.header, 0, all: true) ?? "|"]
        out.append("|" + String(repeating: "---|", count: width))
        for (r, cells) in table.rows.enumerated() { if let line = row(cells, r + 1) { out.append(line) } }
        return out.joined(separator: "\n")
    }

    func htmlTable(_ table: MarkdownTable, _ path: [Int]) -> String {
        let width = max(table.header.count, table.rows.map(\.count).max() ?? 0)
        func row(_ cells: [AttributedString], _ r: Int, _ tag: String, all: Bool = false) -> String? {
            let texts = (0..<width).map { c -> String? in
                c < cells.count ? (all ? (0, .max) : span(path + [r, c])).map { html(cells[c], $0) } : nil
            }
            guard texts.contains(where: { $0 != nil }) else { return nil }
            return "<tr>" + texts.map { "<\(tag)>" + ($0 ?? "") + "</\(tag)>" }.joined() + "</tr>"
        }
        let head = row(table.header, 0, "th") ?? row(table.header, 0, "th", all: true) ?? ""
        let body = table.rows.enumerated().compactMap { row($1, $0 + 1, "td") }.joined()
        return "<meta charset=\"utf-8\"><table><thead>" + head + "</thead><tbody>" + body + "</tbody></table>"
    }

    private func blocks(_ blocks: [MarkdownBlock], _ prefix: [Int]) -> [String] {
        blocks.enumerated().compactMap { i, block in self.block(block, prefix + [i]) }
    }

    private func pieces(_ text: AttributedString, _ span: (Int, Int)) -> [(text: String, intent: InlinePresentationIntent, link: URL?)] {
        let (a, b) = span
        var out: [(text: String, intent: InlinePresentationIntent, link: URL?)] = []
        var start = 0
        for run in text.runs {
            let piece = String(text[run.range].characters)
            let end = start + piece.utf16.count
            defer { start = end }
            let lo = max(start, a), hi = min(end, b)
            guard lo < hi else { continue }
            out.append((Self.slice(piece, lo - start, hi - start), run.inlinePresentationIntent ?? [], run.link))
        }
        return out
    }

    func inline(_ text: AttributedString, _ span: (Int, Int), links: Bool = false) -> String {
        var out = ""
        var group = "", link: URL?
        func flush() {
            if let link {
                let url = link.absoluteString
                out += "[" + group + "](" + (url.contains(where: { " ()".contains($0) }) ? "<" + url + ">" : url) + ")"
            } else {
                out += group
            }
            group = ""
        }
        for (piece, intent, url) in pieces(text, span) {
            var part = piece
            if !plainText {
                if intent.contains(.code) { part = "`" + part + "`" }
                if intent.contains(.stronglyEmphasized) { part = "**" + part + "**" }
                if intent.contains(.emphasized) { part = "*" + part + "*" }
                if intent.contains(.strikethrough) { part = "~~" + part + "~~" }
            }
            let next = links && !plainText ? url : nil
            if next != link { flush(); link = next }
            group += part
        }
        flush()
        return out
    }

    func html(_ text: AttributedString, _ span: (Int, Int)) -> String {
        var out = ""
        var group = "", link: URL?
        func flush() {
            out += link.map { "<a href=\"" + Self.escaped($0.absoluteString) + "\">" + group + "</a>" } ?? group
            group = ""
        }
        for (piece, intent, url) in pieces(text, span) {
            var part = Self.escaped(piece)
            if intent.contains(.code) { part = "<code>" + part + "</code>" }
            if intent.contains(.stronglyEmphasized) { part = "<strong>" + part + "</strong>" }
            if intent.contains(.emphasized) { part = "<em>" + part + "</em>" }
            if intent.contains(.strikethrough) { part = "<del>" + part + "</del>" }
            if url != link { flush(); link = url }
            group += part
        }
        flush()
        return out
    }

    static func escaped(_ text: String) -> String {
        text.replacingOccurrences(of: "&", with: "&amp;").replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;").replacingOccurrences(of: "\"", with: "&quot;")
    }
}

private extension MarkdownBlock.Kind {
    var isList: Bool { if case .list = self { true } else { false } }
}

enum MarkdownLinks {
    nonisolated static func unlinked(_ text: String) -> String {
        guard text.contains("](") || text.contains("<") else { return text }
        let c = Array(text)
        var out = ""
        var i = 0
        while i < c.count {
            let ch = c[i]
            if ch == "\\", i + 1 < c.count {
                out.append(ch)
                out.append(c[i + 1])
                i += 2
            } else if ch == "`" {
                let end = codeSpanEnd(c, i)
                out += String(c[i..<end])
                i = end
            } else if ch == "[", i == 0 || c[i - 1] != "!", let (inner, end) = link(c, i) {
                out += unlinked(inner)
                i = end
            } else if ch == "<", let end = autolinkEnd(c, i) {
                out += String(c[(i + 1)..<(end - 1)])
                i = end
            } else {
                out.append(ch)
                i += 1
            }
        }
        return out
    }

    private static func codeSpanEnd(_ c: [Character], _ i: Int) -> Int {
        var n = 0
        while i + n < c.count, c[i + n] == "`" { n += 1 }
        var j = i + n
        while j < c.count {
            guard c[j] == "`" else { j += 1; continue }
            var m = 0
            while j + m < c.count, c[j + m] == "`" { m += 1 }
            if m == n { return j + m }
            j += m
        }
        return i + n
    }

    private static func link(_ c: [Character], _ i: Int) -> (String, Int)? {
        var depth = 0, j = i
        while j < c.count {
            switch c[j] {
            case "\\": j += 1
            case "[": depth += 1
            case "]": depth -= 1
            default: break
            }
            if depth == 0 { break }
            j += 1
        }
        guard j + 1 < c.count, c[j] == "]", c[j + 1] == "(" else { return nil }
        var k = j + 1, parens = 0
        while k < c.count {
            switch c[k] {
            case "\\": k += 1
            case "(": parens += 1
            case ")": parens -= 1
            case "\n" where k + 1 < c.count && c[k + 1] == "\n": return nil
            default: break
            }
            if parens == 0 { break }
            k += 1
        }
        guard k < c.count, c[k] == ")" else { return nil }
        return (String(c[(i + 1)..<j]), k + 1)
    }

    private static func autolinkEnd(_ c: [Character], _ i: Int) -> Int? {
        var j = i + 1
        while j < c.count, c[j] != ">" {
            if c[j] == " " || c[j] == "\n" || c[j] == "<" { return nil }
            j += 1
        }
        guard j < c.count, j > i + 1 else { return nil }
        let inner = c[(i + 1)..<j]
        return inner.contains(":") || inner.contains("@") ? j + 1 : nil
    }
}

extension TranscriptStore: SelectionSource {
    var agentName: String { provider?.name ?? providerName }

    var selectionBounds: (first: UUID, last: UUID)? {
        let rows = SelectionCopy.rows(self)
        guard let first = rows.first, let last = rows.last else { return nil }
        return (first.entry.id, last.entry.id)
    }

    func selectionMarkdown(from start: TextPoint, to end: TextPoint) -> String {
        SelectionCopy.text(self, from: start, to: end)
    }

    func selectionHTML(from start: TextPoint, to end: TextPoint) -> String? {
        SelectionCopy.tableHTML(self, from: start, to: end)
    }
}
