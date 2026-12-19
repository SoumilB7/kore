import AppKit
import Foundation
import HostClient
import KoreModel
import LinkProtocol
import src

extension Workspace {
    private var boxChatTabs: [(tab: ChatTab, id: String)] {
        tabs.compactMap { tab in
            guard tab.agent == nil, let chat = (tab.chat?.services as? BoxChatServices)?.chatId else { return nil }
            return (tab, LayoutWindow.chatTab(chat))
        }
    }

    private func boxTabs(_ box: BoxBinding) -> [(tab: ChatTab, id: String)] {
        tabs.compactMap { tab in
            if tab.board != nil { return (tab, box.layoutState.boards[tab.id] ?? box.made[tab.id.uuidString] ?? tab.id.uuidString) }
            guard tab.agent == nil, let chat = Self.boxChatId(tab.chat) else { return nil }
            return (tab, LayoutWindow.chatTab(chat))
        }
    }

    static func boxChatId(_ chat: Chat?) -> String? { (chat?.services as? BoxChatServices)?.chatId }

    static func boxChat(alias: String, id: String) -> Chat? {
        for workspace in boxWindows(alias) {
            for tab in workspace.tabs {
                for chat in [tab.chat] + (tab.board.map { Array($0.chats.values) } ?? []) {
                    if let chat, (chat.services as? BoxChatServices)?.chatId == id { return chat }
                }
            }
        }
        return nil
    }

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
            let boxId = state.sections[section.id]
            let mine = section.swatch?.rawValue
            let said: String?? = boxId.flatMap { state.swatches[$0] != mine ? .some(mine) : nil }
            return .init(
                key: section.id.uuidString, boxId: boxId, name: section.name, chatIds: section.tiles.compactMap { boxChatId(model.chats[$0.id]) }, swatch: said)
        }
    }

    var boxLaysOut: Bool { box.map { BoxLayouts.active($0.alias) } ?? false }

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

    private func boxBoardTab(_ title: String, id: String, _ there: LinkTab.Board, _ state: BoxLayoutState) -> ChatTab {
        let sections = there.sections.map { section -> BoardSection in
            let made = BoardSection(name: section.name, swatch: section.swatch.flatMap(Swatch.init(rawValue:)))
            state.sections[made.id] = section.id
            state.swatches[section.id] = section.swatch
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
            state.swatches[section.id] = section.swatch
            guard let id = mine[section.id] else {
                let new = BoardSection(name: section.name, swatch: section.swatch.flatMap(Swatch.init(rawValue:)))
                model.edit { $0.addSection(at: .right, new) }
                state.sections[new.id] = section.id
                mine[section.id] = new.id
                continue
            }
            if !section.name.isEmpty, model.board.section(id)?.name != section.name { model.edit { $0.rename(id, to: section.name) } }
            if model.board.section(id)?.swatch?.rawValue != section.swatch { model.edit { $0.setSwatch(id, section.swatch.flatMap(Swatch.init(rawValue:))) } }
        }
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

    func boxLayoutSoon() {
        guard let box, !box.layoutState.queued, !box.layoutState.following else { return }
        box.layoutState.queued = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { [weak self] in
            box.layoutState.queued = false
            self?.sayBoxLayout()
        }
    }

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

    func boxBoardHeld() -> Bool {
        guard box?.layoutState.following != true else { return false }
        return boxLayoutHeld()
    }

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
    var boxGroups: [UUID: String] {
        get { layoutState.groups }
        set { layoutState.groups = newValue }
    }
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

final class BoxLayoutState {
    var groups: [UUID: String] = [:]
    var made: [String: String] = [:]
    var syncing = false
    var again = false
    var queued = false
    var following = false
    var unplaced: Set<String> = []
    var boards: [UUID: String] = [:]
    var sections: [UUID: String] = [:]
    var swatches: [String: String] = [:]
    var seen: [String: Set<String>] = [:]
    var closedBoards: Set<String> = []
}
