import Foundation
import LinkProtocol

/// A box window's order and groups as this Mac wants them, said to a box that lays out its
/// windows (S6): the commands that take the box's window there, worked out against the box's
/// window as it is. The box's rules move tabs too (a tab moved into another group's run joins
/// it), so it's run again against the window that comes back until nothing is left to say.
package enum BoxLayoutPlan {
    /// A group as this Mac wants it: `key` its own name for it, `boxId` the box's once known.
    package struct Group: Equatable, Sendable {
        package var key: String
        package var boxId: String?
        package var name: String
        package var color: String
        package var folded: Bool
        package init(key: String, boxId: String?, name: String, color: String, folded: Bool) {
            self.key = key
            self.boxId = boxId
            self.name = name
            self.color = color
            self.folded = folded
        }
    }

    /// The box window's tabs this Mac shows, in its order, with their groups (by `Group.key`).
    package struct Wanted: Equatable, Sendable {
        package var order: [String]
        package var member: [String: String]
        package var groups: [Group]
        package init(order: [String], member: [String: String], groups: [Group]) {
            self.order = order
            self.member = member
            self.groups = groups
        }
    }

    package enum Step: Equatable, Sendable {
        case edit(groupId: String, name: String?, color: String?, folded: Bool?)
        case ungroup(groupId: String)
        /// Into the box's group `groupId`; nil `groupId` with a `newKey`: a group the box makes
        /// (its id taken for that key); both nil: out of its group.
        case set(tabId: String, groupId: String?, newKey: String?)
        case move(tabId: String, index: Int)
    }

    /// What to say, in order: groups' looks, groups gone, each tab's group, then the order.
    /// `made`: box ids of groups this Mac had the box make, by key.
    package static func steps(_ wanted: Wanted, box: LinkWindow, made: [String: String]) -> [Step] {
        let boxGroups = Dictionary((box.groups ?? []).map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        let boxTabs = Dictionary(box.tabs.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        let shown = wanted.order.filter { boxTabs[$0] != nil }
        func id(_ group: Group) -> String? { group.boxId ?? made[group.key] }
        var steps: [Step] = []
        for group in wanted.groups {
            guard let id = id(group), let now = boxGroups[id] else { continue }
            let name = now.name == group.name ? nil : group.name
            let color = now.color == group.color ? nil : group.color
            let folded = now.folded == group.folded ? nil : group.folded
            if name != nil || color != nil || folded != nil { steps.append(.edit(groupId: id, name: name, color: color, folded: folded)) }
        }
        let kept = Set(wanted.groups.compactMap(id))
        for gone in (box.groups ?? []).map(\.id) where !kept.contains(gone) {
            if shown.contains(where: { boxTabs[$0]?.groupId == gone }) { steps.append(.ungroup(groupId: gone)) }
        }
        let byKey = Dictionary(wanted.groups.map { ($0.key, $0) }, uniquingKeysWith: { a, _ in a })
        for tab in shown {
            let now = boxTabs[tab]?.groupId
            guard let key = wanted.member[tab], let group = byKey[key] else {
                if now != nil { steps.append(.set(tabId: tab, groupId: nil, newKey: nil)) }
                continue
            }
            if let id = id(group) {
                if now != id { steps.append(.set(tabId: tab, groupId: id, newKey: nil)) }
            } else {
                steps.append(.set(tabId: tab, groupId: nil, newKey: key))
            }
        }
        // The order: each shown tab after the one before it here with no other shown tab
        // between, the box's other tabs (boards, chats this Mac doesn't show) where they are.
        let shownSet = Set(shown)
        var sim = box.tabs.map(\.id)
        var previous: String?
        for tab in shown {
            defer { previous = tab }
            guard let at = sim.firstIndex(of: tab) else { continue }
            var target: Int
            if let previous, let p = sim.firstIndex(of: previous) {
                if at > p, !sim[(p + 1)..<at].contains(where: shownSet.contains) { continue }
                target = p + 1
            } else {
                guard let first = sim.firstIndex(where: shownSet.contains), first != at else { continue }
                target = first
            }
            sim.remove(at: at)
            if at < target { target -= 1 }
            sim.insert(tab, at: target)
            steps.append(.move(tabId: tab, index: target))
        }
        return steps
    }
}

extension BoxLayoutSwitch {
    /// Says `wanted` for the box's window of `folder`, again against what comes back, a few
    /// times at most. `made` keeps the ids of groups the box made for this Mac. False when the box
    /// can't be told (away, or refused): the box's window stands.
    package func sync(folder: String, _ wanted: BoxLayoutPlan.Wanted, made: inout [String: String]) async -> Bool {
        for _ in 0..<3 {
            guard connection.isOnline, let box = connection.window(of: folder) else { return false }
            let steps = BoxLayoutPlan.steps(wanted, box: box, made: made)
            if steps.isEmpty { return true }
            for step in steps {
                let result = await say(step, windowId: box.id, made: &made)
                guard result.ok || result.code == .goneTab || result.code == .goneGroup else { return false }
            }
            await windowMoved(from: box, folder: folder)
        }
        return true
    }

    private func say(_ step: BoxLayoutPlan.Step, windowId: String, made: inout [String: String]) async -> LinkMessage.Result {
        let args: ControlArgs
        let kind: ControlKind
        var newKey: String?
        switch step {
        case .edit(let groupId, let name, let color, let folded):
            (kind, args) = (.groupEdit, ControlArgs(groupId: groupId, name: name, color: color, folded: folded))
        case .ungroup(let groupId):
            (kind, args) = (.groupUngroup, ControlArgs(groupId: groupId))
        case .set(let tabId, let groupId, let key):
            newKey = key
            let id = groupId ?? key.flatMap { made[$0] } ?? (key == nil ? nil : "new")
            if id != "new" { newKey = nil }
            (kind, args) = (.groupSet, ControlArgs(tabId: tabId, groupId: id))
        case .move(let tabId, let index):
            (kind, args) = (.tabMove, ControlArgs(tabId: tabId, index: index))
        }
        let result = await connection.command { HostWire.command(id: $0, .control(kind, args)) }
        if let newKey, result.ok, let id = result.tabId { made[newKey] = id }
        return result
    }

    /// Until the box's window has come back changed (its commands' answers can come first).
    private func windowMoved(from box: LinkWindow, folder: String) async {
        for _ in 0..<100 {
            if connection.window(of: folder) != box { return }
            try? await Task.sleep(for: .milliseconds(20))
        }
    }
}
