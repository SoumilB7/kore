import Foundation
import SwiftUI

package struct MarkdownBlock: Identifiable, Equatable, Sendable {
    package enum Kind: Equatable, Sendable {
        case heading(level: Int, text: AttributedString)
        case paragraph(AttributedString)
        case code(language: String, text: String)
        case list(MarkdownList)
        case quote([MarkdownBlock])
        case table(MarkdownTable)
        case rule
    }

    package let id: Int
    package let kind: Kind
    package let isOpen: Bool
}

package struct MarkdownList: Equatable, Sendable {
    package struct Item: Equatable, Sendable {
        package let task: Bool?
        package let blocks: [MarkdownBlock]
    }

    package let ordered: Bool
    package let start: Int
    package let items: [Item]
}

package struct MarkdownTable: Equatable, Sendable {
    package let header: [AttributedString]
    package let rows: [[AttributedString]]
}

@MainActor
final class MarkdownDocument {
    private(set) var blocks: [MarkdownBlock] = []
    private var source: Substring = ""
    private var scale: CGFloat = 0

    func update(_ text: Substring) {
        let zoom = Zoom.shared.scale
        defer {
            source = text
            scale = zoom
        }
        let old = source.utf8.count
        let extends = zoom == scale && text.utf8.count >= old && Self.startsWith(text, source)
        if extends && text.utf8.count == old { return }
        if extends, let last = blocks.last {
            let from = text.utf8.index(text.startIndex, offsetBy: last.id)
            blocks.removeLast()
            blocks += MarkdownParser.parse(text[from...], base: last.id, zoom: zoom)
        } else {
            blocks = MarkdownParser.parse(text, base: 0, zoom: zoom)
        }
    }

    func adopt(_ ready: MarkdownCache.Ready) {
        blocks = ready.blocks
        source = ready.text[...]
        scale = ready.zoom
    }

    private static func startsWith(_ text: Substring, _ prefix: Substring) -> Bool {
        let count = prefix.utf8.count
        if count == 0 { return true }
        let fast = text.utf8.withContiguousStorageIfAvailable { a in
            prefix.utf8.withContiguousStorageIfAvailable { b in memcmp(a.baseAddress!, b.baseAddress!, count) == 0 }
        }
        if let fast, let result = fast { return result }
        return text.utf8.starts(with: prefix.utf8)
    }
}

package enum MarkdownParser {
    struct Line {
        let text: Substring
        let offset: Int
    }

    static func settled(_ text: String) -> Substring {
        let utf8 = text.utf8
        var i = utf8.endIndex
        var newlineAfter = false
        while i > utf8.startIndex {
            i = utf8.index(before: i)
            let isNewline = utf8[i] == 0x0A
            if isNewline && newlineAfter {
                var end = i
                while end > utf8.startIndex {
                    let previous = utf8.index(before: end)
                    guard [0x20, 0x09, 0x0A, 0x0D].contains(utf8[previous]) else { break }
                    end = previous
                }
                return text[..<end]
            }
            newlineAfter = isNewline
        }
        return text[text.startIndex..<text.startIndex]
    }

    package static func parse(_ text: Substring, base: Int, zoom: CGFloat) -> [MarkdownBlock] {
        var lines: [Line] = []
        var offset = base
        for part in text.utf8.split(separator: 0x0A, omittingEmptySubsequences: false) {
            var line = text[part.startIndex..<part.endIndex]
            if line.utf8.last == 0x0D { line = line.dropLast() }
            lines.append(Line(text: line, offset: offset))
            offset += part.count + 1
        }
        return parse(lines[...], TextStyle.code(zoom: zoom))
    }

    private static func parse(_ lines: ArraySlice<Line>, _ code: Font) -> [MarkdownBlock] {
        var blocks: [MarkdownBlock] = []
        var i = lines.startIndex
        let end = lines.endIndex
        while i < end {
            let s = lines[i].text
            let id = lines[i].offset
            if isBlank(s) {
                i += 1
                continue
            }
            if let open = fence(s) {
                let indent = indentation(s)
                var body: [Substring] = []
                var closed = false
                i += 1
                while i < end {
                    let t = lines[i].text
                    i += 1
                    if closes(t, open) {
                        closed = true
                        break
                    }
                    body.append(dedent(t, indent))
                }
                blocks.append(MarkdownBlock(
                    id: id, kind: .code(language: String(open.info), text: body.joined(separator: "\n")), isOpen: !closed))
                continue
            }
            if let (level, text) = heading(s) {
                blocks.append(MarkdownBlock(id: id, kind: .heading(level: level, text: inline(text, code)), isOpen: false))
                i += 1
                continue
            }
            if isRule(s) {
                blocks.append(MarkdownBlock(id: id, kind: .rule, isOpen: false))
                i += 1
                continue
            }
            if isQuote(s) {
                var inner: [Substring] = []
                while i < end {
                    let t = lines[i].text
                    if isQuote(t) {
                        inner.append(unquote(t))
                    } else if !isBlank(t), let last = inner.last, !isBlank(last), !startsBlock(lines, i) {
                        inner.append(t)
                    } else {
                        break
                    }
                    i += 1
                }
                let children = parse(numbered(inner), code)
                blocks.append(MarkdownBlock(id: id, kind: .quote(children), isOpen: children.contains(where: \.isOpen)))
                continue
            }
            if isTableStart(lines, i) {
                let header = cells(s).map { inline($0, code) }
                var rows: [[AttributedString]] = []
                i += 2
                while i < end, !isBlank(lines[i].text), lines[i].text.contains("|") {
                    rows.append(cells(lines[i].text).map { inline($0, code) })
                    i += 1
                }
                blocks.append(MarkdownBlock(id: id, kind: .table(MarkdownTable(header: header, rows: rows)), isOpen: false))
                continue
            }
            if let marker = listMarker(s) {
                let (list, next) = parseList(lines, from: i, marker, code)
                let open = list.items.contains { $0.blocks.contains(where: \.isOpen) }
                blocks.append(MarkdownBlock(id: id, kind: .list(list), isOpen: open))
                i = next
                continue
            }
            var paragraph = ""
            var hardBreak = false
            while i < end {
                let t = lines[i].text
                if isBlank(t) || (!paragraph.isEmpty && startsBlock(lines, i)) { break }
                if !paragraph.isEmpty { paragraph += hardBreak ? "\n" : " " }
                hardBreak = t.hasSuffix("  ") || t.hasSuffix("\\")
                var line = trimLeading(t)
                while let last = line.last, last == " " || last == "\t" || last == "\\" { line = line.dropLast() }
                paragraph += line
                i += 1
            }
            blocks.append(MarkdownBlock(id: id, kind: .paragraph(inline(paragraph[...], code)), isOpen: false))
        }
        return blocks
    }

    private static func parseList(
        _ lines: ArraySlice<Line>, from start: Int, _ first: Marker, _ code: Font
    ) -> (MarkdownList, Int) {
        var items: [MarkdownList.Item] = []
        var i = start
        let end = lines.endIndex
        var marker = first
        while true {
            var body: [Substring] = [marker.content]
            i += 1
            while i < end {
                let t = lines[i].text
                if isBlank(t) {
                    var j = i + 1
                    while j < end, isBlank(lines[j].text) { j += 1 }
                    guard j < end, indentation(lines[j].text) >= marker.contentIndent else { break }
                    while i < j {
                        body.append("")
                        i += 1
                    }
                    continue
                }
                if indentation(t) >= marker.contentIndent {
                    body.append(dedent(t, marker.contentIndent))
                } else if listMarker(t) != nil || startsBlock(lines, i) {
                    break
                } else if let last = body.last, !isBlank(last) {
                    body.append(trimLeading(t))
                } else {
                    break
                }
                i += 1
            }
            var task: Bool?
            for (prefix, checked) in [("[ ]", false), ("[x]", true), ("[X]", true)] where body[0].hasPrefix(prefix) {
                let rest = body[0].dropFirst(3)
                guard rest.isEmpty || rest.first == " " else { continue }
                task = checked
                body[0] = trimLeading(rest)
            }
            items.append(MarkdownList.Item(task: task, blocks: parse(numbered(body), code)))

            var j = i
            while j < end, isBlank(lines[j].text) { j += 1 }
            guard j < end, !isRule(lines[j].text), let next = listMarker(lines[j].text), next.ordered == first.ordered
            else { break }
            i = j
            marker = next
        }
        return (MarkdownList(ordered: first.ordered, start: first.number, items: items), i)
    }

    private static func inline(_ text: Substring, _ code: Font) -> AttributedString {
        let markup: Set<UInt8> = [0x2A, 0x5F, 0x60, 0x5B, 0x7E, 0x5C, 0x3C, 0x26, 0x21]
        if !text.utf8.contains(where: markup.contains) {
            var plain = AttributedString(text)
            if text.contains("://") { autolink(&plain) }
            return plain
        }
        let options = AttributedString.MarkdownParsingOptions(
            allowsExtendedAttributes: false, interpretedSyntax: .inlineOnlyPreservingWhitespace,
            failurePolicy: .returnPartiallyParsedIfPossible)
        var string = (try? AttributedString(markdown: String(text), options: options)) ?? AttributedString(text)
        var spans: [Range<AttributedString.Index>] = []
        var links: [Range<AttributedString.Index>] = []
        for run in string.runs {
            if run.inlinePresentationIntent?.contains(.code) == true { spans.append(run.range) }
            if run.link != nil { links.append(run.range) }
        }
        links.removeAll { range in
            let shown = String(string[range].characters)
            guard text.contains("[" + shown + "](") == false, text.contains("<" + shown + ">") == false,
                  shown.contains("://") || shown.hasPrefix("www.") else { return false }
            string[range].link = nil
            return true
        }
        for range in spans {
            string[range].font = code
            string[range].backgroundColor = Theme.inlineCode
        }
        for range in links {
            string[range].foregroundColor = Theme.link
            string[range].underlineStyle = .single
        }
        if text.contains("://") { autolink(&string) }
        return string
    }

    static func autolink(_ string: inout AttributedString) {
        var found: [(Range<AttributedString.Index>, URL)] = []
        for run in string.runs where run.link == nil && run.inlinePresentationIntent?.contains(.code) != true {
            let chars = Array(string[run.range].characters)
            var i = 0
            while i < chars.count {
                guard chars[i] == "h", let scheme = Self.scheme(chars, at: i),
                      i == 0 || !(chars[i - 1].isLetter || chars[i - 1].isNumber) else { i += 1; continue }
                var end = i + scheme
                while end < chars.count, !chars[end].isWhitespace, chars[end] != "<" { end += 1 }
                end = Self.trimmed(chars, from: i, to: end)
                if end > i + scheme, let url = URL(string: String(chars[i..<end])), url.host() != nil {
                    let lower = string.characters.index(run.range.lowerBound, offsetBy: i)
                    let upper = string.characters.index(run.range.lowerBound, offsetBy: end)
                    found.append((lower..<upper, url))
                }
                i = max(end, i + 1)
            }
        }
        for (range, url) in found {
            string[range].link = url
            string[range].foregroundColor = Theme.link
            string[range].underlineStyle = .single
        }
    }

    private static func scheme(_ chars: [Character], at i: Int) -> Int? {
        for prefix in ["https://", "http://"] where chars.count - i >= prefix.count {
            if zip(chars[i...], prefix).allSatisfy({ $0.lowercased() == String($1) }) { return prefix.count }
        }
        return nil
    }

    private static func trimmed(_ chars: [Character], from start: Int, to end: Int) -> Int {
        var end = end
        while end > start {
            let last = chars[end - 1]
            if "?!.,:*_~'\";".contains(last) {
                end -= 1
            } else if last == ")" {
                let opens = chars[start..<end].filter { $0 == "(" }.count
                let closes = chars[start..<end].filter { $0 == ")" }.count
                if closes > opens { end -= 1 } else { break }
            } else {
                break
            }
        }
        return end
    }

    struct Fence {
        let marker: Character
        let count: Int
        let info: Substring
    }

    struct Marker {
        let ordered: Bool
        let number: Int
        let contentIndent: Int
        let content: Substring
    }

    private static func numbered(_ texts: [Substring]) -> ArraySlice<Line> {
        texts.enumerated().map { Line(text: $1, offset: $0) }[...]
    }

    private static func isBlank(_ s: Substring) -> Bool {
        s.utf8.allSatisfy { $0 == 0x20 || $0 == 0x09 }
    }

    private static func indentation(_ s: Substring) -> Int {
        var columns = 0
        for byte in s.utf8 {
            if byte == 0x20 { columns += 1 } else if byte == 0x09 { columns += 4 - columns % 4 } else { break }
        }
        return columns
    }

    private static func dedent(_ s: Substring, _ columns: Int) -> Substring {
        var removed = 0
        var i = s.startIndex
        while i < s.endIndex, removed < columns {
            switch s[i] {
            case " ": removed += 1
            case "\t": removed += 4 - removed % 4
            default: return s[i...]
            }
            i = s.index(after: i)
        }
        return s[i...]
    }

    private static func trimLeading(_ s: Substring) -> Substring {
        s.drop { $0 == " " || $0 == "\t" }
    }

    private static func fence(_ s: Substring) -> Fence? {
        guard indentation(s) <= 3 else { return nil }
        let t = trimLeading(s)
        guard let c = t.first, c == "`" || c == "~" else { return nil }
        let count = t.prefix { $0 == c }.count
        guard count >= 3 else { return nil }
        let info = trimLeading(t.dropFirst(count)).prefix { $0 != " " }
        if c == "`" && t.dropFirst(count).contains("`") { return nil }
        return Fence(marker: c, count: count, info: info)
    }

    private static func closes(_ s: Substring, _ open: Fence) -> Bool {
        guard indentation(s) <= 3 else { return false }
        let t = trimLeading(s)
        let count = t.prefix { $0 == open.marker }.count
        return count >= open.count && isBlank(t.dropFirst(count))
    }

    private static func heading(_ s: Substring) -> (Int, Substring)? {
        guard indentation(s) <= 3 else { return nil }
        let t = trimLeading(s)
        let level = t.prefix { $0 == "#" }.count
        guard (1...6).contains(level) else { return nil }
        let rest = t.dropFirst(level)
        guard rest.isEmpty || rest.first == " " || rest.first == "\t" else { return nil }
        var text = trimLeading(rest)
        while let last = text.last, last == " " || last == "\t" { text = text.dropLast() }
        let closing = text.reversed().prefix { $0 == "#" }.count
        if closing > 0 {
            let before = text.dropLast(closing)
            if before.isEmpty || before.last == " " { text = before }
        }
        while let last = text.last, last == " " { text = text.dropLast() }
        return (level, text)
    }

    private static func isRule(_ s: Substring) -> Bool {
        guard indentation(s) <= 3 else { return false }
        var marker: UInt8?
        var count = 0
        for byte in s.utf8 where byte != 0x20 && byte != 0x09 {
            guard byte == 0x2D || byte == 0x2A || byte == 0x5F, marker == nil || marker == byte else { return false }
            marker = byte
            count += 1
        }
        return count >= 3
    }

    private static func isQuote(_ s: Substring) -> Bool {
        indentation(s) <= 3 && trimLeading(s).first == ">"
    }

    private static func unquote(_ s: Substring) -> Substring {
        let t = trimLeading(s).dropFirst()
        return t.first == " " ? t.dropFirst() : t
    }

    private static func listMarker(_ s: Substring) -> Marker? {
        let indent = indentation(s)
        guard indent <= 3 else { return nil }
        let t = trimLeading(s)
        var ordered = false
        var number = 1
        var width = 0
        if let c = t.first, c == "-" || c == "*" || c == "+" {
            width = 1
        } else {
            let digits = t.prefix { $0.isASCII && $0.isNumber }
            guard (1...9).contains(digits.count), let delimiter = t.dropFirst(digits.count).first,
                delimiter == "." || delimiter == ")"
            else { return nil }
            ordered = true
            number = Int(digits) ?? 1
            width = digits.count + 1
        }
        let rest = t.dropFirst(width)
        if isBlank(rest) {
            return Marker(ordered: ordered, number: number, contentIndent: indent + width + 1, content: "")
        }
        guard rest.first == " " || rest.first == "\t" else { return nil }
        let spaces = indentation(rest)
        let pad = spaces > 4 ? 1 : spaces
        return Marker(ordered: ordered, number: number, contentIndent: indent + width + pad, content: dedent(rest, pad))
    }

    private static func startsBlock(_ lines: ArraySlice<Line>, _ i: Int) -> Bool {
        let s = lines[i].text
        if fence(s) != nil || heading(s) != nil || isRule(s) || isQuote(s) || isTableStart(lines, i) { return true }
        guard let marker = listMarker(s), !marker.content.isEmpty else { return false }
        guard marker.ordered, marker.number != 1 else { return true }
        return leadsList(lines, i) || countsOn(lines, i, from: marker)
    }

    private static func leadsList(_ lines: ArraySlice<Line>, _ i: Int) -> Bool {
        guard i - 1 >= lines.startIndex else { return false }
        let above = lines[i - 1].text.trimmingCharacters(in: .whitespaces)
        if above.hasSuffix(":") { return true }
        for mark in ["**", "__"] where above.hasPrefix(mark) && above.hasSuffix(mark) && above.count > mark.count * 2 {
            if !above.dropFirst(mark.count).dropLast(mark.count).contains(mark) { return true }
        }
        return false
    }

    private static func countsOn(_ lines: ArraySlice<Line>, _ i: Int, from marker: Marker) -> Bool {
        guard i + 1 < lines.endIndex, let next = listMarker(lines[i + 1].text), next.ordered, !next.content.isEmpty,
            next.number == marker.number + 1
        else { return false }
        return delimiter(lines[i].text) == delimiter(lines[i + 1].text)
    }

    private static func delimiter(_ s: Substring) -> Character? {
        trimLeading(s).drop { $0.isASCII && $0.isNumber }.first
    }

    private static func isTableStart(_ lines: ArraySlice<Line>, _ i: Int) -> Bool {
        guard i + 1 < lines.endIndex, lines[i].text.contains("|") else { return false }
        let delimiter = lines[i + 1].text
        guard delimiter.contains("-") else { return false }
        let columns = cells(delimiter)
        guard !columns.isEmpty, columns.count == cells(lines[i].text).count else { return false }
        return columns.allSatisfy { cell in
            !cell.isEmpty && cell.contains("-") && cell.allSatisfy { $0 == "-" || $0 == ":" }
        }
    }

    private static func cells(_ s: Substring) -> [Substring] {
        var t = trimLeading(s)
        while let last = t.last, last == " " || last == "\t" { t = t.dropLast() }
        if t.first == "|" { t = t.dropFirst() }
        if t.last == "|" && !t.hasSuffix("\\|") { t = t.dropLast() }
        var result: [Substring] = []
        var start = t.startIndex
        var i = t.startIndex
        var escaped = false
        while i < t.endIndex {
            let c = t[i]
            if c == "|" && !escaped {
                result.append(t[start..<i])
                start = t.index(after: i)
            }
            escaped = c == "\\" && !escaped
            i = t.index(after: i)
        }
        result.append(t[start...])
        return result.map { cell in
            var cell = trimLeading(cell)
            while let last = cell.last, last == " " || last == "\t" { cell = cell.dropLast() }
            return cell
        }
    }
}

@MainActor
final class MarkdownCache {
    static let shared = MarkdownCache()

    private var documents: [String: MarkdownDocument] = [:]
    private var inline: [String: AttributedString] = [:]
    private let ready = ReadyBox()
    private var preparing: Set<String> = []
    private var order: [String] = []
    private var inlineOrder: [String] = []
    private let limit = 400

    func document(_ key: String) -> MarkdownDocument {
        if let document = documents[key] {
            touch(key, in: &order)
            return document
        }
        let document = MarkdownDocument()
        if let parsed = ready.take(key) {
            preparing.remove(key)
            document.adopt(parsed)
        }
        documents[key] = document
        order.append(key)
        if order.count > limit { documents[order.removeFirst()] = nil }
        return document
    }

    struct Ready: Sendable {
        let text: String
        let zoom: CGFloat
        let blocks: [MarkdownBlock]
    }

    func prepare(_ replies: [(key: String, text: String)]) {
        let todo = replies.filter { documents[$0.key] == nil && !preparing.contains($0.key) }
        guard !todo.isEmpty else { return }
        preparing.formUnion(todo.map(\.key))
        let zoom = Zoom.shared.scale
        let ready = ready
        Task.detached(priority: .userInitiated) {
            await withTaskGroup(of: Void.self) { group in
                for reply in todo {
                    group.addTask {
                        let blocks = MarkdownParser.parse(reply.text[...], base: 0, zoom: zoom)
                        ready.put(reply.key, Ready(text: reply.text, zoom: zoom, blocks: blocks))
                    }
                }
            }
            await MarkdownCache.shared.adoptReady()
        }
    }

    func isPreparing(_ key: String) -> Bool { preparing.contains(key) }

    private func adoptReady() {
        for (key, parsed) in ready.takeAll() {
            preparing.remove(key)
            if documents[key] == nil { document(key).adopt(parsed) }
        }
    }

    func inlineText(_ text: String) -> AttributedString {
        if let parsed = inline[text] {
            touch(text, in: &inlineOrder)
            return parsed
        }
        let options = AttributedString.MarkdownParsingOptions(interpretedSyntax: .inlineOnlyPreservingWhitespace)
        let parsed = (try? AttributedString(markdown: text, options: options)) ?? AttributedString(text)
        inline[text] = parsed
        inlineOrder.append(text)
        if inlineOrder.count > limit { inline[inlineOrder.removeFirst()] = nil }
        return parsed
    }

    private func touch(_ key: String, in order: inout [String]) {
        guard order.suffix(16).contains(key) == false, let index = order.lastIndex(of: key) else { return }
        order.remove(at: index)
        order.append(key)
    }
}

private final class ReadyBox: @unchecked Sendable {
    private let lock = NSLock()
    private var parsed: [String: MarkdownCache.Ready] = [:]

    func put(_ key: String, _ ready: MarkdownCache.Ready) {
        lock.withLock { parsed[key] = ready }
    }

    func take(_ key: String) -> MarkdownCache.Ready? {
        lock.withLock { parsed.removeValue(forKey: key) }
    }

    func takeAll() -> [String: MarkdownCache.Ready] {
        lock.withLock {
            defer { parsed = [:] }
            return parsed
        }
    }
}
