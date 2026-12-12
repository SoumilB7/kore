import AppKit
import Foundation
import KoreModel

package struct TabGroupEdit: Equatable, Hashable {
    package let id: UUID
    package let naming: Bool
    package var named = ""
}

extension Workspace {
    package func editGroup(_ id: UUID, naming: Bool = true) {
        guard tabGroups.group(id) != nil else { return }
        if let open = groupEdit, open.id == id, open.naming == naming { return }
        groupEdit = TabGroupEdit(id: id, naming: naming, named: tabGroups.group(id)?.name ?? "")
    }

    package var stripTabs: [ChatTab] {
        guard tabGroups.groups.contains(where: \.folded) else { return tabs }
        return tabs.filter { tab in tab.id == activeID || tabGroups.group(of: tab.id)?.folded != true }
    }

    package func members(of group: UUID) -> [ChatTab] { tabs.filter { tabGroups.member[$0.id] == group } }

    func newTabIndex(_ wanted: Int, from anchor: ChatTab? = nil) -> Int {
        tabGroups.newTabIndex(wanted, from: anchor?.id, order: tabs.map(\.id))
    }

    private func ordered(_ order: [UUID], with extra: ChatTab? = nil) -> [ChatTab] {
        let byId = Dictionary((tabs + [extra].compactMap { $0 }).map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        return order.compactMap { byId[$0] }
    }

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

    package func add(_ tab: ChatTab, to group: UUID) {
        guard tabGroups.group(group) != nil, tabGroups.member[tab.id] != group, !boxLayoutHeld(),
            let order = tabGroups.add(tab.id, to: group, order: tabs.map(\.id))
        else { return }
        tabs = ordered(order, with: tab)
        tabGroups.normalize(order: tabs.map(\.id))
    }

    package func removeFromGroup(_ tab: ChatTab) {
        guard tabGroups.member[tab.id] != nil, !boxLayoutHeld() else { return }
        let out = tabGroups.takeOut(tab.id, order: tabs.map(\.id))
        guard out.left else { return }
        if let order = out.order { tabs = ordered(order) }
        tabGroups.normalize(order: tabs.map(\.id))
    }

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

    package func toggleFold(_ group: UUID) {
        guard let folded = tabGroups.group(group)?.folded, !boxLayoutHeld() else { return }
        clearSelection()
        tabGroups.update(group) { $0.folded = !folded }
        UILog.event("tab-group", ["action": folded ? "unfolded" : "folded", "group": group.uuidString])
    }

    package func ungroup(_ group: UUID) {
        if boxLayoutHeld() { return }
        tabGroups.remove(group)
        UILog.event("tab-group", ["action": "ungrouped", "group": group.uuidString])
    }

    func newTab(in group: UUID) {
        newTab()
        tabGroups.update(group) { $0.folded = false }
        add(activeTab, to: group)
    }

    func busyCount(in group: UUID) -> Int {
        members(of: group).filter { $0.agent == nil && $0.chat?.isBusy == true }.count
    }

    package func closeGroup(_ group: UUID) {
        if boxLayoutHeld() { return }
        let closing = members(of: group)
        UILog.event("tab-group", ["action": "closed", "group": group.uuidString, "tabs": String(closing.count)])
        for tab in closing where tabs.contains(where: { $0 === tab }) { close(tab) }
        tabGroups.normalize(order: tabs.map(\.id))
    }

    func moveTab(_ tab: ChatTab, to index: Int, group: UUID?) {
        guard tabs.contains(where: { $0 === tab }), !boxLayoutHeld() else { return }
        keep(tab)
        guard let order = tabGroups.move(tab.id, to: index, group: group, order: tabs.map(\.id)) else { return }
        if order != tabs.map(\.id) { tabs = ordered(order) }
        tabGroups.normalize(order: tabs.map(\.id))
    }

    func moveGroup(_ group: UUID, to index: Int) {
        guard !boxLayoutHeld(), let order = tabGroups.moving(group, to: index, order: tabs.map(\.id)) else { return }
        if order != tabs.map(\.id) { tabs = ordered(order) }
        tabGroups.normalize(order: tabs.map(\.id))
    }
}

extension StoryID {
    package enum TabGroups {
        package static func chip(_ id: UUID) -> StoryID { StoryID(.tabs, "group.chip", key: id.uuidString) }
        package static func line(_ id: UUID) -> StoryID { StoryID(.tabs, "group.line", key: id.uuidString) }
        package static let target = StoryID(.tabs, "group.target")
        package static let popup = StoryID(.tabs, "group.popup")
        package static let name = popup.part(.field)
        package static func swatch(_ color: String) -> StoryID { StoryID(.tabs, "group.swatch", key: color) }
        package static let newTab = StoryID(.tabs, "group.newtab")
        package static let ungroup = StoryID(.tabs, "group.ungroup")
        package static let close = StoryID(.tabs, "group.close")
        package static let stopAndClose = close.part(.allow)
    }
}

@MainActor
enum TabGroupChipWidth {
    private static var cache: [String: CGFloat] = [:]
    private static let font = NSFont.systemFont(ofSize: 12, weight: .semibold)
    private static let countFont = NSFont.monospacedDigitSystemFont(ofSize: 12, weight: .medium)

    static func text(_ string: String, count: Bool = false) -> CGFloat {
        let key = (count ? "#" : "") + string
        if let width = cache[key] { return ceil(Zoom.pt(width)) }
        let width = ceil((string as NSString).size(withAttributes: [.font: count ? countFont : font]).width)
        if cache.count > 500 { cache.removeAll() }
        cache[key] = width
        return ceil(Zoom.pt(width))
    }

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
