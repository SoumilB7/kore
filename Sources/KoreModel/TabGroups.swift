import Foundation

/// Browser-style tab groups (z-docs/design/tab-groups.html): a chip in the strip, then its tabs
/// with a line of its colour under them. A click on the chip folds the group to the chip alone.
package struct TabGroup: Identifiable, Equatable, Codable {
    package let id: UUID
    package var name: String
    package var color: TabGroupColor
    package var folded: Bool
    /// The chat whose agent made it (its id), or nil for the user's own. Arsenal leaves the user's
    /// groups as they are unless the user asked for it in that chat (`arsenalArrange`).
    package var madeBy: String?

    package init(id: UUID = UUID(), name: String = "", color: TabGroupColor, folded: Bool = false, madeBy: String? = nil) {
        self.id = id
        self.name = name
        self.color = color
        self.folded = folded
        self.madeBy = madeBy
    }
}

/// Eight colours of one lightness, tuned on the window's ground; the order new groups take them.
package enum TabGroupColor: String, Codable, CaseIterable {
    case blue, teal, green, sand, orange, rose, violet, grey
}

/// A window's groups and which tab is in which. A group's tabs always sit side by side in the
/// strip; a group with no tabs left is gone.
package struct TabGroups: Equatable {
    package private(set) var groups: [TabGroup] = []
    /// Tab id → its group's id.
    package private(set) var member: [UUID: UUID] = [:]

    package init() {}

    package var isEmpty: Bool { groups.isEmpty }

    package func group(_ id: UUID?) -> TabGroup? {
        guard let id else { return nil }
        return groups.first { $0.id == id }
    }

    package func group(of tab: UUID) -> TabGroup? { group(member[tab]) }

    /// The first colour no group in the window has, else round again.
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

    /// Kept true to the tabs: members that left are dropped, a group's tabs past its first run
    /// leave it, and a group with no tabs goes. Never moves a tab.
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

// MARK: - Placing tabs

/// Where tabs go among a window's tabs (`order`, their ids in the strip's order) so a group stays
/// whole. Each answers the new order; the window puts its tabs in it, then `normalize`s.
extension TabGroups {
    /// Where a new tab goes (owner, 0.3.10): at `wanted`, but a group stays whole. Opened from a
    /// tab in a group (`anchor`: a file from the explorer, Go to File or a link, a new chat, a
    /// fork), right after that group's last member, outside it; at a place inside a group (between
    /// two of its tabs), right after that group. Its members keep their order, fold and chats.
    package func newTabIndex(_ wanted: Int, from anchor: UUID?, order: [UUID]) -> Int {
        let wanted = min(max(wanted, 0), order.count)
        let group = anchor.flatMap { member[$0] }
            ?? (wanted > 0 && wanted < order.count ? member[order[wanted - 1]].flatMap { group in
                member[order[wanted]] == group ? group : nil
            } : nil)
        guard let group, let last = order.lastIndex(where: { member[$0] == group }) else { return wanted }
        return last + 1
    }

    /// A tab held on another and dropped: they're grouped, the held one after the other. Onto a
    /// tab already in a group, it joins that group. The new order, the group, and the group when
    /// it's a new one.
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

    /// Into a group, after its last tab: the new order, or nil when it's no group or the tab is
    /// in it already.
    package mutating func add(_ tab: UUID, to group: UUID, order: [UUID]) -> [UUID]? {
        guard self.group(group) != nil, member[tab] != group else { return nil }
        var order = order
        order.removeAll { $0 == tab }
        let last = order.lastIndex { member[$0] == group } ?? order.count - 1
        order.insert(tab, at: min(last + 1, order.count))
        set(tab, to: group)
        return order
    }

    /// Out of its group, to just past the group's end (or where it is, at either end). `left`:
    /// it was in one; `order`: the new order when the tab moved.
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

    /// A tab dropped at `index` among the tabs, in `group` or none: a drag decides by where it
    /// was let go, not by its neighbours. Kept true: a tab in a group lands inside its run, and
    /// one in none never inside another group's. Nil when the tab isn't among them.
    package mutating func move(_ tab: UUID, to index: Int, group: UUID?, order: [UUID]) -> [UUID]? {
        guard let from = order.firstIndex(of: tab) else { return nil }
        var order = order
        order.remove(at: from)
        var at = min(max(index, 0), order.count)
        if let group, self.group(group) != nil {
            let run = order.indices.filter { member[order[$0]] == group }
            if let first = run.first, let last = run.last { at = min(max(at, first), last + 1) }
        } else if at > 0, at < order.count, let left = member[order[at - 1]], member[order[at]] == left {
            // Inside another group's run: to just past it.
            at = (order.lastIndex { member[$0] == left } ?? at - 1) + 1
        }
        order.insert(tab, at: at)
        // The group first: the new order is checked against it.
        set(tab, to: group.flatMap { self.group($0)?.id })
        return order
    }

    /// The whole group, its chip dragged: its tabs together at `index` among the others (the
    /// tabs with the group's taken out), never inside another group. Nil when it has no tabs.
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

    /// The user's rename or recolour: a group a chat made is the user's from then on.
    /// Where a tab an agent opened goes in `order` without it (`rest`): just after the caller's
    /// tab `own` (after its group, when it's in one), past the tabs and groups the caller opened
    /// there already: groups it made (`madeByCaller` on a group's maker key), whole, and its
    /// ungrouped helpers (`helper`). nil: the caller's tab isn't in `rest`.
    package func settleIndex(after own: UUID, rest: [UUID], madeByCaller: (String) -> Bool, helper: (UUID) -> Bool) -> Int? {
        guard var at = rest.firstIndex(of: own) else { return nil }
        // Past the caller's own group.
        if let group = member[own] {
            at = (rest.lastIndex { member[$0] == group } ?? at)
        }
        at += 1
        // Past what it opened there already: its tabs, and its groups whole.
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

// MARK: - A box window's groups

/// A box window's groups, kept on this Mac: the box keeps its folder's tabs, so its chats are
/// matched by their box ids, as they come (with the window, or listed later).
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
    /// In the strip's order.
    package var members: [Member] = []

    package var isEmpty: Bool { members.isEmpty }

    /// The window's groups now, plus those kept for chats it doesn't show yet (`waiting`).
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
    /// Kept groups taken up by the tabs whose chats they name, once each (`taken`): the group
    /// comes back if it's gone, and its tabs sit together where its first one is, in their kept
    /// order. The tabs' new order when it changes.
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
