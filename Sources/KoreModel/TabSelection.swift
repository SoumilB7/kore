import Foundation

/// The tabs a window selected, newest last: ids only, at most `limit`. Closing the selected tab
/// goes back to the one selected just before it, as a browser does (`Workspace.remove`). A link
/// in the chain that closes (or moves to another window) breaks it there: what was selected
/// before that link goes too, so a close never jumps further back than the one just before.
package struct TabHistory: Equatable, Sendable {
    package static let limit = 20
    package private(set) var ids: [UUID] = []

    package init() {}

    /// `id` is selected now: it's the newest (once).
    package mutating func push(_ id: UUID) {
        ids.removeAll { $0 == id }
        ids.append(id)
        if ids.count > Self.limit { ids.removeFirst(ids.count - Self.limit) }
    }

    /// The window's tabs now are `open`, `selected` the one selected as they changed. The selected
    /// tab gone (it's closing): just it goes, and the one before it is next. Any other gone: it
    /// and everything older go.
    package mutating func prune(open: Set<UUID>, selected: UUID) {
        if let last = ids.last, last == selected, !open.contains(last) { ids.removeLast() }
        if let broken = ids.lastIndex(where: { !open.contains($0) }) { ids.removeFirst(broken + 1) }
    }

    /// The tab selected just before `closing`, once `closing` has gone: the newest left.
    package func previous(closing: UUID) -> UUID? {
        guard let last = ids.last, last != closing else { return nil }
        return last
    }
}

/// Picking a tab along the strip by keys: ids only, in the strip's order (a folded group's tabs
/// already left out).
package enum TabSelection {
    /// ⌃⇥ / ⌃⇧⇥: `step` along from `active`, round from the last to the first.
    package static func adjacent(_ step: Int, from active: UUID, in shown: [UUID]) -> UUID? {
        guard let index = shown.firstIndex(of: active) else { return nil }
        let count = shown.count
        return shown[((index + step) % count + count) % count]
    }

    /// ⌘1–8: that tab, when there is one; ⌘9: the last, as in Safari.
    package static func numbered(_ n: Int, in shown: [UUID]) -> UUID? {
        let index = n == 9 ? shown.count - 1 : n - 1
        return shown.indices.contains(index) ? shown[index] : nil
    }
}
