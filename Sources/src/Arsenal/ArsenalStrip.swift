import Foundation

/// A window's tabs as Arsenal keeps them tidy, by the Mac's rules (`Workspace`'s tab groups and
/// `ArsenalTabs`), for a window the box lays out (0.3.14 S6; F20): its tabs in order, each in at
/// most one group, a group's tabs side by side. A group a chat made has its key (`madeBy`); the
/// user's (none) keep their tabs, name and place unless the user asked for it in that chat.
package struct ArsenalStrip: Equatable, Sendable {
    package struct Group: Equatable, Sendable {
        package var id: String
        package var name: String
        package var color: String
        package var folded: Bool
        package var madeBy: String?

        package init(id: String, name: String, color: String, folded: Bool = false, madeBy: String? = nil) {
            self.id = id
            self.name = name
            self.color = color
            self.folded = folded
            self.madeBy = madeBy
        }
    }

    /// `kore_arrange`'s ask, as the Mac's `ArsenalArrange`.
    package struct Ask: Equatable, Sendable {
        package var tabs: [String] = []
        /// A group's name or `@<tab id>`; "" takes the tabs out of their groups.
        package var group: String?
        package var to: String?
        package var fold: Bool?
        package var name: String?
        package var ungroup = false
        package var show = false
        package var asked = false

        package init(
            tabs: [String] = [], group: String? = nil, to: String? = nil, fold: Bool? = nil, name: String? = nil, ungroup: Bool = false, show: Bool = false,
            asked: Bool = false
        ) {
            (self.tabs, self.group, self.to, self.fold, self.name) = (tabs, group, to, fold, name)
            (self.ungroup, self.show, self.asked) = (ungroup, show, asked)
        }
    }

    /// A group's colours, as a Mac's tab groups have them (`TabGroupColor`).
    package static let colors = ["blue", "teal", "green", "sand", "orange", "rose", "violet", "grey"]
    package static let tabsMax = 64
    package static let nameMax = 60

    package var tabs: [String]
    package var groups: [Group]
    package var member: [String: String]
    /// The tab in front.
    package var front: String?
    /// Each tab's id as an agent names it (a chat's short id), and a chat tab's full chat id.
    package var names: [String: String]
    package var ids: [String: String]

    package init(tabs: [String], groups: [Group] = [], member: [String: String] = [:], front: String? = nil, names: [String: String] = [:], ids: [String: String] = [:]) {
        (self.tabs, self.groups, self.member, self.front, self.names, self.ids) = (tabs, groups, member, front, names, ids)
    }

    // MARK: Lookups

    package func name(_ tab: String) -> String { names[tab] ?? tab }

    package func group(_ id: String) -> Group? { groups.first { $0.id == id } }

    package func group(of tab: String) -> Group? { member[tab].flatMap { id in groups.first { $0.id == id } } }

    package func members(of group: String) -> [String] { tabs.filter { member[$0] == group } }

    /// A group's name for an agent: its own, or `@` and its first tab's id.
    package func groupName(_ group: Group) -> String { group.name.isEmpty ? "@" + (members(of: group.id).first.map(name) ?? "") : group.name }

    /// The tab a ref names: a chat's short or full id, or a tab's id.
    package func tab(_ ref: String) -> String? {
        let ref = ref.trimmingCharacters(in: .whitespaces).lowercased()
        guard !ref.isEmpty else { return nil }
        return tabs.first { ids[$0]?.lowercased() == ref || name($0).lowercased() == ref }
    }

    /// The group a name names (any case), or `@<tab id>` that tab's.
    package func group(named ref: String) -> Group? {
        let ref = ref.trimmingCharacters(in: .whitespaces)
        if ref.hasPrefix("@") { return tab(String(ref.dropFirst())).flatMap { group(of: $0) } }
        return groups.first { $0.name.lowercased() == ref.lowercased() }
    }

    func nextColor() -> String {
        let used = Set(groups.map(\.color))
        return Self.colors.first { !used.contains($0) } ?? Self.colors[groups.count % Self.colors.count]
    }

    private mutating func update(_ id: String, _ change: (inout Group) -> Void) {
        if let i = groups.firstIndex(where: { $0.id == id }) { change(&groups[i]) }
    }

    // MARK: The strip's rules (`TabGroups`)

    /// Kept true to the tabs: members that left are dropped, a group's tabs past its first run
    /// leave it, and a group with no tabs goes. Never moves a tab.
    package mutating func normalize() {
        let present = Set(tabs)
        let known = Set(groups.map(\.id))
        member = member.filter { present.contains($0.key) && known.contains($0.value) }
        var finished: Set<String> = []
        var current: String?
        for id in tabs {
            let group = member[id]
            if group != current, let previous = current { finished.insert(previous) }
            if let group, finished.contains(group) {
                member[id] = nil
                current = nil
                continue
            }
            current = group
        }
        let used = Set(member.values)
        groups.removeAll { !used.contains($0.id) }
    }

    /// Into a group, after its last tab.
    package mutating func add(_ tab: String, to group: String) {
        guard self.group(group) != nil, member[tab] != group else { return }
        var order = tabs.filter { $0 != tab }
        let last = order.lastIndex { member[$0] == group } ?? order.count - 1
        order.insert(tab, at: min(last + 1, order.count))
        member[tab] = group
        tabs = order
        normalize()
    }

    /// Out of its group, to just past the group's end (or where it is, at either end).
    package mutating func removeFromGroup(_ tab: String) {
        guard let group = member[tab] else { return }
        let run = tabs.indices.filter { member[tabs[$0]] == group }
        member[tab] = nil
        if let index = tabs.firstIndex(of: tab), let first = run.first, let last = run.last, index > first, index < last {
            tabs.remove(at: index)
            tabs.insert(tab, at: last)
        }
        normalize()
    }

    /// The group's tabs stay where they are, without the group.
    package mutating func ungroup(_ group: String) {
        groups.removeAll { $0.id == group }
        member = member.filter { $0.value != group }
    }

    /// A tab dropped at `index` among the others, in `group` or none: a tab in a group lands
    /// inside its run, one in none never inside another group's.
    package mutating func moveTab(_ tab: String, to index: Int, group: String?) {
        guard let from = tabs.firstIndex(of: tab) else { return }
        var order = tabs
        order.remove(at: from)
        var at = min(max(index, 0), order.count)
        if let group, self.group(group) != nil {
            let run = order.indices.filter { member[order[$0]] == group }
            if let first = run.first, let last = run.last { at = min(max(at, first), last + 1) }
        } else if at > 0, at < order.count, let left = member[order[at - 1]], member[order[at]] == left {
            at = (order.lastIndex { member[$0] == left } ?? at - 1) + 1
        }
        order.insert(tab, at: at)
        member[tab] = group.flatMap { self.group($0)?.id }
        tabs = order
        normalize()
    }

    /// The whole group at `index` among the others, never inside another group.
    package mutating func moveGroup(_ group: String, to index: Int) {
        let moving = members(of: group)
        guard !moving.isEmpty else { return }
        var order = tabs.filter { member[$0] != group }
        var at = min(max(index, 0), order.count)
        if at > 0, at < order.count, let left = member[order[at - 1]], member[order[at]] == left {
            at = (order.lastIndex { member[$0] == left } ?? at - 1) + 1
        }
        order.insert(contentsOf: moving, at: at)
        tabs = order
        normalize()
    }

    private mutating func make(_ name: String, with tab: String, by key: String, id: String) -> String {
        groups.append(Group(id: id, name: name, color: nextColor(), madeBy: key))
        if member[tab] != nil { removeFromGroup(tab) }
        member[tab] = id
        normalize()
        return id
    }

    // MARK: Arsenal

    private static let placeLine = "to is start, end, before:<tab or group> or after:<tab or group>."

    /// Why `place` isn't one of kore_arrange's places.
    package static func placeRefusal(_ place: String) -> String? {
        let lower = place.lowercased()
        if ["start", "end"].contains(lower) || lower.hasPrefix("before:") || lower.hasPrefix("after:") { return nil }
        return placeLine
    }

    private func ownedLine(_ group: Group) -> String {
        let name = group.name.isEmpty ? "That group" : "“\(group.name)”"
        return "\(name) is the user's group: change it only when the user asked for it in this chat (asked: true); folding or opening it needs no ask."
    }

    /// A tab an agent opened: where `to` says; else just after the caller's tab (after its group),
    /// past the tabs and groups it opened there already (`made`: a group's maker is the caller;
    /// `helper`: a tab's chat is its helper). A caller in another window: it stays where it
    /// opened. Why not, when `to` names nothing here.
    package mutating func settle(_ tab: String, to place: String?, caller: String?, made: (String) -> Bool, helper: (String) -> Bool) -> String? {
        guard tabs.contains(tab) else { return nil }
        if let place = place?.trimmingCharacters(in: .whitespaces), !place.isEmpty {
            if let refusal = Self.placeRefusal(place) { return refusal }
            return self.place(place, moving: [tab], group: nil)
        }
        guard let own = caller, own != tab else { return nil }
        let rest = tabs.filter { $0 != tab }
        guard var at = rest.firstIndex(of: own) else { return nil }
        if let group = member[own] { at = rest.lastIndex { member[$0] == group } ?? at }
        at += 1
        while at < rest.count {
            let next = rest[at]
            if let group = group(of: next), group.madeBy.map(made) == true {
                at = (rest.lastIndex { member[$0] == group.id } ?? at) + 1
            } else if member[next] == nil, helper(next) {
                at += 1
            } else {
                break
            }
        }
        moveTab(tab, to: at, group: nil)
        return nil
    }

    /// A tab an agent opened, put in the group `name` names (joined, or made by `key` as `id`). A
    /// user's group may take a tab: nothing of theirs moves. `front`: its group opens.
    package mutating func join(_ tab: String, group name: String, by key: String, front: Bool, id: String) -> Result<String, ArsenalRefusal> {
        guard tabs.contains(tab) else { return .failure(.init("Its tab isn't in this window.")) }
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !trimmed.hasPrefix("@") || group(named: trimmed) != nil, trimmed.count <= Self.nameMax else {
            return .failure(.init("A group's name: up to \(Self.nameMax) characters."))
        }
        if let from = group(of: tab), from.madeBy == nil, from.id != group(named: trimmed)?.id { return .failure(.init(ownedLine(from))) }
        let joined: String
        if let existing = group(named: trimmed) {
            joined = existing.id
            add(tab, to: joined)
        } else {
            joined = make(trimmed, with: tab, by: key, id: id)
        }
        if front { update(joined) { $0.folded = false } }
        return .success("In group “\(group(joined).map(groupName) ?? trimmed)”.")
    }

    /// `kore_arrange`, as the Mac's `arsenalArrange`: the tabs join or leave a group, then they
    /// (or else the group) move, the group folds, opens, is renamed or dissolved, and a tab is
    /// shown. `elsewhere`: a tab another window has. Answers with the strip's new order.
    package mutating func arrange(_ ask: Ask, by key: String, window: String, id: String, elsewhere: (String) -> Bool = { _ in false }) -> Result<String, ArsenalRefusal> {
        func no(_ line: String) -> Result<String, ArsenalRefusal> { .failure(.init(line)) }
        guard ask.tabs.count <= Self.tabsMax else { return no("\(Self.tabsMax) tabs at most.") }
        var moving: [String] = []
        for ref in ask.tabs {
            guard let tab = tab(ref) else {
                return no(elsewhere(ref.lowercased()) ? "\(ref) is in another window: tabs move only within this chat's window." : "No tab \(ref) in this window.")
            }
            if !moving.contains(tab) { moving.append(tab) }
        }
        let groupRef = ask.group?.trimmingCharacters(in: .whitespacesAndNewlines)
        let leaving = groupRef == ""
        var subject = groupRef.flatMap { $0.isEmpty ? nil : group(named: $0) }
        if let groupRef, !groupRef.isEmpty, subject == nil {
            if groupRef.hasPrefix("@") { return no("No group holds \(groupRef.dropFirst()).") }
            guard !moving.isEmpty else { return no("No group “\(groupRef)” in this window.") }
            guard groupRef.count <= Self.nameMax else { return no("A group's name: up to \(Self.nameMax) characters.") }
        }
        guard !moving.isEmpty || subject != nil else { return no("Name the tabs, or a group.") }
        if (ask.fold != nil || ask.name != nil || ask.ungroup) && subject == nil && (groupRef ?? "").isEmpty {
            return no("fold, name and ungroup act on a group: name it.")
        }
        let place = ask.to.map { $0.trimmingCharacters(in: .whitespaces) }
        if let place, let refusal = Self.placeRefusal(place) { return no(refusal) }
        if let name = ask.name {
            let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty, !trimmed.hasPrefix("@"), trimmed.count <= Self.nameMax else {
                return no("A group's name: up to \(Self.nameMax) characters, not starting with @.")
            }
            if let taken = group(named: trimmed), taken.id != subject?.id { return no("A group here is called “\(taken.name)” already.") }
        }

        // The user's groups: what of theirs would change.
        let owned = { (group: Group?) in group != nil && group?.madeBy == nil }
        if !ask.asked {
            let joining = subject?.id
            for tab in moving {
                let from = group(of: tab)
                // Leaving (or moving out of, or within) a user's group changes it; joining one doesn't.
                if owned(from), leaving || (joining != nil && joining != from?.id) || place != nil { return no(ownedLine(from!)) }
            }
            if let subject, owned(subject), ask.name != nil || ask.ungroup || (moving.isEmpty && place != nil) { return no(ownedLine(subject)) }
        }

        // 1. Into a group, or out of theirs.
        if leaving {
            for tab in moving { removeFromGroup(tab) }
        } else if let groupRef, !groupRef.isEmpty, !moving.isEmpty {
            if subject == nil { subject = group(make(groupRef, with: moving[0], by: key, id: id)) }
            if let group = subject?.id {
                for tab in moving where member[tab] != group { add(tab, to: group) }
            }
        }
        // 2. Its name, or its end.
        if let name = ask.name, let id = subject?.id { update(id) { $0.name = name.trimmingCharacters(in: .whitespacesAndNewlines) } }
        if ask.ungroup, let id = subject?.id {
            ungroup(id)
            subject = nil
        }
        // 3. Where they go.
        if let place, let refusal = self.place(place, moving: moving, group: moving.isEmpty ? subject?.id : nil) { return no(refusal) }
        // 4. Folded or open.
        if let fold = ask.fold, let id = subject?.id { update(id) { $0.folded = fold } }
        // 5. Shown: the tab out of a group a chat made (a user's opens), in front.
        if ask.show {
            if let tab = moving.first {
                if let group = group(of: tab) {
                    if group.madeBy != nil { removeFromGroup(tab) } else { update(group.id) { $0.folded = false } }
                }
                front = tab
            } else if let id = subject?.id, let first = members(of: id).first {
                update(id) { $0.folded = false }
                front = first
            }
        }
        return .success(orderLine(window))
    }

    /// The tabs (or else the group) moved to `place`; why not, when it names nothing here. A tab
    /// keeps its group beside one of its tabs, joins one it lands inside, else leaves its own.
    package mutating func place(_ place: String, moving: [String], group: String?) -> String? {
        let lower = place.lowercased()
        let leaving = Set(group.map(members) ?? moving)
        let rest = tabs.filter { !leaving.contains($0) }
        let at: Int
        switch lower {
        case "start": at = 0
        case "end": at = rest.count
        default:
            let after = lower.hasPrefix("after:")
            let ref = String(place.dropFirst(after ? 6 : 7)).trimmingCharacters(in: .whitespaces)
            if let anchor = ref.hasPrefix("@") ? nil : tab(ref) {
                guard let index = rest.firstIndex(of: anchor) else { return "Place them beside a tab that isn't moving." }
                at = after ? index + 1 : index
            } else if let target = self.group(named: ref), target.id != group {
                let run = rest.indices.filter { member[rest[$0]] == target.id }
                guard let first = run.first, let last = run.last else { return "Place them beside a tab that isn't moving." }
                at = after ? last + 1 : first
            } else {
                return "No tab or group \(ref) in this window."
            }
        }
        if let group {
            moveGroup(group, to: at)
            return nil
        }
        let before = at < rest.count ? rest[at] : nil
        for tab in moving {
            let order = tabs.filter { $0 != tab }
            let index = before.flatMap { order.firstIndex(of: $0) } ?? order.count
            let left = index > 0 ? member[order[index - 1]] : nil
            let right = index < order.count ? member[order[index]] : nil
            let own = member[tab]
            let lands: String? = own != nil && (left == own || right == own) ? own : (left != nil && left == right ? left : nil)
            moveTab(tab, to: index, group: lands)
        }
        return nil
    }

    /// The strip in one line: `[Group: a b]` a group's tabs, `…, folded` a folded one, `*` the tab
    /// in front.
    package func orderLine(_ window: String) -> String {
        var parts: [String] = []
        var index = 0
        let mark = { (tab: String) in (tab == self.front ? "*" : "") + self.name(tab) }
        while index < tabs.count {
            guard let group = group(of: tabs[index]) else {
                parts.append(mark(tabs[index]))
                index += 1
                continue
            }
            var run: [String] = []
            while index < tabs.count, member[tabs[index]] == group.id {
                run.append(mark(tabs[index]))
                index += 1
            }
            parts.append("[\(groupName(group))\(group.folded ? ", folded" : ""): \(run.joined(separator: " "))]")
        }
        return "\(window): " + parts.joined(separator: " ")
    }
}
