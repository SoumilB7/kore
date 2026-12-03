#if canImport(Darwin)  // Kore's notebooks run on the Mac; kore-host (Linux) has none
import Foundation

/// JSON as an .ipynb holds it, kept exactly enough to write the file back byte for byte as
/// Jupyter's nbformat does (`json.dumps(nb, indent=1, sort_keys=True, ensure_ascii=False)` and a
/// newline): numbers keep their literal text, so `1e-05` and `0.30000000000000004` come back as read.
package enum NotebookJSON: Hashable, Sendable {
    case null
    case bool(Bool)
    /// The number's literal, as written (JSON grammar).
    case number(String)
    case string(String)
    case array([NotebookJSON])
    case object([String: NotebookJSON])

    package subscript(key: String) -> NotebookJSON? {
        if case .object(let o) = self { o[key] } else { nil }
    }
    package var string: String? { if case .string(let s) = self { s } else { nil } }
    package var array: [NotebookJSON]? { if case .array(let a) = self { a } else { nil } }
    package var object: [String: NotebookJSON]? { if case .object(let o) = self { o } else { nil } }
    package var bool: Bool? { if case .bool(let b) = self { b } else { nil } }
    package var int: Int? { if case .number(let n) = self { Int(n) ?? Double(n).flatMap { $0.rounded() == $0 ? Int($0) : nil } } else { nil } }
    package static func int(_ n: Int) -> NotebookJSON { .number(String(n)) }

    /// nbformat's multiline string: a string, or a list of lines joined.
    package var text: String? {
        switch self {
        case .string(let s): s
        case .array(let a): a.compactMap(\.string).joined()
        default: nil
        }
    }

    /// A string as nbformat writes multiline values: Python's `str.splitlines(True)`.
    package static func lines(_ s: String) -> NotebookJSON {
        .array(splitLines(s).map { .string($0) })
    }

    /// Python's `str.splitlines(keepends=True)`: \n, \r, \r\n, \v, \f, \x1c–\x1e, \x85, \u{2028}, \u{2029}.
    package static func splitLines(_ s: String) -> [String] {
        var out: [String] = []
        var current = String.UnicodeScalarView()
        var scalars = s.unicodeScalars.makeIterator()
        var pending: Unicode.Scalar? = scalars.next()
        while let c = pending {
            pending = scalars.next()
            current.append(c)
            switch c.value {
            case 0x0D:
                if pending?.value == 0x0A { current.append(pending!); pending = scalars.next() }
                out.append(String(current)); current = .init()
            case 0x0A, 0x0B, 0x0C, 0x1C, 0x1D, 0x1E, 0x85, 0x2028, 0x2029:
                out.append(String(current)); current = .init()
            default: break
            }
        }
        if !current.isEmpty { out.append(String(current)) }
        return out
    }
}

// MARK: Reading

extension NotebookJSON {
    package struct ParseError: Error, CustomStringConvertible {
        package let offset: Int
        package let reason: String
        package var description: String { "not JSON at byte \(offset): \(reason)" }
    }

    package static func parse(_ data: Data) throws -> NotebookJSON {
        var p = Parser(bytes: [UInt8](data))
        p.skipSpace()
        let v = try p.value(depth: 0)
        p.skipSpace()
        guard p.i == p.bytes.count else { throw ParseError(offset: p.i, reason: "trailing characters") }
        return v
    }

    private struct Parser {
        let bytes: [UInt8]
        var i = 0

        mutating func skipSpace() {
            while i < bytes.count, [0x20, 0x09, 0x0A, 0x0D].contains(bytes[i]) { i += 1 }
        }
        func fail(_ reason: String) -> ParseError { ParseError(offset: i, reason: reason) }

        mutating func value(depth: Int) throws -> NotebookJSON {
            guard depth < 512 else { throw fail("nested too deep") }
            guard i < bytes.count else { throw fail("unexpected end") }
            switch bytes[i] {
            case UInt8(ascii: "{"):
                i += 1; skipSpace()
                var o: [String: NotebookJSON] = [:]
                if i < bytes.count, bytes[i] == UInt8(ascii: "}") { i += 1; return .object(o) }
                while true {
                    skipSpace()
                    guard i < bytes.count, bytes[i] == UInt8(ascii: "\"") else { throw fail("expected a key") }
                    let k = try string()
                    skipSpace()
                    guard i < bytes.count, bytes[i] == UInt8(ascii: ":") else { throw fail("expected :") }
                    i += 1; skipSpace()
                    o[k] = try value(depth: depth + 1)
                    skipSpace()
                    guard i < bytes.count else { throw fail("unexpected end") }
                    if bytes[i] == UInt8(ascii: ",") { i += 1; continue }
                    if bytes[i] == UInt8(ascii: "}") { i += 1; return .object(o) }
                    throw fail("expected , or }")
                }
            case UInt8(ascii: "["):
                i += 1; skipSpace()
                var a: [NotebookJSON] = []
                if i < bytes.count, bytes[i] == UInt8(ascii: "]") { i += 1; return .array(a) }
                while true {
                    skipSpace()
                    a.append(try value(depth: depth + 1))
                    skipSpace()
                    guard i < bytes.count else { throw fail("unexpected end") }
                    if bytes[i] == UInt8(ascii: ",") { i += 1; continue }
                    if bytes[i] == UInt8(ascii: "]") { i += 1; return .array(a) }
                    throw fail("expected , or ]")
                }
            case UInt8(ascii: "\""): return .string(try string())
            case UInt8(ascii: "t"): try word("true"); return .bool(true)
            case UInt8(ascii: "f"): try word("false"); return .bool(false)
            case UInt8(ascii: "n"): try word("null"); return .null
            default: return .number(try number())
            }
        }

        mutating func word(_ w: String) throws {
            let u = Array(w.utf8)
            guard i + u.count <= bytes.count, Array(bytes[i..<i + u.count]) == u else { throw fail("expected \(w)") }
            i += u.count
        }

        mutating func number() throws -> String {
            let start = i
            if i < bytes.count, bytes[i] == UInt8(ascii: "-") { i += 1 }
            func digits() -> Int { let s = i; while i < bytes.count, (0x30...0x39).contains(bytes[i]) { i += 1 }; return i - s }
            guard digits() > 0 else { throw fail("expected a value") }
            if i < bytes.count, bytes[i] == UInt8(ascii: ".") { i += 1; guard digits() > 0 else { throw fail("bad number") } }
            if i < bytes.count, bytes[i] | 0x20 == UInt8(ascii: "e") {
                i += 1
                if i < bytes.count, bytes[i] == UInt8(ascii: "+") || bytes[i] == UInt8(ascii: "-") { i += 1 }
                guard digits() > 0 else { throw fail("bad exponent") }
            }
            return String(decoding: bytes[start..<i], as: UTF8.self)
        }

        mutating func string() throws -> String {
            i += 1  // the opening quote
            var out = [UInt8]()
            while true {
                guard i < bytes.count else { throw fail("unterminated string") }
                let c = bytes[i]
                if c == UInt8(ascii: "\"") { i += 1; break }
                if c != UInt8(ascii: "\\") { out.append(c); i += 1; continue }
                i += 1
                guard i < bytes.count else { throw fail("unterminated escape") }
                let e = bytes[i]; i += 1
                switch e {
                case UInt8(ascii: "\""): out.append(0x22)
                case UInt8(ascii: "\\"): out.append(0x5C)
                case UInt8(ascii: "/"): out.append(0x2F)
                case UInt8(ascii: "b"): out.append(0x08)
                case UInt8(ascii: "f"): out.append(0x0C)
                case UInt8(ascii: "n"): out.append(0x0A)
                case UInt8(ascii: "r"): out.append(0x0D)
                case UInt8(ascii: "t"): out.append(0x09)
                case UInt8(ascii: "u"):
                    var code = try hex4()
                    if (0xD800...0xDBFF).contains(code), i + 1 < bytes.count, bytes[i] == UInt8(ascii: "\\"), bytes[i + 1] == UInt8(ascii: "u") {
                        let save = i
                        i += 2
                        let low = try hex4()
                        if (0xDC00...0xDFFF).contains(low) { code = 0x10000 + ((code - 0xD800) << 10) + (low - 0xDC00) } else { i = save }
                    }
                    let scalar = Unicode.Scalar(code) ?? "\u{FFFD}"
                    out.append(contentsOf: Array(String(Character(scalar)).utf8))
                default: throw fail("bad escape")
                }
            }
            return String(decoding: out, as: UTF8.self)
        }

        mutating func hex4() throws -> UInt32 {
            guard i + 4 <= bytes.count, let v = UInt32(String(decoding: bytes[i..<i + 4], as: UTF8.self), radix: 16) else { throw fail("bad \\u escape") }
            i += 4
            return v
        }
    }
}

// MARK: Writing

extension NotebookJSON {
    /// Python's `json.dumps(self, indent=1, sort_keys=True, ensure_ascii=False)`.
    package func pythonJSON() -> String {
        var out = ""
        write(into: &out, level: 0)
        return out
    }

    private func write(into out: inout String, level: Int) {
        switch self {
        case .null: out += "null"
        case .bool(let b): out += b ? "true" : "false"
        case .number(let n): out += n
        case .string(let s): Self.quote(s, into: &out)
        case .array(let a):
            if a.isEmpty { out += "[]"; return }
            out += "[\n"
            for (k, v) in a.enumerated() {
                out += String(repeating: " ", count: level + 1)
                v.write(into: &out, level: level + 1)
                out += k == a.count - 1 ? "\n" : ",\n"
            }
            out += String(repeating: " ", count: level) + "]"
        case .object(let o):
            if o.isEmpty { out += "{}"; return }
            out += "{\n"
            // Python sorts str keys by code point.
            let keys = o.keys.sorted { $0.unicodeScalars.lexicographicallyPrecedes($1.unicodeScalars) }
            for (k, key) in keys.enumerated() {
                out += String(repeating: " ", count: level + 1)
                Self.quote(key, into: &out)
                out += ": "
                o[key]!.write(into: &out, level: level + 1)
                out += k == keys.count - 1 ? "\n" : ",\n"
            }
            out += String(repeating: " ", count: level) + "}"
        }
    }

    /// Python's encoder with ensure_ascii off: quote, backslash and C0 controls escaped, the rest as is.
    private static func quote(_ s: String, into out: inout String) {
        out += "\""
        for c in s.unicodeScalars {
            switch c.value {
            case 0x22: out += "\\\""
            case 0x5C: out += "\\\\"
            case 0x0A: out += "\\n"
            case 0x0D: out += "\\r"
            case 0x09: out += "\\t"
            case 0x08: out += "\\b"
            case 0x0C: out += "\\f"
            case 0..<0x20: out += String(format: "\\u%04x", c.value)
            default: out.unicodeScalars.append(c)
            }
        }
        out += "\""
    }
}
#endif
