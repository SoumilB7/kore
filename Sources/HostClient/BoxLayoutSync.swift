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

    /// A board's section as this Mac wants it: `key` its own name, `boxId` the box's once known.
    package struct Section: Equatable, Sendable {
        package var key: String
        package var boxId: String?
        package var name: String
        package var chatIds: [String]
        package init(key: String, boxId: String?, name: String, chatIds: [String]) {
            self.key = key
            self.boxId = boxId
            self.name = name
            self.chatIds = chatIds
        }
    }

    /// A board as this Mac wants it. `seen`: the box's sections this Mac has shown, so one gone
    /// here was removed here (one the box made since is left).
    package struct Board: Equatable, Sendable {
        package var key: String
        package var boxId: String?
        package var sections: [Section]
        package var seen: Set<String>
        package init(key: String, boxId: String?, sections: [Section], seen: Set<String> = []) {
            self.key = key
            self.boxId = boxId
            self.sections = sections
            self.seen = seen
        }
    }

    /// The box window's tabs this Mac shows, in its order (a board not on the box yet by its
    /// `Board.key`), with their groups (by `Group.key`), and its boards.
    package struct Wanted: Equatable, Sendable {
        package var order: [String]
        package var member: [String: String]
        package var groups: [Group]
        package var boards: [Board]
        package init(order: [String], member: [String: String], groups: [Group], boards: [Board] = []) {
            self.order = order
            self.member = member
            self.groups = groups
            self.boards = boards
        }
    }

    package enum Step: Equatable, Sendable {
        case edit(groupId: String, name: String?, color: String?, folded: Bool?)
        case ungroup(groupId: String)
        /// Into the box's group `groupId`; nil `groupId` with a `newKey`: a group the box makes
        /// (its id taken for that key); both nil: out of its group.
        case set(tabId: String, groupId: String?, newKey: String?)
        case move(tabId: String, index: Int)
        /// A board the box makes (its tab id taken for `key`).
        case boardNew(key: String)
        /// Onto the box's section `sectionId`; nil: a section the box makes.
        case attach(boardTabId: String, chatId: String, sectionId: String?)
        case detach(boardTabId: String, chatId: String)
        /// A section renamed; nil `name`: removed.
        case section(boardTabId: String, sectionId: String, name: String?)
    }

    /// Which of the box's sections each of a board's sections is: by its id, else the box's
    /// section holding one of its chats, else one empty there not shown here yet (a new board's).
    package static func sections(_ wanted: Board, box: LinkTab.Board, made: [String: String]) -> [String: String] {
        var ids: [String: String] = [:]
        var taken = Set<String>()
        let there = Set(box.sections.map(\.id))
        for section in wanted.sections {
            if let id = section.boxId ?? made[section.key], there.contains(id), taken.insert(id).inserted { ids[section.key] = id }
        }
        for section in wanted.sections where ids[section.key] == nil && !section.chatIds.isEmpty {
            let chats = Set(section.chatIds)
            if let match = box.sections.first(where: { !taken.contains($0.id) && $0.chatIds.contains(where: chats.contains) }) {
                ids[section.key] = match.id
                taken.insert(match.id)
            }
        }
        for section in wanted.sections where ids[section.key] == nil {
            if let match = box.sections.first(where: { !taken.contains($0.id) && $0.chatIds.isEmpty && !wanted.seen.contains($0.id) }) {
                ids[section.key] = match.id
                taken.insert(match.id)
            }
        }
        return ids
    }

    /// The boards' steps: new boards, sections gone or renamed, then each chat off the board
    /// it shouldn't be on (one this Mac shows as a tab) and onto the one it should (a chat goes
    /// onto a board from a tab).
    static func boardSteps(_ wanted: Wanted, box: LinkWindow, made: [String: String]) -> [Step] {
        let boxBoards = Dictionary(box.tabs.compactMap { tab in tab.board.map { (tab.id, $0) } }, uniquingKeysWith: { a, _ in a })
        var onBoard: [String: String] = [:]
        for (tabId, board) in boxBoards { for section in board.sections { for chat in section.chatIds { onBoard[chat] = tabId } } }
        let asTabs = Set(box.tabs.compactMap(\.chatId))
        var steps: [Step] = []
        var wantedOn = Set<String>()
        var attaches: [Step] = []
        for board in wanted.boards {
            guard let id = board.boxId ?? made[board.key], let boxBoard = boxBoards[id] else {
                if board.boxId == nil, made[board.key] == nil { steps.append(.boardNew(key: board.key)) }
                continue
            }
            let ids = sections(board, box: boxBoard, made: made)
            let kept = Set(ids.values)
            for section in boxBoard.sections where !kept.contains(section.id) && board.seen.contains(section.id) {
                steps.append(.section(boardTabId: id, sectionId: section.id, name: nil))
            }
            let boxSections = Dictionary(boxBoard.sections.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
            for section in board.sections {
                wantedOn.formUnion(section.chatIds)
                let sectionId = ids[section.key]
                if let sectionId, let now = boxSections[sectionId], now.name != section.name, !section.name.isEmpty {
                    steps.append(.section(boardTabId: id, sectionId: sectionId, name: section.name))
                }
                for chat in section.chatIds {
                    if let sectionId, boxSections[sectionId]?.chatIds.contains(chat) == true { continue }
                    guard asTabs.contains(chat) || onBoard[chat] != nil else { continue }
                    if let from = onBoard[chat] { steps.append(.detach(boardTabId: from, chatId: chat)) }
                    attaches.append(.attach(boardTabId: id, chatId: chat, sectionId: sectionId))
                    // A new section's id is the box's to give: its other chats follow once it has.
                    if sectionId == nil { break }
                }
            }
        }
        let strip = Set(wanted.order)
        for (chat, board) in onBoard.sorted(by: { $0.key < $1.key }) where !wantedOn.contains(chat) && strip.contains(LayoutWindow.chatTab(chat)) {
            steps.append(.detach(boardTabId: board, chatId: chat))
        }
        return steps + attaches
    }

    /// What to say, in order: groups' looks, groups gone, each tab's group, then the order.
    /// `made`: box ids of groups this Mac had the box make, by key.
    package static func steps(_ wanted: Wanted, box: LinkWindow, made: [String: String]) -> [Step] {
        var wanted = wanted
        wanted.order = wanted.order.map { made[$0] ?? $0 }
        wanted.member = Dictionary(wanted.member.map { (made[$0.key] ?? $0.key, $0.value) }, uniquingKeysWith: { a, _ in a })
        let boxGroups = Dictionary((box.groups ?? []).map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        let boxTabs = Dictionary(box.tabs.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        let shown = wanted.order.filter { boxTabs[$0] != nil }
        func id(_ group: Group) -> String? { group.boxId ?? made[group.key] }
        // The boards first, on their own: the tabs they take or give back move the order.
        let boards = boardSteps(wanted, box: box, made: made)
        if !boards.isEmpty { return boards }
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
    /// times at most. `made` keeps the ids of groups and boards the box made for this Mac. False when the box
    /// can't be told (away, or refused): the box's window stands.
    package func sync(folder: String, _ wanted: BoxLayoutPlan.Wanted, made: inout [String: String]) async -> Bool {
        for _ in 0..<6 {
            guard connection.isOnline, let box = connection.window(of: folder) else { return false }
            let steps = BoxLayoutPlan.steps(wanted, box: box, made: made)
            if steps.isEmpty { return true }
            for step in steps {
                let result = await say(step, windowId: box.id, made: &made)
                guard result.ok || result.code == .goneTab || result.code == .goneGroup || result.code == .goneChat else { return false }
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
        case .boardNew(let key):
            newKey = key
            (kind, args) = (.boardNew, ControlArgs(windowId: windowId))
        case .attach(let board, let chatId, let sectionId):
            (kind, args) = (.boardAttach, ControlArgs(chatId: chatId, boardTabId: board, sectionId: sectionId ?? "new"))
        case .detach(let board, let chatId):
            (kind, args) = (.boardDetach, ControlArgs(chatId: chatId, boardTabId: board))
        case .section(let board, let sectionId, let name):
            (kind, args) = (.boardSection, ControlArgs(name: name, boardTabId: board, sectionId: sectionId, remove: name == nil ? true : nil))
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
