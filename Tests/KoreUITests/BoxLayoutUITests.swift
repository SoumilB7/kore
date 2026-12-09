import Foundation
import HostClient
import KoreCore
import KoreModel
import LinkProtocol
import Testing

@testable import KoreUI
@testable import src

/// A box window while its box lays out its windows (S6): its tabs take the box's order and
/// groups, a change made here is said to the box (this Mac's keys hold only the box's copy), and
/// the box's layout written back into this Mac's keys reads as it was.
@Suite("A box window the box lays out", .serialized) @MainActor
struct BoxLayoutUITests {
    final class Dials { var scripts: [PairedBoxTests.Script] = [] }

    func until(_ condition: () -> Bool) async -> Bool {
        let end = Date().addingTimeInterval(10)
        while Date() < end {
            if condition() { return true }
            try? await Task.sleep(for: .milliseconds(10))
        }
        return condition()
    }

    static let folder = PairedBoxTests.boxFolder

    func boxWindow(_ order: [String], grouped: [String], name: String = "Ops") -> LinkWindow {
        LinkWindow(
            id: BoxFolder.windowId(Self.folder), name: "app", path: Self.folder,
            tabs: order.map { LinkTab(id: LayoutWindow.chatTab($0), kind: .chat, title: $0, chatId: $0, groupId: grouped.contains($0) ? "g1" : nil) },
            activeTabId: nil, groups: [LinkGroup(id: "g1", name: name, color: "teal", folded: false)])
    }

    @Test func theWindowFollowsTheBoxAndSaysItsChanges() async throws {
        let dials = Dials()
        let alias = "layout-\(UUID().uuidString.prefix(6))"
        let cacheRoot = FileManager.default.temporaryDirectory.appendingPathComponent("kore-layout-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: cacheRoot) }
        HostConnection.adopt(
            HostConnection(alias: alias, cache: HostCache(alias: alias, root: cacheRoot)) {
                let toHost = Pipe(), toMac = Pipe()
                dials.scripts.append(PairedBoxTests.Script(PipeTransport(input: toHost.fileHandleForReading, output: toMac.fileHandleForWriting)))
                return PipeTransport(input: toMac.fileHandleForReading, output: toHost.fileHandleForWriting)
            })
        let base = PairedBoxTests()
        let box = BoxBinding(alias: alias, folder: Self.folder)
        let workspace = Workspace.forBox(box)
        box.windowOpened()
        defer { box.windowClosed() }
        #expect(await until { dials.scripts.count == 1 })
        let script = try #require(dials.scripts.first)
        script.send(.challenge(nonce: "bm9uY2U="))
        let hello = try #require(await script.next("hello"))
        #expect(((hello["client"] as? [String: Any])?["caps"] as? [String])?.contains(LayoutExport.authorityCap) == true)
        script.send(json: [
            "t": "welcome", "proto": ["major": 1, "minor": 10], "epoch": "e1", "host": ["name": alias, "koreVersion": "1", "kind": "box"],
            "providers": [], "policy": ["sendMaxLevel": 4, "control": "full"], "caps": ["tx", "control", "stream", "history", LayoutExport.authorityCap],
        ])
        script.send(.snapshot(
            rev: 1, windows: [boxWindow(["c2", "c1"], grouped: ["c2"])], chats: [base.meta("c1", "One"), base.meta("c2", "Two")],
            extras: LinkExtras(layout: LayoutState(mode: "active", generation: 1))))

        // The box's order and group, here.
        func ids() -> [String] { workspace.tabs.compactMap { ($0.chat?.services as? BoxChatServices)?.chatId } }
        #expect(await until { box.connection.isOnline && workspace.boxLaysOut && ids() == ["c2", "c1"] })
        let group = try #require(workspace.tabGroups.groups.first)
        #expect(group.name == "Ops" && group.color == .teal && workspace.tabGroups.member[workspace.tabs[0].id] == group.id)

        // Renamed here: said to the box by its id there, and the box's word stands.
        workspace.rename(group: group.id, to: "Fix")
        let edit = try #require(await script.command("group.edit"))
        let cmd = try #require(edit["cmd"] as? [String: Any])
        #expect(cmd["groupId"] as? String == "g1" && cmd["name"] as? String == "Fix")
        script.send(.delta(rev: 2, windows: [boxWindow(["c2", "c1"], grouped: ["c2"], name: "Fix")], chats: nil, removed: nil))
        script.send(.result(.init(id: try #require(edit["id"] as? String), ok: true)))
        #expect(await until { workspace.tabGroups.groups.first?.name == "Fix" && !box.syncing })
        // This Mac's keys hold only the box's copy (the 30 days after a switch it saw): its group by
        // the box's id, as the box has it.
        #expect(await until {
            let kept = Workspace.keptGroups(box.key)
            return kept?.groups.map(\.name) == ["Fix"] && kept?.groups.first?.id == BoxLayouts.uuid("g1") && kept?.members.map(\.chat) == ["c2"]
        })
    }

    /// The box's boards here (its chats on them, not as tabs), a group's maker kept; a chat taken
    /// off here and a new board are said to the box, and its word stands.
    @Test func theBoxsBoardsShowHereAndChangesGoThere() async throws {
        let dials = Dials()
        let alias = "boards-\(UUID().uuidString.prefix(6))"
        let cacheRoot = FileManager.default.temporaryDirectory.appendingPathComponent("kore-boards-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: cacheRoot) }
        HostConnection.adopt(
            HostConnection(alias: alias, cache: HostCache(alias: alias, root: cacheRoot)) {
                let toHost = Pipe(), toMac = Pipe()
                dials.scripts.append(PairedBoxTests.Script(PipeTransport(input: toHost.fileHandleForReading, output: toMac.fileHandleForWriting)))
                return PipeTransport(input: toMac.fileHandleForReading, output: toHost.fileHandleForWriting)
            })
        let base = PairedBoxTests()
        let box = BoxBinding(alias: alias, folder: Self.folder)
        let workspace = Workspace.forBox(box)
        box.windowOpened()
        defer { box.windowClosed() }
        #expect(await until { dials.scripts.count == 1 })
        let script = try #require(dials.scripts.first)
        script.send(.challenge(nonce: "bm9uY2U="))
        _ = try #require(await script.next("hello"))
        script.send(json: [
            "t": "welcome", "proto": ["major": 1, "minor": 10], "epoch": "e1", "host": ["name": alias, "koreVersion": "1", "kind": "box"],
            "providers": [], "policy": ["sendMaxLevel": 4, "control": "full"], "caps": ["tx", "control", "stream", "history", LayoutExport.authorityCap],
        ])
        func chat(_ id: String, group: String? = nil) -> LinkTab {
            LinkTab(id: LayoutWindow.chatTab(id), kind: .chat, title: id, chatId: id, groupId: group)
        }
        func board(_ id: String, _ sections: [LinkTab.Section]) -> LinkTab { LinkTab(id: id, kind: .board, title: "Board", board: .init(sections: sections)) }
        func window(_ tabs: [LinkTab]) -> LinkWindow {
            LinkWindow(
                id: BoxFolder.windowId(Self.folder), name: "app", path: Self.folder, tabs: tabs, activeTabId: nil,
                groups: [LinkGroup(id: "g1", name: "Agents", color: "teal", folded: false, madeBy: "c1")])
        }
        script.send(.snapshot(
            rev: 1, windows: [window([chat("c1", group: "g1"), board("b1", [.init(id: "s1", name: "Ops", chatIds: ["c3"])]), chat("c2")])],
            chats: [base.meta("c1", "One"), base.meta("c2", "Two"), base.meta("c3", "Three")],
            extras: LinkExtras(layout: LayoutState(mode: "active", generation: 1))))

        func strip() -> [String] { workspace.tabs.map { $0.board != nil ? "board" : Workspace.boxChatId($0.chat) ?? "?" } }
        func onBoard(_ tab: ChatTab?) -> [String] { tab?.board?.orderedChats.compactMap { Workspace.boxChatId($0) } ?? [] }
        #expect(await until { workspace.boxLaysOut && strip() == ["c1", "board", "c2"] && onBoard(workspace.boardTabs.first) == ["c3"] })
        let boardTab = try #require(workspace.boardTabs.first)
        #expect(boardTab.board?.board.sections.map(\.name) == ["Ops"])
        #expect(workspace.tabGroups.groups.first?.madeBy == "c1")

        // c3 off the board here: back to a tab after it, and said so.
        let tile = try #require(boardTab.board?.board.tiles.first)
        workspace.detach(tile.id, from: boardTab, select: false)
        let detach = try #require(await script.command("board.detach"))
        let cmd = try #require(detach["cmd"] as? [String: Any])
        #expect(cmd["boardTabId"] as? String == "b1" && cmd["chatId"] as? String == "c3")
        script.send(.delta(rev: 2, windows: [window([chat("c1", group: "g1"), board("b1", [.init(id: "s1", name: "Ops", chatIds: [])]), chat("c3"), chat("c2")])], chats: nil, removed: nil))
        script.send(.result(.init(id: try #require(detach["id"] as? String), ok: true)))
        #expect(await until { !box.syncing && strip() == ["c1", "board", "c3", "c2"] && onBoard(boardTab).isEmpty })

        // A new board: the box makes it, and its first section takes the name here.
        workspace.newBoard()
        let made = try #require(await script.command("board.new"))
        #expect((made["cmd"] as? [String: Any])?["windowId"] as? String == BoxFolder.windowId(Self.folder))
        let after = [chat("c1", group: "g1"), board("b1", [.init(id: "s1", name: "Ops", chatIds: [])]), chat("c3"), chat("c2")]
        script.send(.delta(rev: 3, windows: [window(after + [board("b2", [.init(id: "s9", name: "", chatIds: [])])])], chats: nil, removed: nil))
        script.send(.result(.init(id: try #require(made["id"] as? String), ok: true, windowId: BoxFolder.windowId(Self.folder), tabId: "b2")))
        let named = try #require(await script.command("board.section"))
        let section = try #require(named["cmd"] as? [String: Any])
        #expect(section["boardTabId"] as? String == "b2" && section["sectionId"] as? String == "s9" && section["name"] as? String == "Section 1")
        script.send(.delta(rev: 4, windows: [window(after + [board("b2", [.init(id: "s9", name: "Section 1", chatIds: [])])])], chats: nil, removed: nil))
        script.send(.result(.init(id: try #require(named["id"] as? String), ok: true)))
        #expect(await until { !box.syncing && workspace.boardTabs.count == 2 && strip() == ["c1", "board", "c3", "c2", "board"] })
    }

    /// The box's layout into this Mac's keys reads back as the box has it.
    @Test func theBoxsLayoutWrittenBackReadsAsItWas() {
        var window = LayoutWindow(folder: "/srv/app", chatIds: ["c1", "c2"], editedAt: 1)
        window.groups = [LayoutGroup(id: "g1", name: "Ops", color: "rose", folded: true, tabIds: [LayoutWindow.chatTab("c2")])]
        let kept = KeptTabGroups(window)
        #expect(kept.groups.map(\.name) == ["Ops"] && kept.groups.first?.color == .rose && kept.groups.first?.folded == true)
        #expect(kept.members.map(\.chat) == ["c2"] && kept.members.first?.group == BoxLayouts.uuid("g1"))
        let back = kept.layoutWindow(folder: "/srv/app", editedAt: 2)
        #expect(back.groups?.first?.tabIds == [LayoutWindow.chatTab("c2")] && back.groups?.first?.name == "Ops")
        #expect(BoxLayouts.uuid("g1") == BoxLayouts.uuid("g1") && BoxLayouts.uuid("g1") != BoxLayouts.uuid("g2"))
    }
}
