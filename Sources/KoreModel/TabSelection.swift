import Foundation

package struct TabHistory: Equatable, Sendable {
    package static let limit = 20
    package private(set) var ids: [UUID] = []

    package init() {}

    package mutating func push(_ id: UUID) {
        ids.removeAll { $0 == id }
        ids.append(id)
        if ids.count > Self.limit { ids.removeFirst(ids.count - Self.limit) }
    }

    package mutating func prune(open: Set<UUID>, selected: UUID) {
        if let last = ids.last, last == selected, !open.contains(last) { ids.removeLast() }
        if let broken = ids.lastIndex(where: { !open.contains($0) }) { ids.removeFirst(broken + 1) }
    }

    package func previous(closing: UUID) -> UUID? {
        guard let last = ids.last, last != closing else { return nil }
        return last
    }
}

package enum TabSelection {
    package static func adjacent(_ step: Int, from active: UUID, in shown: [UUID]) -> UUID? {
        guard let index = shown.firstIndex(of: active) else { return nil }
        let count = shown.count
        return shown[((index + step) % count + count) % count]
    }

    package static func numbered(_ n: Int, in shown: [UUID]) -> UUID? {
        let index = n == 9 ? shown.count - 1 : n - 1
        return shown.indices.contains(index) ? shown[index] : nil
    }
}
