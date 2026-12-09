import Foundation

public struct GitStatus: Sendable, Equatable {
    public enum State: Int, Sendable, Comparable {
        case ignored, untracked, added, renamed, modified, deleted, conflicted

        public static func < (a: State, b: State) -> Bool { a.rawValue < b.rawValue }
    }

    private var paths: [String: State] = [:]
    private var wholeFolders: [String: State] = [:]
    private var folders: [String: State] = [:]

    public static let empty = GitStatus()

    public init() {}

    public func state(of path: String) -> State? {
        if let state = paths[path] ?? wholeFolders[path] ?? folders[path] { return state }
        var parent = (path as NSString).deletingLastPathComponent
        while parent.count > 1 {
            if let state = wholeFolders[parent] { return state }
            parent = (parent as NSString).deletingLastPathComponent
        }
        return nil
    }

    public static func read(_ folder: URL) async -> GitStatus? {
        guard let filters = await Git.filters(in: folder),
            let top = await Git.run(["rev-parse", "--show-toplevel"], in: folder, filters: filters), top.status == 0
        else { return nil }
        let root = top.output.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !root.isEmpty,
            let status = await Git.run(
                ["status", "--porcelain=v1", "-z", "--ignored", "--untracked-files=normal", "--ignore-submodules=dirty", "--", "."], in: folder,
                filters: filters),
            status.status == 0
        else { return nil }
        return parse(status.output, root: root)
    }

    static func parse(_ output: String, root: String) -> GitStatus {
        var result = GitStatus()
        var fields = output.split(separator: "\0", omittingEmptySubsequences: true).makeIterator()
        while let field = fields.next() {
            guard field.count > 3 else { continue }
            let code = Array(field.prefix(2))
            var relative = String(field.dropFirst(3))
            if code[0] == "R" || code[0] == "C" { _ = fields.next() }
            let isFolder = relative.hasSuffix("/")
            if isFolder { relative.removeLast() }
            result.add(root + "/" + relative, Self.state(code[0], code[1]), folder: isFolder, root: root)
        }
        return result
    }

    public init(states: [String: State], root: String) {
        let root = root.hasSuffix("/") && root.count > 1 ? String(root.dropLast()) : root
        for (relative, state) in states {
            let isFolder = relative.hasSuffix("/")
            let name = isFolder ? String(relative.dropLast()) : relative
            guard !name.isEmpty else { continue }
            add(root + "/" + name, state, folder: isFolder, root: root)
        }
    }

    private mutating func add(_ path: String, _ state: State, folder isFolder: Bool, root: String) {
        if isFolder { wholeFolders[path] = state } else { paths[path] = state }
        guard state != .ignored else { return }
        var parent = (path as NSString).deletingLastPathComponent
        while parent.count >= root.count, parent.count > 1 {
            if let held = folders[parent], held >= state { break }
            folders[parent] = state
            parent = (parent as NSString).deletingLastPathComponent
        }
    }

    static func state(_ index: Character, _ tree: Character) -> State {
        switch (index, tree) {
        case ("?", "?"): .untracked
        case ("!", "!"): .ignored
        case ("U", _), (_, "U"), ("A", "A"), ("D", "D"): .conflicted
        case ("D", _), (_, "D"): .deleted
        case ("A", _): .added
        case ("R", _), ("C", _): .renamed
        default: .modified
        }
    }
}
