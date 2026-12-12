import Foundation

public struct LineChanges: Sendable, Equatable {
    public enum Mark: Sendable, Equatable { case added, modified }

    public private(set) var marks: [Int: Mark] = [:]
    public private(set) var deletions: Set<Int> = []
    public private(set) var hunks: [FileChange.Hunk] = []

    public init() {}

    init(hunks: [FileChange.Hunk]) {
        self.hunks = hunks
        for hunk in hunks {
            let added = hunk.lines.compactMap { $0.kind == .add ? $0.new : nil }
            let removed = hunk.lines.contains { $0.kind == .remove }
            if added.isEmpty {
                deletions.insert(hunk.newStart)
            } else {
                for line in added { marks[line - 1] = removed ? .modified : .added }
            }
        }
    }

    public func hunk(at line: Int) -> FileChange.Hunk? {
        hunks.first { hunk in
            let added = hunk.lines.compactMap { $0.kind == .add ? $0.new : nil }
            return added.isEmpty ? hunk.newStart == line : added.contains(line + 1)
        }
    }

    public mutating func shift(from line: Int, by delta: Int) {
        func moved(_ l: Int) -> Int? {
            if l <= line { return l }
            let to = l + delta
            return to > line ? to : nil
        }
        var next: [Int: Mark] = [:]
        for (l, mark) in marks { if let to = moved(l) { next[to] = mark } }
        if next[line] == nil { next[line] = .modified }
        for added in 0..<max(0, delta) where next[line + 1 + added] == nil { next[line + 1 + added] = .added }
        marks = next
        deletions = Set(deletions.compactMap(moved))
    }
}

public enum GitBaseline {
    public static func head(of file: URL) async -> String? {
        let folder = file.deletingLastPathComponent()
        guard let show = await Git.run(["show", "--no-textconv", "HEAD:./" + file.lastPathComponent], in: folder), show.status == 0
        else { return nil }
        return show.output
    }

    public static func changes(from base: String, to text: String) async -> LineChanges {
        guard base != text else { return LineChanges() }
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("Kore", isDirectory: true)
        try? FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
        let id = UUID().uuidString
        let old = tmp.appendingPathComponent("head-\(id)")
        let new = tmp.appendingPathComponent("text-\(id)")
        defer {
            try? FileManager.default.removeItem(at: old)
            try? FileManager.default.removeItem(at: new)
        }
        guard (try? base.write(to: old, atomically: false, encoding: .utf8)) != nil,
            (try? text.write(to: new, atomically: false, encoding: .utf8)) != nil,
            let diff = await Git.run(["diff", "--no-index", "-U0", "--no-color", "--no-ext-diff", "--no-textconv", old.path, new.path], in: tmp)
        else { return LineChanges() }
        guard diff.status == 0 || diff.status == 1 else { return LineChanges() }
        let parsed = UnifiedDiff.hunks(diff.output)
        return parsed.truncated ? LineChanges() : LineChanges(hunks: parsed.hunks)
    }
}
