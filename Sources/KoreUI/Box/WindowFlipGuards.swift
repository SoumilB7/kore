import AppKit
import HostClient
import KoreModel
import LinkProtocol
import src

extension WindowFlipping {
    static var unclosed: [String: String] = [:]

    static func rootLine(_ root: String) -> String { "Switch from the window of \(root) · it holds this folder" }

    static func stuckLine(_ flip: WindowFlip, _ failure: MoveFailure) -> String {
        if flip.way == .toMac {
            ChatMoving.openLocal(URL(fileURLWithPath: flip.mac, isDirectory: true))
        } else {
            ChatMoving.openBox(BoxPlace(alias: flip.alias, folder: flip.box), nil)
        }
        return "Finishing the switch · \(failure.line) · switch back to undo"
    }

    static func windows(_ flip: WindowFlip) -> [Workspace] {
        let place = BoxBinding.key(BoxPlace(alias: flip.alias, folder: flip.box))
        let local = Workspace.local(URL(fileURLWithPath: flip.mac, isDirectory: true))
        return Workspace.all.allObjects.filter { !$0.isClosed && ($0.box?.key == place || $0 === local) }
    }

    static func unsaved(_ flip: WindowFlip) async -> String? {
        for file in windows(flip).flatMap({ $0.tabs.compactMap(\.file) }) where file.isDirty {
            guard await saving(file) else { return file.name }
        }
        return nil
    }

    static func freeze(_ flip: WindowFlip, _ on: Bool) {
        for file in windows(flip).flatMap({ $0.tabs.compactMap(\.file) }) { file.frozen = on }
    }

    static func inside(_ flip: WindowFlip) -> String? {
        let root = LocalCopy.localFolder(flip.mac) ?? flip.mac
        for window in Workspace.all.allObjects where !window.isClosed {
            if let box = window.box {
                guard box.alias == flip.alias, SyncPairs.within(box.folder, flip.box), !SyncPairs.within(flip.box, box.folder) else { continue }
                return (box.folder as NSString).lastPathComponent
            }
            let path = LocalCopy.localFolder(window.folder.path) ?? window.folder.standardizedFileURL.path
            guard path != root, SyncPairs.within(path, root) else { continue }
            return window.folder.lastPathComponent
        }
        return nil
    }

    static func blocked(_ workspace: Workspace) -> String? {
        for tab in workspace.tabs {
            if tab.board != nil { return "Close “\(tab.title)” first · a board can't switch" }
            guard tab.agent == nil, let chat = tab.chat, !(chat.services is BoxChatServices) else { continue }
            if chat.sessionId == nil, chat.isWorking || chat.transcriptView.pendingSendSince != nil { return "“\(tab.title)” is still starting · try again in a moment" }
            if chat.queuedCount + chat.heldCount > 0 { return "“\(tab.title)” has queued messages · send or clear them first" }
            if !chat.attachments.isEmpty { return "“\(tab.title)” has a picture in its draft · send or remove it first" }
        }
        return nil
    }

    static func closes(_ window: Workspace, _ flip: WindowFlip) -> Bool {
        guard let file = window.tabs.compactMap(\.file).first(where: \.isDirty) else { return true }
        unclosed[flip.mac] = "“\(file.name)” isn't saved · its window stays open"
        return false
    }

    static func grouped(_ chats: [FlipChat], in workspace: Workspace) -> [FlipChat] {
        chats.map { chat in
            var chat = chat
            if let tab = workspace.tabs.first(where: { $0.agent == nil && $0.chat?.sessionId == chat.from }), let group = workspace.tabGroups.group(of: tab.id) {
                chat.group = FlipGroup(id: group.id, name: group.name, color: group.color.rawValue, folded: group.folded)
            }
            return chat
        }
    }

    static func regroup(_ chats: [FlipChat], in window: Workspace) {
        var groups: [TabGroup] = []
        for group in chats.compactMap(\.group) where !groups.contains(where: { $0.id == group.id }) {
            groups.append(TabGroup(id: group.id, name: group.name, color: TabGroupColor(rawValue: group.color) ?? .blue, folded: group.folded))
        }
        guard !groups.isEmpty else { return }
        let kept = KeptTabGroups(groups: groups, members: chats.compactMap { chat in chat.group.map { KeptTabGroups.Member(chat: chat.from, group: $0.id) } })
        let tabs = window.tabs.map { (id: $0.id, chat: $0.agent == nil ? $0.chat?.sessionId : nil) }
        var next = window.tabGroups
        var taken: Set<String> = []
        let order = next.adopt(kept, tabs: tabs, taken: &taken)
        if next != window.tabGroups { window.tabGroups = next }
        guard let order else { return }
        let byId = Dictionary(window.tabs.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        window.tabs = order.compactMap { byId[$0] }
    }

    static func reverse(_ flip: WindowFlip) {
        let flips = SideFlips.shared
        guard !flips.flipping.contains(flip.mac) else { return }
        flips.hold(flip.mac)
        let connection = BoxBinding.connection(flip.alias)
        connection.retain()
        Task { @MainActor in
            defer { connection.release() }
            guard await ChatMoving.online(connection) else { return flips.end(flip.mac, line: "Can't reach \(NodeNames.name(flip.alias)) · not switched back") }
            await turnBack(flip, connection)
        }
    }

    static func turnBack(_ start: WindowFlip, _ connection: HostConnection) async {
        var flip = start
        var back: [FlipChat] = []
        if flip.way == .toMac {
            for at in flip.chats.indices where flip.chats[at].staged && !flip.chats[at].moved {
                guard await steps.reclaimThere(connection, flip, at) else {
                    _ = try? journal.keep(flip)
                    return SideFlips.shared.end(flip.mac, line: "\(NodeNames.name(flip.alias)) couldn't take “\(flip.chats[at].title)” back · try again")
                }
                flip.chats[at].staged = false
                _ = try? journal.keep(flip)
            }
            back = flip.chats.compactMap { chat in
                guard let session = chat.to else { return nil }
                var mine = FlipChat(from: session, provider: chat.provider, title: chat.title, interrupted: chat.interrupted && chat.resumed != true)
                mine.asked = chat.asked
                if let moved = ChatMoving.places.store.session(session) {
                    mine.boxChat = moved.boxChat
                    mine.gen = moved.gen
                }
                return mine
            }
        } else {
            for at in flip.chats.indices where flip.chats[at].staged && !flip.chats[at].moved {
                await steps.unstageThere(connection, flip, at)
                flip.chats[at].staged = false
            }
            reopenHere(flip.chats.filter { !$0.moved }, flip)
            back = flip.chats.compactMap { chat in
                guard let id = chat.to else { return nil }
                var theirs = FlipChat(from: id, provider: chat.provider, title: chat.title, interrupted: chat.interrupted && chat.resumed != true)
                theirs.asked = chat.asked
                return theirs
            }
        }
        try? journal.done(flip.id)
        var undo = WindowFlip(way: flip.way == .toMac ? .toBox : .toMac, alias: flip.alias, box: flip.box, mac: flip.mac, chats: back)
        undo.shells = flip.shells
        await run(undo, pair: SyncPairs.pair(alias: flip.alias, box: flip.box), connection: connection)
    }
}

@MainActor final class FlipSaid {
    var line: String?
}
