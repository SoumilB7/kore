import AppKit
import Foundation
import HostClient
import LinkProtocol
import src

/// A box window while its box lays out its windows (S6): its order and groups come from the box,
/// and what the owner changes here is said to the box (`BoxLayoutPlan`), which every viewer
/// follows. While the box is away they aren't changed here (D7): a send still waits for it.
extension Workspace {
    /// The box's chats this window shows as tabs, with the box's ids for those tabs.
    private var boxChatTabs: [(tab: ChatTab, id: String)] {
        tabs.compactMap { tab in
            guard tab.agent == nil, let chat = (tab.chat?.services as? BoxChatServices)?.chatId else { return nil }
            return (tab, LayoutWindow.chatTab(chat))
        }
    }

    /// This window's layout as this Mac keeps it, for the switch's export.
    func boxLayoutWindow(editedAt: Int64) -> LayoutWindow? {
        guard let box else { return nil }
        let shown = boxChatTabs
        var made = LayoutWindow(folder: box.folder, chatIds: shown.compactMap { ($0.tab.chat?.services as? BoxChatServices)?.chatId }, editedAt: editedAt)
        made.order = shown.map(\.id)
        made.groups = tabGroups.groups.map { group in
            LayoutGroup(
                id: group.id.uuidString.lowercased(), name: group.name, color: group.color.rawValue, folded: group.folded,
                tabIds: shown.filter { tabGroups.member[$0.tab.id] == group.id }.map(\.id))
        }.filter { !$0.tabIds.isEmpty }
        made.open = true
        return made
    }

    /// The order and groups this Mac wants for the box's window.
    private func boxWanted(_ box: BoxBinding) -> BoxLayoutPlan.Wanted {
        let shown = boxChatTabs
        var member: [String: String] = [:]
        for (tab, id) in shown { if let group = tabGroups.member[tab.id] { member[id] = group.uuidString } }
        let groups = tabGroups.groups.map { group in
            BoxLayoutPlan.Group(
                key: group.id.uuidString, boxId: box.boxGroups[group.id], name: group.name, color: group.color.rawValue, folded: group.folded)
        }
        return .init(order: shown.map(\.id), member: member, groups: groups)
    }

    /// Whether the box lays out this window now.
    var boxLaysOut: Bool { box.map { BoxLayouts.active($0.alias) } ?? false }

    /// The box's order and groups here, unless this Mac's own change is still being said.
    func followBoxLayout() {
        guard let box, !isClosed, boxLaysOut, !box.syncing, let window = box.connection.window(of: box.folder) else { return }
        var ids: [String: UUID] = [:]
        for (key, id) in box.made { if let mine = UUID(uuidString: key) { ids[id] = mine } }
        for (mine, id) in box.boxGroups where ids[id] == nil { ids[id] = mine }
        var groups = TabGroups()
        var named: [UUID: String] = [:]
        for group in window.groups ?? [] {
            let id = ids[group.id] ?? BoxLayouts.uuid(group.id)
            groups.add(TabGroup(id: id, name: group.name, color: TabGroupColor(rawValue: group.color) ?? .grey, folded: group.folded))
            named[id] = group.id
        }
        box.boxGroups = named
        let byId = Dictionary(boxChatTabs.map { ($0.id, $0.tab) }, uniquingKeysWith: { a, _ in a })
        var inOrder = window.tabs.compactMap { byId[$0.id] }.makeIterator()
        let order = tabs.map { tab in byId.values.contains { $0 === tab } ? (inOrder.next() ?? tab) : tab }
        for tab in window.tabs {
            guard let mine = byId[tab.id], let group = tab.groupId else { continue }
            groups.set(mine.id, to: ids[group] ?? BoxLayouts.uuid(group))
        }
        if order.map(\.id) != tabs.map(\.id) { tabs = order }
        groups.normalize(order: tabs.map(\.id))
        if groups != tabGroups { tabGroups = groups }
    }

    /// Said to the box once a burst of changes has settled.
    func boxLayoutSoon() {
        guard let box, !box.layoutState.queued else { return }
        box.layoutState.queued = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { [weak self] in
            box.layoutState.queued = false
            self?.sayBoxLayout()
        }
    }

    /// This window's order and groups said to the box.
    func sayBoxLayout() {
        guard let box, boxLaysOut, !isClosed else { return }
        guard !box.syncing else {
            box.syncAgain = true
            return
        }
        let wanted = boxWanted(box)
        box.syncing = true
        Task { @MainActor [weak self] in
            var made = box.made
            _ = await BoxLayouts.of(box.connection).sync(folder: box.folder, wanted, made: &made)
            box.made = made
            box.syncing = false
            guard let self else { return }
            if box.syncAgain {
                box.syncAgain = false
                sayBoxLayout()
            } else {
                followBoxLayout()
            }
        }
    }

    /// A change to the order or groups that waits (D7): the box lays them out and it's away, or
    /// its switch is being made. Says so, once per change, unless it's the switch.
    func boxLayoutHeld() -> Bool {
        guard let box else { return false }
        if BoxLayouts.frozen(box.alias) { return true }
        guard boxLaysOut, !box.connection.isOnline else { return false }
        let line = BoxLayouts.awayLine(box.alias)
        Task { @MainActor [weak self] in await KoreAsk.tell(line, key: "box.layout.away", in: self?.window) }
        return true
    }
}

extension BoxBinding {
    /// What this window's tabs and groups are on the box: groups by this Mac's id and the box's.
    var boxGroups: [UUID: String] {
        get { layoutState.groups }
        set { layoutState.groups = newValue }
    }
    /// Groups this Mac had the box make, by this Mac's id for them.
    var made: [String: String] {
        get { layoutState.made }
        set { layoutState.made = newValue }
    }
    var syncing: Bool {
        get { layoutState.syncing }
        set { layoutState.syncing = newValue }
    }
    var syncAgain: Bool {
        get { layoutState.again }
        set { layoutState.again = newValue }
    }
}

/// A box window's side of its box's layout, kept with its binding.
final class BoxLayoutState {
    var groups: [UUID: String] = [:]
    var made: [String: String] = [:]
    var syncing = false
    var again = false
    var queued = false
}
