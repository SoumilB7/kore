import Foundation
import HostClient
import KoreCore
import LinkProtocol
import Testing

@testable import KoreUI
@testable import src

/// A box window while its box lays out its windows (S6): its tabs take the box's order and
/// groups, a change made here is said to the box and not kept in this Mac's keys, and the box's
/// layout written back into this Mac's keys reads as it was.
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
        #expect(Workspace.keptGroups(box.key) == nil)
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
