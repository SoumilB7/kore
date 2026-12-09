import Foundation

package struct TabGroup: Identifiable, Equatable, Codable {
    package let id: UUID
    package var name: String
    package var color: TabGroupColor
    package var folded: Bool
    package var madeBy: String?

    package init(id: UUID = UUID(), name: String = "", color: TabGroupColor, folded: Bool = false, madeBy: String? = nil) {
        self.id = id
        self.name = name
        self.color = color
        self.folded = folded
        self.madeBy = madeBy
    }
}

package enum TabGroupColor: String, Codable, CaseIterable {
    case blue, teal, green, sand, orange, rose, violet, grey
}

package struct TabGroups: Equatable {
    package private(set) var groups: [TabGroup] = []
    package private(set) var member: [UUID: UUID] = [:]

    package init() {}

    package var isEmpty: Bool { groups.isEmpty }

    package func group(_ id: UUID?) -> TabGroup? {
        guard let id else { return nil }
        return groups.first { $0.id == id }
    }

    package func group(of tab: UUID) -> TabGroup? { group(member[tab]) }

    package func nextColor() -> TabGroupColor {
        let used = Set(groups.map(\.color))
        return TabGroupColor.allCases.first { !used.contains($0) } ?? TabGroupColor.allCases[groups.count % TabGroupColor.allCases.count]
    }

    package mutating func add(_ group: TabGroup) { groups.append(group) }

    package mutating func set(_ tab: UUID, to group: UUID?) {
        if let group { member[tab] = group } else { member[tab] = nil }
    }

    package mutating func update(_ id: UUID, _ change: (inout TabGroup) -> Void) {
        guard let index = groups.firstIndex(where: { $0.id == id }) else { return }
        change(&groups[index])
    }

    package mutating func remove(_ id: UUID) {
        groups.removeAll { $0.id == id }
        member = member.filter { $0.value != id }
    }

    package mutating func normalize(order: [UUID]) {
        let present = Set(order)
        let ids = Set(groups.map(\.id))
        member = member.filter { present.contains($0.key) && ids.contains($0.value) }
        var finished: Set<UUID> = []
        var current: UUID?
        for id in order {
            let group = member[id]
            if group != current, let previous = current { finished.insert(previous) }
            if let group, finished.contains(group) { member[id] = nil; current = nil; continue }
            current = group
        }
        let used = Set(member.values)
        groups.removeAll { !used.contains($0.id) }
    }
}

extension TabGroups {
    package func newTabIndex(_ wanted: Int, from anchor: UUID?, order: [UUID]) -> Int {
        let wanted = min(max(wanted, 0), order.count)
        let group = anchor.flatMap { member[$0] }
            ?? (wanted > 0 && wanted < order.count ? member[order[wanted - 1]].flatMap { group in
                member[order[wanted]] == group ? group : nil
            } : nil)
        guard let group, let last = order.lastIndex(where: { member[$0] == group }) else { return wanted }
        return last + 1
    }

    package mutating func group(_ tab: UUID, onto target: UUID, order: [UUID]) -> (order: [UUID], group: UUID, made: UUID?) {
        var made: UUID?
        let group: UUID
        if let existing = member[target] {
            group = existing
        } else {
            let new = TabGroup(color: nextColor())
            add(new)
            set(target, to: new.id)
            group = new.id
            made = new.id
        }
        set(tab, to: group)
        var order = order
        order.removeAll { $0 == tab }
        let at = (order.firstIndex { $0 == target } ?? order.count - 1) + 1
        order.insert(tab, at: at)
        return (order, group, made)
    }

    package mutating func add(_ tab: UUID, to group: UUID, order: [UUID]) -> [UUID]? {
        guard self.group(group) != nil, member[tab] != group else { return nil }
        var order = order
        order.removeAll { $0 == tab }
        let last = order.lastIndex { member[$0] == group } ?? order.count - 1
        order.insert(tab, at: min(last + 1, order.count))
        set(tab, to: group)
        return order
    }

    package mutating func takeOut(_ tab: UUID, order: [UUID]) -> (left: Bool, order: [UUID]?) {
        guard let group = member[tab] else { return (false, nil) }
        let run = order.indices.filter { member[order[$0]] == group }
        set(tab, to: nil)
        if let index = order.firstIndex(of: tab), let first = run.first, let last = run.last, index > first, index < last {
            var order = order
            order.remove(at: index)
            order.insert(tab, at: last)
            return (true, order)
        }
        return (true, nil)
    }

    package mutating func move(_ tab: UUID, to index: Int, group: UUID?, order: [UUID]) -> [UUID]? {
        guard let from = order.firstIndex(of: tab) else { return nil }
        var order = order
        order.remove(at: from)
        var at = min(max(index, 0), order.count)
        if let group, self.group(group) != nil {
            let run = order.indices.filter { member[order[$0]] == group }
            if let first = run.first, let last = run.last { at = min(max(at, first), last + 1) }
        } else if at > 0, at < order.count, let left = member[order[at - 1]], member[order[at]] == left {
            at = (order.lastIndex { member[$0] == left } ?? at - 1) + 1
        }
        order.insert(tab, at: at)
        set(tab, to: group.flatMap { self.group($0)?.id })
        return order
    }

    package func moving(_ group: UUID, to index: Int, order: [UUID]) -> [UUID]? {
        let moving = order.filter { member[$0] == group }
        guard !moving.isEmpty else { return nil }
        var order = order.filter { member[$0] != group }
        var at = min(max(index, 0), order.count)
        if at > 0, at < order.count, let left = member[order[at - 1]], member[order[at]] == left {
            at = (order.lastIndex { member[$0] == left } ?? at - 1) + 1
        }
        order.insert(contentsOf: moving, at: at)
        return order
    }

    package func settleIndex(after own: UUID, rest: [UUID], madeByCaller: (String) -> Bool, helper: (UUID) -> Bool) -> Int? {
        guard var at = rest.firstIndex(of: own) else { return nil }
        if let group = member[own] {
            at = (rest.lastIndex { member[$0] == group } ?? at)
        }
        at += 1
        while at < rest.count {
            let next = rest[at]
            if let group = group(of: next), group.madeBy.map(madeByCaller) == true {
                at = (rest.lastIndex { member[$0] == group.id } ?? at) + 1
            } else if member[next] == nil, helper(next) {
                at += 1
            } else {
                break
            }
        }
        return at
    }

    package mutating func rename(_ group: UUID, to name: String) {
        update(group) {
            $0.name = name
            $0.madeBy = nil
        }
    }

    package mutating func recolor(_ group: UUID, _ color: TabGroupColor) {
        update(group) {
            $0.color = color
            $0.madeBy = nil
        }
    }
}

package struct KeptTabGroups: Codable, Equatable {
    package struct Member: Codable, Equatable {
        package var chat: String
        package var group: UUID

        package init(chat: String, group: UUID) {
            self.chat = chat
            self.group = group
        }
    }

    package var groups: [TabGroup] = []
    package var members: [Member] = []

    package var isEmpty: Bool { members.isEmpty }

    package init(_ tabGroups: TabGroups, tabs: [(id: UUID, chat: String?)], waiting: [Member] = [], waitingGroups: [TabGroup] = []) {
        for tab in tabs {
            guard let chat = tab.chat, let group = tabGroups.member[tab.id] else { continue }
            members.append(Member(chat: chat, group: group))
        }
        let shown = Set(tabs.compactMap(\.chat))
        members += waiting.filter { !shown.contains($0.chat) }
        let used = Set(members.map(\.group))
        groups = tabGroups.groups.filter { used.contains($0.id) }
        for group in waitingGroups where used.contains(group.id) && !groups.contains(where: { $0.id == group.id }) { groups.append(group) }
    }

    package init(groups: [TabGroup], members: [Member]) {
        self.groups = groups
        self.members = members
    }
}

extension TabGroups {
    package mutating func adopt(_ kept: KeptTabGroups, tabs: [(id: UUID, chat: String?)], taken: inout Set<String>) -> [UUID]? {
        var rank: [String: Int] = [:]
        for (index, member) in kept.members.enumerated() where rank[member.chat] == nil { rank[member.chat] = index }
        var changed = false
        for tab in tabs where member[tab.id] == nil {
            guard let chat = tab.chat, !taken.contains(chat), let index = rank[chat] else { continue }
            taken.insert(chat)
            let id = kept.members[index].group
            if group(id) == nil, let saved = kept.groups.first(where: { $0.id == id }) { add(saved) }
            guard group(id) != nil else { continue }
            set(tab.id, to: id)
            changed = true
        }
        guard changed else { return nil }
        let chats = Dictionary(tabs.compactMap { tab in tab.chat.map { (tab.id, $0) } }, uniquingKeysWith: { first, _ in first })
        let place = Dictionary(tabs.enumerated().map { ($1.id, $0) }, uniquingKeysWith: { first, _ in first })
        func key(_ id: UUID) -> (Int, Int) { (chats[id].flatMap { rank[$0] } ?? Int.max, place[id] ?? 0) }
        var order: [UUID] = []
        var placed: Set<UUID> = []
        for tab in tabs where !placed.contains(tab.id) {
            guard let group = member[tab.id] else {
                order.append(tab.id)
                placed.insert(tab.id)
                continue
            }
            let run = tabs.map(\.id).filter { member[$0] == group }.sorted { key($0) < key($1) }
            order += run
            placed.formUnion(run)
        }
        normalize(order: order)
        return order == tabs.map(\.id) ? nil : order
    }
}
