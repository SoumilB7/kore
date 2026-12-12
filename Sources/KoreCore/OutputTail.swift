import Foundation

public struct OutputTail: Sendable, Equatable {
    public var lines: [String]
    public var modified: Date?
    public var truncated: Bool

    public init(lines: [String], modified: Date? = nil, truncated: Bool = false) {
        self.lines = lines
        self.modified = modified
        self.truncated = truncated
    }

    public static func tail(_ text: String, bytes: Int) -> String {
        let utf8 = text.utf8
        guard bytes > 0 else { return "" }
        guard utf8.count > bytes else { return text }
        var start = utf8.index(utf8.endIndex, offsetBy: -bytes)
        while start < utf8.endIndex, utf8[start] & 0xC0 == 0x80 { start = utf8.index(after: start) }
        return String(decoding: utf8[start...], as: UTF8.self)
    }

    public static func read(_ file: URL, lines count: Int, maxBytes: UInt64 = 256 * 1024) -> OutputTail? {
        guard let handle = try? FileHandle(forReadingFrom: file) else { return nil }
        defer { try? handle.close() }
        guard let size = try? handle.seekToEnd() else { return nil }
        let attributes = try? FileManager.default.attributesOfItem(atPath: file.path)
        let modified = attributes?[.modificationDate] as? Date
        guard count > 0, maxBytes > 0, size > 0 else {
            return OutputTail(lines: [], modified: modified, truncated: size > 0)
        }

        let length = min(size, maxBytes, UInt64(Int.max))
        let offset = size - length
        do { try handle.seek(toOffset: offset) } catch { return nil }
        guard let data = try? handle.read(upToCount: Int(length)) else { return nil }
        var start = data.startIndex
        if offset > 0 {
            while start < data.endIndex, data[start] & 0xC0 == 0x80 { start += 1 }
        }
        var end = data.endIndex
        if end > start, data[end - 1] == 0x0A { end -= 1 }
        var lines: [String] = []
        var truncated = offset > 0
        while end > start {
            let newline = data[start..<end].lastIndex(of: 0x0A)
            let from = newline.map { $0 + 1 } ?? start
            if from < end { lines.append(Self.text(data[from..<end])) }
            if lines.count == count {
                truncated = truncated || from > start
                break
            }
            guard let newline else { break }
            end = newline
        }
        return OutputTail(lines: lines.reversed(), modified: modified, truncated: truncated)
    }

    public static func lines(of text: String, count: Int) -> [String] {
        guard count > 0 else { return [] }
        var lines = text.split(omittingEmptySubsequences: false) { $0 == "\n" || $0 == "\r\n" }.map(String.init)
        if lines.last?.isEmpty == true { lines.removeLast() }
        return Array(lines.suffix(count))
    }

    private static func text(_ data: Data) -> String {
        var text = String(decoding: data, as: UTF8.self)
        if text.hasSuffix("\r") { text.removeLast() }
        return text
    }
}
