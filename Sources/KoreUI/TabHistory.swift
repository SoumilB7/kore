import Foundation

/// The tabs a window selected, newest last: ids only, at most `limit`. Closing the selected tab
/// goes back to the one selected just before it, as a browser does (`Workspace.remove`). A link
/// in the chain that closes (or moves to another window) breaks it there: what was selected
/// before that link goes too, so a close never jumps further back than the one just before.
struct TabHistory: Equatable {
    static let limit = 20
    private(set) var ids: [UUID] = []

    /// `id` is selected now: it's the newest (once).
    mutating func push(_ id: UUID) {
        ids.removeAll { $0 == id }
        ids.append(id)
        if ids.count > Self.limit { ids.removeFirst(ids.count - Self.limit) }
    }

    /// The window's tabs now are `open`, `selected` the one selected as they changed. The selected
    /// tab gone (it's closing): just it goes, and the one before it is next. Any other gone: it
    /// and everything older go.
    mutating func prune(open: Set<UUID>, selected: UUID) {
        if let last = ids.last, last == selected, !open.contains(last) { ids.removeLast() }
        if let broken = ids.lastIndex(where: { !open.contains($0) }) { ids.removeFirst(broken + 1) }
    }

    /// The tab selected just before `closing`, once `closing` has gone: the newest left.
    func previous(closing: UUID) -> UUID? {
        guard let last = ids.last, last != closing else { return nil }
        return last
    }
}
