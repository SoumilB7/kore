import Foundation

package enum GitWireState: String, Codable, Sendable, CaseIterable {
    case ignored = "i", untracked = "u", added = "a", renamed = "r", modified = "m", deleted = "d", conflicted = "c"
}

package struct GitStatusAsk: Codable, Sendable, Equatable {
    package static let type = "git.status"
    package var t = GitStatusAsk.type
    package var id: String
    package var root: String
    package var watch: Bool?

    package init(id: String, root: String, watch: Bool? = nil) {
        self.id = id
        self.root = root
        self.watch = watch
    }
}

package struct GitUnwatch: Codable, Sendable, Equatable {
    package static let type = "git.unwatch"
    package var t = GitUnwatch.type
    package var root: String

    package init(root: String) { self.root = root }
}

package struct GitStates: Codable, Sendable, Equatable {
    package var full: Bool?
    package var set: [String: GitWireState]?
    package var gone: [String]?
    package var none: Bool?
    package var more: Bool?

    package init(full: Bool? = nil, set: [String: GitWireState]? = nil, gone: [String]? = nil, none: Bool? = nil, more: Bool? = nil) {
        self.full = full
        self.set = set
        self.gone = gone
        self.none = none
        self.more = more
    }

    package static func delta(from old: [String: GitWireState]?, to new: [String: GitWireState]) -> GitStates? {
        guard let old else { return GitStates(full: true, set: new) }
        var set: [String: GitWireState] = [:]
        for (path, state) in new where old[path] != state { set[path] = state }
        let gone = old.keys.filter { new[$0] == nil }.sorted()
        guard !set.isEmpty || !gone.isEmpty else { return nil }
        return GitStates(set: set.isEmpty ? nil : set, gone: gone.isEmpty ? nil : gone)
    }

    package func applied(to held: [String: GitWireState]) -> [String: GitWireState] {
        var next = full == true || none == true ? [:] : held
        for path in gone ?? [] { next[path] = nil }
        for (path, state) in set ?? [:] { next[path] = state }
        return next
    }
}

package struct GitStatusResult: Codable, Sendable, Equatable {
    package var t = "result"
    package var id: String
    package var ok: Bool
    package var code: ResultCode?
    package var message: String?
    package var root: String?
    package var states: GitStates?

    package init(id: String, ok: Bool, code: ResultCode? = nil, message: String? = nil, root: String? = nil, states: GitStates? = nil) {
        self.id = id
        self.ok = ok
        self.code = code
        self.message = message
        self.root = root
        self.states = states
    }
}

package struct GitChanged: Codable, Sendable, Equatable {
    package static let type = "git.changed"
    package var t = GitChanged.type
    package var root: String
    package var states: GitStates

    package init(root: String, states: GitStates) {
        self.root = root
        self.states = states
    }
}

package struct GitDiffAsk: Codable, Sendable, Equatable {
    package static let type = "git.diff"
    package var t = GitDiffAsk.type
    package var id: String
    package var root: String
    package var path: String?
    package var staged: Bool?

    package init(id: String, root: String, path: String? = nil, staged: Bool? = nil) {
        self.id = id
        self.root = root
        self.path = path
        self.staged = staged
    }
}

package struct GitLineChangesAsk: Codable, Sendable, Equatable {
    package static let type = "git.lineChanges"
    package var t = GitLineChangesAsk.type
    package var id: String
    package var path: String

    package init(id: String, path: String) {
        self.id = id
        self.path = path
    }
}

package struct GitTextResult: Codable, Sendable, Equatable {
    package var t = "result"
    package var id: String
    package var ok: Bool
    package var code: ResultCode?
    package var message: String?
    package var diff: String?
    package var base: String?
    package var truncated: Bool?

    package init(
        id: String, ok: Bool, code: ResultCode? = nil, message: String? = nil, diff: String? = nil, base: String? = nil, truncated: Bool? = nil
    ) {
        self.id = id
        self.ok = ok
        self.code = code
        self.message = message
        self.diff = diff
        self.base = base
        self.truncated = truncated
    }

    package static func refused(_ id: String, _ code: ResultCode, _ message: String) -> GitTextResult {
        GitTextResult(id: id, ok: false, code: code, message: message)
    }
}

package enum GitWire {
    package static let statusMax = 20_000
    package static let textMax = 768 * 1024
    package static let settle: TimeInterval = 0.4
}
