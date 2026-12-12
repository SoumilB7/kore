import Foundation

public struct FileChange: Sendable, Hashable, Identifiable, Codable {
    public enum Kind: Sendable, Hashable, Codable {
        case add, update, delete
        case move(from: String)
    }

    public struct Line: Sendable, Hashable, Codable {
        public enum Kind: Sendable, Hashable, Codable { case context, add, remove }
        public let kind: Kind
        public let text: String
        public let old: Int?
        public let new: Int?
    }

    public struct Hunk: Sendable, Hashable, Codable {
        public let oldStart: Int
        public let newStart: Int
        public let lines: [Line]
    }

    public let path: String
    public let kind: Kind
    public let hunks: [Hunk]
    public let added: Int
    public let removed: Int
    public let isBinary: Bool
    public let isTruncated: Bool

    public var id: String { path }

    public static let lineLimit = 4000

    public init(path: String, kind: Kind, hunks: [Hunk], isBinary: Bool = false) {
        self.init(path: path, kind: kind, hunks: hunks, added: nil, removed: nil, isBinary: isBinary)
    }

    init(path: String, kind: Kind, hunks: [Hunk], added: Int?, removed: Int?, isBinary: Bool = false,
         isTruncated: Bool = false) {
        self.path = path
        self.kind = kind
        self.hunks = hunks
        let lines = hunks.flatMap(\.lines)
        self.added = added ?? lines.count { $0.kind == .add }
        self.removed = removed ?? lines.count { $0.kind == .remove }
        self.isBinary = isBinary
        self.isTruncated = isTruncated
    }

    public func at(_ place: (String) -> String) -> FileChange {
        let kind: Kind = if case .move(let from) = self.kind { .move(from: place(from)) } else { self.kind }
        return FileChange(
            path: place(path), kind: kind, hunks: hunks, added: added, removed: removed, isBinary: isBinary, isTruncated: isTruncated)
    }

    public func merged(with later: FileChange) -> FileChange {
        let kind: Kind =
            switch (self.kind, later.kind) {
            case (.add, .delete): .delete
            case (.add, _): .add
            default: later.kind
            }
        return FileChange(
            path: path, kind: kind, hunks: hunks + later.hunks, added: added + later.added,
            removed: removed + later.removed, isBinary: isBinary || later.isBinary,
            isTruncated: isTruncated || later.isTruncated)
    }

    public static func mergedByPath(_ changes: [FileChange]) -> [FileChange] {
        var order: [String] = []
        var byPath: [String: FileChange] = [:]
        for change in changes {
            if let earlier = byPath[change.path] {
                byPath[change.path] = earlier.merged(with: change)
            } else {
                order.append(change.path)
                byPath[change.path] = change
            }
        }
        return order.compactMap { byPath[$0] }
    }
}

extension FileChange {
    public init?(claudeToolResult r: JSONValue) {
        guard let path = r["filePath"]?.string, let patch = r["structuredPatch"]?.array else { return nil }
        if r["type"]?.string == "create" {
            let content = r["content"]?.string ?? ""
            self.init(path: path, kind: .add, hunks: Self.wholeFile(content, as: .add))
            return
        }
        var budget = Self.lineLimit
        var added = 0, removed = 0
        let hunks = patch.compactMap { h -> Hunk? in
            guard let oldStart = h["oldStart"]?.int, let newStart = h["newStart"]?.int,
                let raw = h["lines"]?.array?.compactMap(\.string)
            else { return nil }
            let hunk = Self.hunk(oldStart: oldStart, newStart: newStart, raw, budget: &budget)
            added += raw.count { $0.hasPrefix("+") }
            removed += raw.count { $0.hasPrefix("-") }
            return hunk
        }
        self.init(path: path, kind: .update, hunks: hunks, added: added, removed: removed,
                  isTruncated: budget <= 0)
    }
}

extension FileChange {
    public static func codex(_ changes: JSONValue?) -> [FileChange] {
        (changes?.array ?? []).compactMap { c in
            guard let path = c["path"]?.string else { return nil }
            let diff = c["diff"]?.string ?? ""
            switch c["kind"]?["type"]?.string {
            case "add":
                return FileChange(path: path, kind: .add, hunks: wholeFile(diff, as: .add))
            case "delete":
                return FileChange(path: path, kind: .delete, hunks: wholeFile(diff, as: .remove))
            default:
                let parsed = UnifiedDiff.hunks(diff)
                if let to = c["kind"]?["move_path"]?.string, !to.isEmpty {
                    return FileChange(
                        path: to, kind: .move(from: path), hunks: parsed.hunks, added: parsed.added,
                        removed: parsed.removed, isTruncated: parsed.truncated)
                }
                return FileChange(
                    path: path, kind: .update, hunks: parsed.hunks, added: parsed.added,
                    removed: parsed.removed, isTruncated: parsed.truncated)
            }
        }
    }
}

extension FileChange {
    static func wholeFile(_ content: String, as kind: Line.Kind) -> [Hunk] {
        var lines = content.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        if lines.last == "" { lines.removeLast() }
        if lines.isEmpty { return [] }
        let prefix = kind == .add ? "+" : "-"
        var budget = lineLimit
        return [hunk(oldStart: kind == .add ? 0 : 1, newStart: kind == .add ? 1 : 0,
                     lines.map { prefix + $0 }, budget: &budget)]
    }

    static func hunk(oldStart: Int, newStart: Int, _ raw: [String], budget: inout Int) -> Hunk {
        var old = oldStart, new = newStart
        var lines: [Line] = []
        lines.reserveCapacity(min(raw.count, max(budget, 0)))
        for text in raw {
            guard let first = text.first, budget > 0 else { continue }
            let body = String(text.dropFirst())
            switch first {
            case "+":
                lines.append(Line(kind: .add, text: body, old: nil, new: new))
                new += 1
            case "-":
                lines.append(Line(kind: .remove, text: body, old: old, new: nil))
                old += 1
            case " ":
                lines.append(Line(kind: .context, text: body, old: old, new: new))
                old += 1
                new += 1
            default:
                continue
            }
            budget -= 1
        }
        return Hunk(oldStart: oldStart, newStart: newStart, lines: lines)
    }
}

public enum UnifiedDiff {
    static func hunks(_ text: String) -> (hunks: [FileChange.Hunk], added: Int, removed: Int, truncated: Bool) {
        var budget = FileChange.lineLimit
        var hunks: [FileChange.Hunk] = []
        var added = 0, removed = 0
        var header: (Int, Int)?
        var raw: [String] = []
        func flush() {
            if let (o, n) = header {
                hunks.append(FileChange.hunk(oldStart: o, newStart: n, raw, budget: &budget))
            }
            raw = []
        }
        for line in text.split(separator: "\n", omittingEmptySubsequences: false) {
            if line.hasPrefix("@@") {
                flush()
                header = hunkHeader(line)
            } else if header != nil {
                if line.hasPrefix("+") { added += 1 } else if line.hasPrefix("-") { removed += 1 }
                if !line.isEmpty { raw.append(String(line)) }
            }
        }
        flush()
        return (hunks, added, removed, budget <= 0)
    }

    public static func files(_ text: String, root: URL? = nil) -> [FileChange] {
        var result: [FileChange] = []
        var section: [Substring] = []
        func flush() {
            if !section.isEmpty, let change = file(section, root: root) { result.append(change) }
            section = []
        }
        for line in text.split(separator: "\n", omittingEmptySubsequences: false) {
            if line.hasPrefix("diff --git ") { flush() }
            section.append(line)
        }
        flush()
        return result
    }

    private static func file(_ lines: [Substring], root: URL?) -> FileChange? {
        guard let first = lines.first, first.hasPrefix("diff --git ") else { return nil }
        var oldPath: String?, newPath: String?
        var kind = FileChange.Kind.update
        var renameFrom: String?
        var binary = false
        var body = lines.startIndex
        for (i, line) in lines.enumerated() {
            if line.hasPrefix("@@") { body = i; break }
            if line.hasPrefix("new file mode") { kind = .add }
            else if line.hasPrefix("deleted file mode") { kind = .delete }
            else if line.hasPrefix("rename from ") { renameFrom = path(line.dropFirst(12)) }
            else if line.hasPrefix("rename to ") { newPath = path(line.dropFirst(10)) }
            else if line.hasPrefix("--- ") { oldPath = path(line.dropFirst(4), strip: "a/") }
            else if line.hasPrefix("+++ ") { newPath = path(line.dropFirst(4), strip: "b/") }
            else if line.hasPrefix("Binary files ") { binary = true }
            body = i + 1
        }
        if let from = renameFrom, kind == .update { kind = .move(from: absolute(from, root)) }
        guard let name = newPath ?? oldPath ?? headerPath(first) else { return nil }
        let parsed = hunks(lines[body...].joined(separator: "\n"))
        return FileChange(
            path: absolute(kind == .delete ? (oldPath ?? name) : name, root), kind: kind, hunks: parsed.hunks,
            added: parsed.added, removed: parsed.removed, isBinary: binary, isTruncated: parsed.truncated)
    }

    private static func headerPath(_ line: Substring) -> String? {
        let pair = line.dropFirst("diff --git ".count)
        guard pair.count >= 7 else { return nil }
        return path(pair.suffix(pair.count / 2), strip: "b/")
    }

    static func hunkHeader(_ line: Substring) -> (Int, Int)? {
        let parts = line.split(separator: " ")
        guard parts.count >= 3, parts[1].hasPrefix("-"), parts[2].hasPrefix("+") else { return nil }
        func start(_ s: Substring) -> Int? { Int(s.dropFirst().split(separator: ",")[0]) }
        guard let old = start(parts[1]), let new = start(parts[2]) else { return nil }
        return (old, new)
    }

    private static func path(_ raw: Substring, strip prefix: String? = nil) -> String? {
        var s = String(raw.split(separator: "\t").first ?? raw)
        if s.hasPrefix("\""), s.hasSuffix("\""), s.count >= 2 { s = String(s.dropFirst().dropLast()) }
        if s == "/dev/null" { return nil }
        if let prefix, s.hasPrefix(prefix) { s.removeFirst(prefix.count) }
        return s
    }

    private static func absolute(_ path: String, _ root: URL?) -> String {
        guard let root, !path.hasPrefix("/") else { return path }
        return root.appendingPathComponent(path).path
    }
}
