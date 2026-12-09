import AppKit
import Foundation
import HostClient
import KoreModel
import LinkProtocol
import src

/// A box window while its box lays out its windows (S6): its order, groups and boards come from the box,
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

    /// The box's chats this window shows as tabs, and its boards, with the box's ids for those
    /// tabs (a board the box hasn't made yet by its own id).
    private func boxTabs(_ box: BoxBinding) -> [(tab: ChatTab, id: String)] {
        tabs.compactMap { tab in
            if tab.board != nil { return (tab, box.layoutState.boards[tab.id] ?? box.made[tab.id.uuidString] ?? tab.id.uuidString) }
            guard tab.agent == nil, let chat = Self.boxChatId(tab.chat) else { return nil }
            return (tab, LayoutWindow.chatTab(chat))
        }
    }

    static func boxChatId(_ chat: Chat?) -> String? { (chat?.services as? BoxChatServices)?.chatId }

    /// This window's layout as this Mac keeps it, for the switch's export.
    func boxLayoutWindow(editedAt: Int64) -> LayoutWindow? {
        guard let box else { return nil }
        let shown = boxChatTabs
        var made = LayoutWindow(folder: box.folder, chatIds: shown.compactMap { ($0.tab.chat?.services as? BoxChatServices)?.chatId }, editedAt: editedAt)
        made.order = shown.map(\.id)
        made.groups = tabGroups.groups.map { group in
            LayoutGroup(
                id: group.id.uuidString.lowercased(), name: group.name, color: group.color.rawValue, folded: group.folded,
                tabIds: shown.filter { tabGroups.member[$0.tab.id] == group.id }.map(\.id), madeBy: BoxLayouts.maker(group))
        }.filter { !$0.tabIds.isEmpty }
        made.open = true
        return made
    }

    /// The order and groups this Mac wants for the box's window.
    private func boxWanted(_ box: BoxBinding) -> BoxLayoutPlan.Wanted {
        let unplaced = box.layoutState.unplaced
        let shown = boxTabs(box).filter { $0.tab.board != nil || Self.boxChatId($0.tab.chat).map(unplaced.contains) != true }
        var member: [String: String] = [:]
        for (tab, id) in shown { if let group = tabGroups.member[tab.id] { member[id] = group.uuidString } }
        let groups = tabGroups.groups.map { group in
            BoxLayoutPlan.Group(
                key: group.id.uuidString, boxId: box.boxGroups[group.id], name: group.name, color: group.color.rawValue, folded: group.folded)
        }
        let state = box.layoutState
        let boards = tabs.compactMap { tab -> BoxLayoutPlan.Board? in
            guard let model = tab.board else { return nil }
            let id = state.boards[tab.id]
            return .init(key: tab.id.uuidString, boxId: id, sections: Self.wantedSections(model, state), seen: id.flatMap { state.seen[$0] } ?? [])
        }
        return .init(order: shown.map(\.id), member: member, groups: groups, boards: boards)
    }

    private static func wantedSections(_ model: BoardModel, _ state: BoxLayoutState) -> [BoxLayoutPlan.Section] {
        model.board.sections.map { section in
            .init(key: section.id.uuidString, boxId: state.sections[section.id], name: section.name, chatIds: section.tiles.compactMap { boxChatId(model.chats[$0.id]) })
        }
    }

    /// Whether the box lays out this window now.
    var boxLaysOut: Bool { box.map { BoxLayouts.active($0.alias) } ?? false }

    /// The box's order and groups here, unless this Mac's own change is still being said.
    func followBoxLayout() {
        guard let box, !isClosed, boxLaysOut, !box.syncing, let window = box.connection.window(of: box.folder) else { return }
        box.layoutState.following = true
        defer { box.layoutState.following = false }
        followBoxBoards(window, box)
        var ids: [String: UUID] = [:]
        for (key, id) in box.made { if let mine = UUID(uuidString: key) { ids[id] = mine } }
        for (mine, id) in box.boxGroups where ids[id] == nil { ids[id] = mine }
        var groups = TabGroups()
        var named: [UUID: String] = [:]
        for group in window.groups ?? [] {
            let id = ids[group.id] ?? BoxLayouts.uuid(group.id)
            groups.add(TabGroup(id: id, name: group.name, color: TabGroupColor(rawValue: group.color) ?? .grey, folded: group.folded, madeBy: group.madeBy))
            named[id] = group.id
        }
        box.boxGroups = named
        let byId = Dictionary(boxTabs(box).map { ($0.id, $0.tab) }, uniquingKeysWith: { a, _ in a })
        var inOrder = window.tabs.compactMap { byId[$0.id] }.makeIterator()
        let order = tabs.map { tab in byId.values.contains { $0 === tab } ? (inOrder.next() ?? tab) : tab }
        for tab in window.tabs {
            guard let mine = byId[tab.id], let group = tab.groupId else { continue }
            groups.set(mine.id, to: ids[group] ?? BoxLayouts.uuid(group))
        }
        if order.map(\.id) != tabs.map(\.id) { tabs = order }
        groups.normalize(order: tabs.map(\.id))
        if groups != tabGroups { tabGroups = groups }
        box.layoutState.unplaced = []
    }

    /// The box's boards here: each its tab, its sections and their chats, the box's way. A board
    /// closed here stays away while the box's is empty (the box keeps its boards).
    private func followBoxBoards(_ window: LinkWindow, _ box: BoxBinding) {
        let state = box.layoutState
        let there = window.tabs.compactMap { tab in tab.board.map { (id: tab.id, title: tab.title, board: $0) } }
        for board in there where board.board.sections.contains(where: { !$0.chatIds.isEmpty }) { state.closedBoards.remove(board.id) }
        let shown = there.filter { !state.closedBoards.contains($0.id) }
        for tab in tabs where tab.board != nil && state.boards[tab.id] == nil {
            if let id = box.made[tab.id.uuidString] { state.boards[tab.id] = id }
        }
        for tab in tabs where tab.board != nil {
            guard let id = state.boards[tab.id], !shown.contains(where: { $0.id == id }) else { continue }
            close(tab, remember: false)
        }
        for board in shown {
            let tab = tabs.first { state.boards[$0.id] == board.id } ?? boxBoardTab(board.title, id: board.id, board.board, state)
            if let model = tab.board { followBoxBoard(model, on: tab, board.board, box) }
            state.seen[board.id] = Set(board.board.sections.map(\.id))
        }
    }

    /// A tab for a board of the box's, with its sections (their chats come after).
    private func boxBoardTab(_ title: String, id: String, _ there: LinkTab.Board, _ state: BoxLayoutState) -> ChatTab {
        let sections = there.sections.map { section -> BoardSection in
            let made = BoardSection(name: section.name)
            state.sections[made.id] = section.id
            return made
        }
        var board = Board(name: title.isEmpty ? "Board" : title)
        if let first = sections.first { board.root = .leaf(first) }
        for section in sections.dropFirst() { board.addSection(at: .right, section) }
        let tab = ChatTab()
        tab.board = BoardModel(BoardHistory(board))
        bindBoard(tab)
        state.boards[tab.id] = id
        if tabs.count == 1, tabs[0].isEmpty { tabs = [tab] } else { tabs.append(tab) }
        return tab
    }

    /// One board's sections and chats as the box has them.
    private func followBoxBoard(_ model: BoardModel, on tab: ChatTab, _ there: LinkTab.Board, _ box: BoxBinding) {
        let state = box.layoutState
        let wanted = BoxLayoutPlan.Board(key: tab.id.uuidString, boxId: state.boards[tab.id], sections: Self.wantedSections(model, state), seen: state.seen[state.boards[tab.id] ?? ""] ?? [])
        for (key, id) in BoxLayoutPlan.sections(wanted, box: there, made: box.made) { if let mine = UUID(uuidString: key) { state.sections[mine] = id } }
        let ids = Set(there.sections.map(\.id))
        for section in model.board.sections {
            guard let id = state.sections[section.id], !ids.contains(id) else { continue }
            state.sections[section.id] = nil
            returnToStrip(model.edit { $0.removeSection(section.id) }, after: tab)
        }
        var mine: [String: UUID] = [:]
        for section in model.board.sections { if let id = state.sections[section.id] { mine[id] = section.id } }
        for section in there.sections {
            guard let id = mine[section.id] else {
                let new = BoardSection(name: section.name)
                model.edit { $0.addSection(at: .right, new) }
                state.sections[new.id] = section.id
                mine[section.id] = new.id
                continue
            }
            if !section.name.isEmpty, model.board.section(id)?.name != section.name { model.edit { $0.rename(id, to: section.name) } }
        }
        // Chats on it that the box has elsewhere: back to tabs (another board of the box's takes
        // its own from there).
        let on = Set(there.sections.flatMap(\.chatIds))
        for tile in model.board.tiles {
            guard let chat = model.chats[tile.id], let id = Self.boxChatId(chat), !on.contains(id) else { continue }
            detach(tile.id, from: tab, select: false)
        }
        for section in there.sections {
            guard let target = mine[section.id] else { continue }
            for chatId in section.chatIds {
                if let tile = model.board.section(target)?.tiles.first(where: { Self.boxChatId(model.chats[$0.id]) == chatId }), model.chats[tile.id] != nil { continue }
                for other in boardTabs {
                    guard let board = other.board, let tile = board.board.tiles.first(where: { Self.boxChatId(board.chats[$0.id]) == chatId }) else { continue }
                    detach(tile.id, from: other, select: false)
                }
                guard let strip = tabs.first(where: { $0.agent == nil && Self.boxChatId($0.chat) == chatId }) else { continue }
                attach(strip, to: tab, section: target)
            }
        }
    }

    /// Said to the box once a burst of changes has settled.
    func boxLayoutSoon() {
        guard let box, !box.layoutState.queued, !box.layoutState.following else { return }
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

    /// A board change that waits (D7), unless it's the box's own being followed here.
    func boxBoardHeld() -> Bool {
        guard box?.layoutState.following != true else { return false }
        return boxLayoutHeld()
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
    var following = false
    /// Box chats given a tab here that the box's layout hasn't placed yet.
    var unplaced: Set<String> = []
    /// Boards by this Mac's tab id, sections by this Mac's id, and the sections each of the box's
    /// boards had when shown here.
    var boards: [UUID: String] = [:]
    var sections: [UUID: String] = [:]
    var seen: [String: Set<String>] = [:]
    /// The box's boards closed here.
    var closedBoards: Set<String> = []
}
