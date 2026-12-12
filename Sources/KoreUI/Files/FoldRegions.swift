import Foundation

struct FoldRegions: Sendable {
    private(set) var ends: [Int: Int] = [:]

    func end(of line: Int) -> Int? { ends[line] }

    func containing(_ line: Int) -> [(start: Int, end: Int)] {
        ends.filter { $0.key <= line && line <= $0.value }.map { ($0.key, $0.value) }.sorted { $0.start > $1.start }
    }

    static func compute(_ string: NSString, lines: LineIndex, tabWidth: Int) -> FoldRegions {
        var result = FoldRegions()
        var open: [(line: Int, indent: Int)] = []
        var lastText = -1
        var buffer = [unichar](repeating: 0, count: 256)
        for line in 0..<lines.count {
            let range = lines.range(of: line, in: string)
            guard let indent = indent(of: range, in: string, tabWidth: tabWidth, buffer: &buffer) else { continue }
            while let top = open.last, top.indent >= indent {
                open.removeLast()
                if lastText > top.line { result.ends[top.line] = lastText }
            }
            open.append((line, indent))
            lastText = line
        }
        for top in open where lastText > top.line { result.ends[top.line] = lastText }
        return result
    }

    private static func indent(of range: NSRange, in string: NSString, tabWidth: Int, buffer: inout [unichar]) -> Int? {
        var column = 0
        var offset = 0
        while offset < range.length {
            let length = min(buffer.count, range.length - offset)
            string.getCharacters(&buffer, range: NSRange(location: range.location + offset, length: length))
            for i in 0..<length {
                switch buffer[i] {
                case 0x20: column += 1
                case 0x09: column += tabWidth - column % tabWidth
                default: return column
                }
            }
            offset += length
        }
        return nil
    }
}
