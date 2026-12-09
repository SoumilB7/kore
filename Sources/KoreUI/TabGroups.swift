import AppKit
import Foundation
import KoreModel

/// A group's popup, open: which group, and whether its name field takes the keys, its name chosen
/// (a group just made, to be named; a right-click on the chip, to rename it by typing).
package struct TabGroupEdit: Equatable, Hashable {
    package let id: UUID
    package let naming: Bool
    /// The group's name as the popup opened: chosen in its field, so typing replaces it.
    package var named = ""
}

// MARK: - The workspace's group edits

extension Workspace {
    /// Opens the group's popup.
    package func editGroup(_ id: UUID, naming: Bool = true) {
        guard tabGroups.group(id) != nil else { return }
        // Already open so: the same popup, its name as it opened.
        if let open = groupEdit, open.id == id, open.naming == naming { return }
        groupEdit = TabGroupEdit(id: id, naming: naming, named: tabGroups.group(id)?.name ?? "")
    }

    /// The tabs the strip shows: a folded group's tabs aren't, but the open tab, while it's one
    /// of them, stays beside the chip until a switch away.
    package var stripTabs: [ChatTab] {
        guard tabGroups.groups.contains(where: \.folded) else { return tabs }
        return tabs.filter { tab in tab.id == activeID || tabGroups.group(of: tab.id)?.folded != true }
    }

    package func members(of group: UUID) -> [ChatTab] { tabs.filter { tabGroups.member[$0.id] == group } }

    /// Where a new tab goes (owner, 0.3.10): at `wanted`, but a group stays whole. Opened from a
    /// tab in a group (`from`: a file from the explorer, Go to File or a link, a new chat, a
    /// fork), right after that group's last member, outside it; at a place inside a group (between
    /// two of its tabs), right after that group. Its members keep their order, fold and chats.
    /// An Arsenal `group` puts the tab in afterwards (`add(_:to:)`); a drag places it itself.
    func newTabIndex(_ wanted: Int, from anchor: ChatTab? = nil) -> Int {
        tabGroups.newTabIndex(wanted, from: anchor?.id, order: tabs.map(\.id))
    }

    /// The tabs in `order` (their ids), `extra` among them for one not in the strip yet.
    private func ordered(_ order: [UUID], with extra: ChatTab? = nil) -> [ChatTab] {
        let byId = Dictionary((tabs + [extra].compactMap { $0 }).map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        return order.compactMap { byId[$0] }
    }

    /// A tab held on another and dropped: they're grouped, the held one after the other. Onto a
    /// tab already in a group, it joins that group. Returns the group when it's a new one.
    @discardableResult
    package func group(_ tab: ChatTab, onto target: ChatTab) -> UUID? {
        guard tab.id != target.id, tabs.contains(where: { $0 === tab }), tabs.contains(where: { $0 === target }), !boxLayoutHeld() else { return nil }
        keep(tab)
        let (order, group, made) = tabGroups.group(tab.id, onto: target.id, order: tabs.map(\.id))
        tabs = ordered(order)
        tabGroups.normalize(order: tabs.map(\.id))
        UILog.event("tab-group", ["action": made == nil ? "joined" : "made", "group": group.uuidString])
        return made
    }

    /// A tab's menu: a new group of that tab alone.
    @discardableResult
    package func newGroup(with tab: ChatTab) -> UUID {
        let new = TabGroup(color: tabGroups.nextColor())
        if boxLayoutHeld() { return new.id }
        tabGroups.add(new)
        if tabGroups.member[tab.id] != nil { removeFromGroup(tab) }
        tabGroups.set(tab.id, to: new.id)
        tabGroups.normalize(order: tabs.map(\.id))
        UILog.event("tab-group", ["action": "made", "group": new.id.uuidString])
        return new.id
    }

    /// Into a group, after its last tab.
    package func add(_ tab: ChatTab, to group: UUID) {
        guard tabGroups.group(group) != nil, tabGroups.member[tab.id] != group, !boxLayoutHeld(),
            let order = tabGroups.add(tab.id, to: group, order: tabs.map(\.id))
        else { return }
        tabs = ordered(order, with: tab)
        tabGroups.normalize(order: tabs.map(\.id))
    }

    /// Out of its group, to just past the group's end (or where it is, at either end).
    package func removeFromGroup(_ tab: ChatTab) {
        guard tabGroups.member[tab.id] != nil, !boxLayoutHeld() else { return }
        let out = tabGroups.takeOut(tab.id, order: tabs.map(\.id))
        guard out.left else { return }
        if let order = out.order { tabs = ordered(order) }
        tabGroups.normalize(order: tabs.map(\.id))
    }

    /// The user's rename: a group a chat made is the user's from then on.
    package func rename(group: UUID, to name: String) {
        if boxLayoutHeld() { return }
        tabGroups.rename(group, to: name.trimmingCharacters(in: .whitespacesAndNewlines))
        userTookOver(group: group)
    }

    package func recolor(group: UUID, _ color: TabGroupColor) {
        if boxLayoutHeld() { return }
        tabGroups.recolor(group, color)
        userTookOver(group: group)
    }

    /// The chip's click: folded to the chip, or open again.
    package func toggleFold(_ group: UUID) {
        guard let folded = tabGroups.group(group)?.folded, !boxLayoutHeld() else { return }
        // Picked tabs folded out of view would be acted on unseen: the picks go.
        clearSelection()
        tabGroups.update(group) { $0.folded = !folded }
        UILog.event("tab-group", ["action": folded ? "unfolded" : "folded", "group": group.uuidString])
    }

    /// The group's tabs stay where they are, without the chip or line.
    package func ungroup(_ group: UUID) {
        if boxLayoutHeld() { return }
        tabGroups.remove(group)
        UILog.event("tab-group", ["action": "ungrouped", "group": group.uuidString])
    }

    /// A new tab at the group's end, open.
    func newTab(in group: UUID) {
        newTab()
        tabGroups.update(group) { $0.folded = false }
        add(activeTab, to: group)
    }

    /// The group's chats working now: closing the group stops them.
    func busyCount(in group: UUID) -> Int {
        members(of: group).filter { $0.agent == nil && $0.chat?.isBusy == true }.count
    }

    /// Every tab in the group, closed at once, as each tab's own close does (chats to History,
    /// unsaved files asking). A running chat stops without its tab's own question: the group's
    /// popup asked once.
    package func closeGroup(_ group: UUID) {
        if boxLayoutHeld() { return }
        let closing = members(of: group)
        UILog.event("tab-group", ["action": "closed", "group": group.uuidString, "tabs": String(closing.count)])
        for tab in closing where tabs.contains(where: { $0 === tab }) { close(tab) }
        tabGroups.normalize(order: tabs.map(\.id))
    }

    /// A tab dropped at `index` among the tabs, in `group` or none: a drag decides by where it
    /// was let go, not by its neighbours. Kept true: a tab in a group lands inside its run, and
    /// one in none never inside another group's.
    func moveTab(_ tab: ChatTab, to index: Int, group: UUID?) {
        guard tabs.contains(where: { $0 === tab }), !boxLayoutHeld() else { return }
        keep(tab)
        guard let order = tabGroups.move(tab.id, to: index, group: group, order: tabs.map(\.id)) else { return }
        if order != tabs.map(\.id) { tabs = ordered(order) }
        tabGroups.normalize(order: tabs.map(\.id))
    }

    /// The whole group, its chip dragged: its tabs together at `index` among the others (the
    /// tabs with the group's taken out), never inside another group.
    func moveGroup(_ group: UUID, to index: Int) {
        guard !boxLayoutHeld(), let order = tabGroups.moving(group, to: index, order: tabs.map(\.id)) else { return }
        if order != tabs.map(\.id) { tabs = ordered(order) }
        tabGroups.normalize(order: tabs.map(\.id))
    }
}

extension StoryID {
    package enum TabGroups {
        /// A group's chip; a click folds or opens it.
        package static func chip(_ id: UUID) -> StoryID { StoryID(.tabs, "group.chip", key: id.uuidString) }
        /// The line under an open group's tabs.
        package static func line(_ id: UUID) -> StoryID { StoryID(.tabs, "group.line", key: id.uuidString) }
        /// The tab a held tab would group with, outlined.
        package static let target = StoryID(.tabs, "group.target")
        /// The group's popup, its name field, a colour, and its rows.
        package static let popup = StoryID(.tabs, "group.popup")
        package static let name = popup.part(.field)
        package static func swatch(_ color: String) -> StoryID { StoryID(.tabs, "group.swatch", key: color) }
        package static let newTab = StoryID(.tabs, "group.newtab")
        package static let ungroup = StoryID(.tabs, "group.ungroup")
        package static let close = StoryID(.tabs, "group.close")
        /// The close's question when a chat in the group is working: Stop and close.
        package static let stopAndClose = close.part(.allow)
    }
}

/// A chip's name width, measured once per name: the strip's arithmetic stays arithmetic.
@MainActor
enum TabGroupChipWidth {
    private static var cache: [String: CGFloat] = [:]
    private static let font = NSFont.systemFont(ofSize: 12, weight: .semibold)
    private static let countFont = NSFont.monospacedDigitSystemFont(ofSize: 12, weight: .medium)

    /// Measured at 100% once, then at the zoom (`Zoom.pt`).
    static func text(_ string: String, count: Bool = false) -> CGFloat {
        let key = (count ? "#" : "") + string
        if let width = cache[key] { return ceil(Zoom.pt(width)) }
        let width = ceil((string as NSString).size(withAttributes: [.font: count ? countFont : font]).width)
        if cache.count > 500 { cache.removeAll() }
        cache[key] = width
        return ceil(Zoom.pt(width))
    }

    /// The chip's width: its name (and a folded one's count and point), or its dot alone.
    static func of(_ group: TabGroup, count: Int, point: Bool, dotOnly: Bool) -> CGFloat {
        if dotOnly { return Size.TabGroup.dotChip }
        let pad = Size.TabGroup.chipPadding
        var width = 2 * pad
        if group.name.isEmpty { width += Size.TabGroup.dot } else { width += text(group.name) }
        if group.folded {
            width += Space.sm + text(String(count), count: true)
            if point { width += Space.sm + Size.TabGroup.point }
        }
        return min(Size.tabMaxWidth, max(Size.TabGroup.dotChip, width))
    }
}
