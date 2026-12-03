import Foundation
import KoreCore

/// The files a chat's agent edited, from its live events, for a folder's "last work" (the
/// owner, 2026-12-04: "edits only"). Claude's Edit, Write, MultiEdit and NotebookEdit name their
/// file as they start; Codex's file changes name theirs as they're made. Either counts only once
/// its call ends without an error (a declined patch, a failed edit, a stopped call: nothing).
/// Commands never count. A replay's events come wrapped (`.replayed`) and are never looked at.
package struct EditPaths {
    /// Claude's tools that edit one file, named in their input.
    package static let editTools: Set<String> = ["Edit", "Write", "MultiEdit", "NotebookEdit"]

    /// Calls under way that edit, and their files.
    private var pending: [String: Set<String>] = [:]
    /// Calls that ended well whose changes may still be said (Claude reports them after).
    private var ended: [String] = []
    /// Calls under way kept at most (a CLI that never ends them doesn't grow this).
    static let most = 256

    package init() {}

    /// Whether `event` is one that can say an edit: everything else is passed by at no cost.
    package static func matters(_ event: ChatEvent) -> Bool {
        switch event {
        case .toolStarted, .fileChanged, .toolFinished, .toolStopped: true
        default: false
        }
    }

    /// The files this event says were edited, now: absolute paths.
    package mutating func edited(_ event: ChatEvent) -> [String] {
        switch event {
        case .toolStarted(let call, _):
            guard Self.editTools.contains(call.name), let path = call.path, path.hasPrefix("/") else { return [] }
            add([path], to: call.id)
            return []
        case .fileChanged(let id, let changes, _):
            let paths = changes.flatMap { change -> [String] in
                if case .move(let from) = change.kind { return [change.path, from] }
                return [change.path]
            }.filter { $0.hasPrefix("/") }
            if ended.contains(id) { return paths }
            add(paths, to: id)
            return []
        case .toolFinished(let id, _, let isError, _):
            guard let paths = pending.removeValue(forKey: id) else { return [] }
            guard !isError else { return [] }
            ended.append(id)
            if ended.count > 16 { ended.removeFirst() }
            return paths.sorted()
        case .toolStopped(let id, _):
            pending[id] = nil
            return []
        default:
            return []
        }
    }

    private mutating func add(_ paths: [String], to id: String) {
        guard !paths.isEmpty else { return }
        if pending[id] == nil, pending.count >= Self.most { pending.removeAll() }
        pending[id, default: []].formUnion(paths)
    }
}
