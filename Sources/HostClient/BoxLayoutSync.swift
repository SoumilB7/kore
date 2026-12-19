import Foundation
import LinkProtocol

package enum BoxLayoutPlan {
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

    package struct Section: Equatable, Sendable {
        package var key: String
        package var boxId: String?
        package var name: String
        package var chatIds: [String]
        var swatch: String??
        package init(key: String, boxId: String?, name: String, chatIds: [String], swatch: String?? = nil) {
            self.key = key
            self.boxId = boxId
            self.name = name
            self.chatIds = chatIds
            self.swatch = swatch
        }
    }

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
        case set(tabId: String, groupId: String?, newKey: String?)
        case move(tabId: String, index: Int)
        case boardNew(key: String)
        case attach(boardTabId: String, chatId: String, sectionId: String?)
        case detach(boardTabId: String, chatId: String)
        case section(boardTabId: String, sectionId: String, name: String?)
        case swatch(boardTabId: String, sectionId: String, swatch: String?)
    }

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
                if let sectionId, let want = section.swatch, let now = boxSections[sectionId], now.swatch != want {
                    steps.append(.swatch(boardTabId: id, sectionId: sectionId, swatch: want))
                }
                for chat in section.chatIds {
                    if let sectionId, boxSections[sectionId]?.chatIds.contains(chat) == true { continue }
                    guard asTabs.contains(chat) || onBoard[chat] != nil else { continue }
                    if let from = onBoard[chat] { steps.append(.detach(boardTabId: from, chatId: chat)) }
                    attaches.append(.attach(boardTabId: id, chatId: chat, sectionId: sectionId))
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

    package static func steps(_ wanted: Wanted, box: LinkWindow, made: [String: String]) -> [Step] {
        var wanted = wanted
        wanted.order = wanted.order.map { made[$0] ?? $0 }
        wanted.member = Dictionary(wanted.member.map { (made[$0.key] ?? $0.key, $0.value) }, uniquingKeysWith: { a, _ in a })
        let boxGroups = Dictionary((box.groups ?? []).map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        let boxTabs = Dictionary(box.tabs.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        let shown = wanted.order.filter { boxTabs[$0] != nil }
        func id(_ group: Group) -> String? { group.boxId ?? made[group.key] }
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
        case .swatch(let board, let sectionId, let swatch):
            (kind, args) = (.boardSection, ControlArgs(boardTabId: board, sectionId: sectionId, swatch: swatch))
        }
        let result = await connection.command { HostWire.command(id: $0, .control(kind, args)) }
        if let newKey, result.ok, let id = result.tabId { made[newKey] = id }
        return result
    }

    private func windowMoved(from box: LinkWindow, folder: String) async {
        for _ in 0..<100 {
            if connection.window(of: folder) != box { return }
            try? await Task.sleep(for: .milliseconds(20))
        }
    }
}
