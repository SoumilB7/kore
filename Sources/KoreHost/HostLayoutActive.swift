import Foundation
import LinkProtocol

/// A box that lays out its windows (0.3.14 S6, after the switch; D3, D4 C): each window's tab
/// order, tab groups and boards are kept in `windows.json` and said in its `LinkWindow`, and every
/// viewer, a Mac or a phone alike, changes them with the same intents a Mac's own windows take
/// (`tab.move`, `group.*`, `board.*`, `window.reopen`). Before the switch these are refused, saying
/// each Mac lays out box windows.
extension HostDaemon {
    /// The box lays out its windows.
    var layoutActive: Bool { layoutStore.authority.mode == .active }

    /// Who lays out its windows, as snapshots and deltas say it.
    var layoutState: LayoutState {
        let authority = layoutStore.authority
        return LayoutState(
            mode: authority.mode.rawValue, generation: authority.generation, by: authority.by, refill: authority.refill,
            forgotten: layoutStore.layout.forgotten.flatMap { $0.isEmpty ? nil : $0 })
    }

    /// A window's tabs and groups as its layout keeps them: boards' chats in their sections, not
    /// as tabs; tabs in the layout's order, then any new since (its chats in their order, then its
    /// boards); each tab's group.
    static func arranged(_ kept: BoxLayout.Window, _ here: [HostChat]) -> ([LinkTab], [LinkGroup]?) {
        let open = Set(here.map(\.id))
        let boards = (kept.boards ?? []).map { board -> LayoutBoard in
            var board = board
            board.board.sections = board.board.sections.map { section in
                var section = section
                section.chatIds = section.chatIds.filter(open.contains)
                return section
            }
            return board
        }
        let onBoards = Set(boards.flatMap { $0.board.sections.flatMap(\.chatIds) })
        let ranked = Dictionary(kept.chatIds.enumerated().map { ($1, $0) }, uniquingKeysWith: { a, _ in a })
        let strip = here.filter { !onBoards.contains($0.id) }.enumerated()
            .sorted { (ranked[$0.element.id] ?? Int.max, $0.offset) < (ranked[$1.element.id] ?? Int.max, $1.offset) }.map(\.element)
        var byId: [String: LinkTab] = [:]
        var natural: [String] = []
        for hc in strip {
            let id = LayoutWindow.chatTab(hc.id)
            byId[id] = LinkTab(id: id, kind: .chat, title: hc.title, chatId: hc.id)
            natural.append(id)
        }
        for board in boards {
            byId[board.tabId] = LinkTab(id: board.tabId, kind: .board, title: board.title, board: board.board)
            natural.append(board.tabId)
        }
        let ordered = (kept.order ?? []).filter { byId[$0] != nil }
        let rest = natural.filter { !ordered.contains($0) }
        let groups = (kept.groups ?? []).map { group -> LayoutGroup in
            var group = group
            group.tabIds = group.tabIds.filter { byId[$0] != nil }
            return group
        }.filter { !$0.tabIds.isEmpty }
        let member = Dictionary(groups.flatMap { group in group.tabIds.map { ($0, group.id) } }, uniquingKeysWith: { a, _ in a })
        let tabs = (ordered + rest).compactMap { id -> LinkTab? in
            guard var tab = byId[id] else { return nil }
            tab.groupId = member[id]
            return tab
        }
        return (tabs, groups.isEmpty ? nil : groups.map(\.link))
    }

    /// The window's layout entry as its viewers see it now (its tabs in their order).
    func shownLayout(_ windowId: String) -> (folder: String, window: LinkWindow, kept: BoxLayout.Window)? {
        guard let folder = folder(windowId: windowId), let window = windows.first(where: { $0.id == windowId }) else { return nil }
        let kept = layoutStore.layout.windows.first { $0.id == windowId }
            ?? BoxLayout.Window(id: windowId, folder: folder, chatIds: window.tabs.compactMap(\.chatId), editedAt: 0)
        return (folder, window, kept)
    }

    /// A tab's window, by the tab's id.
    private func windowOf(tab tabId: String) -> String? { windows.first { $0.tabs.contains { $0.id == tabId } }?.id }

    /// A board's window, by the board's tab id.
    private func windowOf(board tabId: String) -> String? {
        layoutStore.layout.windows.first { ($0.boards ?? []).contains { $0.tabId == tabId } }?.id
    }

    /// One change to a window's layout: made on the box now (`byBox`, `editedAt`), kept, and said.
    func edit(_ windowId: String, _ change: (inout BoxLayout.Window, LinkWindow) -> Void) {
        guard let (_, window, kept) = shownLayout(windowId) else { return }
        var next = kept
        // The order as shown, so a change keeps every other tab where it was.
        next.order = window.tabs.map(\.id)
        next.chatIds = window.tabs.compactMap(\.chatId)
        change(&next, window)
        next.prune(alive: Set(chats.map(\.id)))
        next.editedAt = layoutStore.now()
        next.byBox = true
        layoutStore.change { layout in
            if let i = layout.windows.firstIndex(where: { $0.id == windowId }) { layout.windows[i] = next } else { layout.windows.append(next) }
        }
        broadcast(windows: true, chats: [])
    }

    static func short() -> String { String(UUID().uuidString.lowercased().prefix(8)) }

    /// `tab.move`, `group.*`, `board.*`, `window.reopen` on a box window. Refused before the switch.
    func layoutIntent(_ kind: LayoutIntent, _ args: ControlArgs, id: String) -> LinkMessage.Result {
        func fail(_ code: ResultCode, _ message: String) -> LinkMessage.Result { .init(id: id, ok: false, code: code, message: message) }
        guard layoutActive else { return fail(.invalid, LayoutResult.notYet) }
        switch kind {
        case .windowReopen:
            guard let folder = config.closed?.last else { return fail(.busy, "No closed window to reopen.") }
            setClosed(folder, false)
            return .init(id: id, ok: true, windowId: Self.windowID(folder))
        case .tabMove:
            guard let tabId = args.tabId, let windowId = windowOf(tab: tabId) else { return fail(.goneTab, "That tab is gone.") }
            edit(windowId) { kept, window in
                var order = window.tabs.map(\.id)
                order.removeAll { $0 == tabId }
                order.insert(tabId, at: min(max(args.index ?? 0, 0), order.count))
                kept.order = order
                Self.keepRuns(&kept, moved: tabId)
            }
            userTookOver(windowId, tabs: [tabId])
            return .init(id: id, ok: true)
        case .groupSet:
            guard let tabId = args.tabId, let windowId = windowOf(tab: tabId) else { return fail(.goneTab, "That tab is gone.") }
            if let group = args.groupId, group != "new", !(layoutStore.layout.windows.first { $0.id == windowId }?.groups ?? []).contains(where: { $0.id == group }) {
                return fail(.goneGroup, "That group is gone.")
            }
            var made: String?
            edit(windowId) { kept, _ in
                let left = kept.groups?.first { $0.tabIds.contains(tabId) }
                var groups = (kept.groups ?? []).map { group in
                    var group = group
                    group.tabIds.removeAll { $0 == tabId }
                    return group
                }
                switch args.groupId {
                case nil:
                    // Out of its group, after the group's last tab.
                    if let left {
                        var order = (kept.order ?? []).filter { $0 != tabId }
                        let last = order.lastIndex { left.tabIds.contains($0) } ?? (order.count - 1)
                        order.insert(tabId, at: min(last + 1, order.count))
                        kept.order = order
                    }
                case "new":
                    let used = Set(groups.map(\.color))
                    let color = LayoutGroup.colors.first { !used.contains($0) } ?? LayoutGroup.colors[groups.count % LayoutGroup.colors.count]
                    let new = LayoutGroup(id: "g_" + Self.short(), name: "", color: color, tabIds: [tabId])
                    made = new.id
                    groups.append(new)
                case let group?:
                    if let i = groups.firstIndex(where: { $0.id == group }) {
                        groups[i].tabIds.append(tabId)
                        // After its last tab.
                        var order = (kept.order ?? []).filter { $0 != tabId }
                        let last = order.lastIndex { groups[i].tabIds.contains($0) } ?? (order.count - 1)
                        order.insert(tabId, at: min(last + 1, order.count))
                        kept.order = order
                    }
                }
                kept.groups = groups
            }
            userTookOver(windowId, tabs: [tabId])
            HostJournal.note("layout group", ["tab": tabId, "group": made ?? args.groupId ?? "none"])
            return .init(id: id, ok: true, tabId: made)
        case .groupEdit, .groupUngroup, .groupClose:
            guard let groupId = args.groupId,
                let window = layoutStore.layout.windows.first(where: { ($0.groups ?? []).contains { $0.id == groupId } }),
                let group = window.groups?.first(where: { $0.id == groupId })
            else { return fail(.goneGroup, "That group is gone.") }
            if kind == .groupEdit, let color = args.color, !LayoutGroup.colors.contains(color) { return fail(.invalid, "No such colour.") }
            if kind == .groupClose {
                let members = chats.filter { group.tabIds.contains(LayoutWindow.chatTab($0.id)) }
                if args.force != true, members.contains(where: \.running) {
                    return fail(.confirmClose, "A chat in it is working; closing stops it. Send again with force.")
                }
                for hc in members { close(hc, prune: false) }
                pruneClosed()
            }
            edit(window.id) { kept, _ in
                guard let i = kept.groups?.firstIndex(where: { $0.id == groupId }) else { return }
                if kind == .groupEdit {
                    if let name = args.name { kept.groups?[i].name = String(name.prefix(LinkPolicy.maxTitle)) }
                    if let color = args.color { kept.groups?[i].color = color }
                    // Renamed or recoloured by the user: theirs from then on.
                    if args.name != nil || args.color != nil { kept.groups?[i].madeBy = nil }
                    if let folded = args.folded { kept.groups?[i].folded = folded }
                } else {
                    kept.groups?.remove(at: i)
                }
            }
            if kind == .groupEdit, args.name != nil || args.color != nil { userTookOver(window.id, group: groupId) }
            if kind != .groupEdit {
                // A deleted group is the box's tombstone: no import brings it back.
                layoutStore.change { $0.deletedGroups = Array(Set(($0.deletedGroups ?? []) + [groupId])).sorted() }
            }
            return .init(id: id, ok: true)
        case .boardNew:
            guard let windowId = args.windowId, folder(windowId: windowId) != nil else { return fail(.goneWindow, "That window isn't on this box any more.") }
            let board = LayoutBoard(tabId: "b_" + Self.short(), title: "Board", board: .init(sections: [.init(id: "s_" + Self.short(), name: "", chatIds: [])]))
            edit(windowId) { kept, _ in
                kept.boards = (kept.boards ?? []) + [board]
                kept.order = (kept.order ?? []) + [board.tabId]
            }
            return .init(id: id, ok: true, windowId: windowId, tabId: board.tabId)
        case .board(let op):
            guard let boardTab = args.boardTabId, let windowId = windowOf(board: boardTab) else { return fail(.goneTab, "That board isn't open any more.") }
            let window = windows.first { $0.id == windowId }
            if op == .attach {
                guard let chatId = args.chatId, window?.tabs.contains(where: { $0.chatId == chatId }) == true else {
                    return fail(.goneChat, "That chat isn't a tab in this window.")
                }
            }
            if op == .detach {
                let on = window?.tabs.first { $0.id == boardTab }?.board?.sections.contains { $0.chatIds.contains(args.chatId ?? "") } == true
                guard on else { return fail(.goneChat, "That chat isn't on that board.") }
            }
            if op == .section {
                let has = window?.tabs.first { $0.id == boardTab }?.board?.sections.contains { $0.id == args.sectionId } == true
                guard has else { return fail(.goneTab, "That board or section is gone.") }
            }
            edit(windowId) { kept, _ in Self.board(&kept, op, boardTab, args) }
            return .init(id: id, ok: true)
        }
    }

    /// One board change: a chat onto a section (a new one for "new", the first when none named),
    /// off it to a tab after the board, a section renamed or removed (its chats to its
    /// neighbour, or back to tabs when it's the only one), or the board closed (its chats back to
    /// tabs where it was, as a Mac's).
    static func board(_ kept: inout BoxLayout.Window, _ op: LayoutIntent.Board, _ boardTab: String, _ args: ControlArgs) {
        guard let b = kept.boards?.firstIndex(where: { $0.tabId == boardTab }), var board = kept.boards?[b] else { return }
        var order = kept.order ?? []
        func toTabs(_ ids: [String]) {
            let at = (order.firstIndex(of: boardTab) ?? (order.count - 1)) + 1
            order.insert(contentsOf: ids.map(LayoutWindow.chatTab), at: min(at, order.count))
        }
        switch op {
        case .close:
            let moving = board.board.sections.flatMap(\.chatIds)
            let at = order.firstIndex(of: boardTab) ?? order.count
            order.removeAll { $0 == boardTab }
            order.insert(contentsOf: moving.map(LayoutWindow.chatTab), at: min(at, order.count))
            kept.boards?.remove(at: b)
            kept.chatIds += moving
            kept.order = order
            return
        case .attach:
            guard let chatId = args.chatId else { return }
            // Off any other board of the window first.
            var boards = kept.boards ?? []
            for i in boards.indices {
                for s in boards[i].board.sections.indices { boards[i].board.sections[s].chatIds.removeAll { $0 == chatId } }
            }
            kept.boards = boards
            board = boards[b]
            if args.sectionId == "new" || board.board.sections.isEmpty {
                board.board.sections.append(.init(id: "s_" + short(), name: "", chatIds: [chatId]))
            } else if let s = board.board.sections.firstIndex(where: { $0.id == args.sectionId }) {
                board.board.sections[s].chatIds.append(chatId)
            } else {
                board.board.sections[0].chatIds.append(chatId)
            }
            order.removeAll { $0 == LayoutWindow.chatTab(chatId) }
            kept.chatIds.removeAll { $0 == chatId }
        case .detach:
            guard let chatId = args.chatId else { return }
            board.board.sections = board.board.sections.map { section in
                var section = section
                section.chatIds.removeAll { $0 == chatId }
                return section
            }
            toTabs([chatId])
            kept.chatIds.append(chatId)
        case .section:
            guard let s = board.board.sections.firstIndex(where: { $0.id == args.sectionId }) else { return }
            if args.remove == true {
                let moving = board.board.sections[s].chatIds
                if board.board.sections.count > 1 {
                    board.board.sections.remove(at: s)
                    board.board.sections[s > 0 ? s - 1 : 0].chatIds += moving
                } else {
                    board.board.sections[s].chatIds = []
                    toTabs(moving)
                    kept.chatIds += moving
                }
            } else if let name = args.name {
                board.board.sections[s].name = String(name.prefix(LinkPolicy.maxTitle))
            }
        }
        kept.boards?[b] = board
        kept.order = order
    }

    /// `chat.new`'s place in a box window that the box lays out: its group, or a board's section.
    func place(_ hc: HostChat, _ place: ChatPlace?) {
        guard layoutActive, let place else { return }
        let windowId = Self.windowID(hc.record.folder)
        let tab = LayoutWindow.chatTab(hc.id)
        if let boardTab = place.boardTabId, windowOf(board: boardTab) == windowId {
            edit(windowId) { kept, _ in Self.board(&kept, .attach, boardTab, ControlArgs(chatId: hc.id, sectionId: place.sectionId)) }
        } else if let group = place.groupId {
            edit(windowId) { kept, _ in
                guard let i = kept.groups?.firstIndex(where: { $0.id == group }), let members = kept.groups?[i].tabIds else { return }
                var order = (kept.order ?? []).filter { $0 != tab }
                let last = order.lastIndex { members.contains($0) } ?? (order.count - 1)
                order.insert(tab, at: min(last + 1, order.count))
                kept.order = order
                kept.groups?[i].tabIds.append(tab)
            }
        }
    }

    /// The user put tabs in a group of theirs, or made a group theirs: its chats are the user's
    /// now, no agent's to tidy (`Workspace.userTookOver`).
    func userTookOver(_ windowId: String, tabs: [String]? = nil, group: String? = nil) {
        let groups = layoutStore.layout.windows.first { $0.id == windowId }?.groups ?? []
        let owned = Set(groups.filter { $0.madeBy == nil && (group == nil || $0.id == group) }.flatMap(\.tabIds).filter { tabs?.contains($0) ?? true })
        let taken = chats.filter { owned.contains(LayoutWindow.chatTab($0.id)) && $0.record.opener != nil }
        for hc in taken { hc.setOpener(nil) }
        if !taken.isEmpty { broadcast(chats: taken) }
    }

    /// A group's tabs sit side by side (as a Mac's): a tab moved out of its group's run leaves the
    /// group; one dropped inside another group's run joins it.
    static func keepRuns(_ kept: inout BoxLayout.Window, moved tabId: String) {
        let order = kept.order ?? []
        let groups = kept.groups ?? []
        guard let at = order.firstIndex(of: tabId) else { return }
        let groupOf = { (i: Int) -> String? in
            guard i >= 0, i < order.count else { return nil }
            return groups.first { $0.tabIds.contains(order[i]) }?.id
        }
        let before = groupOf(at - 1)
        let after = groupOf(at + 1)
        let own = kept.groups?.first { $0.tabIds.contains(tabId) }?.id
        if let own, (kept.groups?.first { $0.id == own }?.tabIds.count ?? 0) > 1, before != own, after != own {
            if let i = kept.groups?.firstIndex(where: { $0.id == own }) { kept.groups?[i].tabIds.removeAll { $0 == tabId } }
        }
        if let into = before, into == after, into != own, let i = kept.groups?.firstIndex(where: { $0.id == into }) {
            if let own, let j = kept.groups?.firstIndex(where: { $0.id == own }) { kept.groups?[j].tabIds.removeAll { $0 == tabId } }
            kept.groups?[i].tabIds.append(tabId)
        }
        kept.groups = kept.groups?.filter { !$0.tabIds.isEmpty }
    }
}

/// The layout intents the box takes once it lays out its windows.
enum LayoutIntent: Equatable {
    enum Board { case attach, detach, section, close }
    case windowReopen, tabMove, groupSet, groupEdit, groupUngroup, groupClose, boardNew, board(Board)
}
