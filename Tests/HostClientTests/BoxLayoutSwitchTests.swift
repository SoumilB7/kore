import Foundation
import HostClient
import KoreCore
@testable import KoreHost
@testable import LinkProtocol
import Testing

@testable import src

/// S6 from the Mac's side: the owner flips a box, this Mac's layout, reminders and held messages
/// go in one export, the receipt lets go here what the box holds now; a second Mac is asked which
/// layout to keep (D15); the box's layout is written back into this Mac's keys for 30 days and on
/// the way back; and a box window's order and groups changed here are said to the box.
@Suite("The layout switch from the Mac", .serialized)
@MainActor
struct BoxLayoutSwitchTests {
    final class Held {
        var disarmed: [String] = []
        var drained: [String] = []
        var legacy: [LayoutExport] = []
    }

    func setUp(_ rig: BoxRig, _ held: Held, chats: [HostChat]) -> BoxLayoutSwitch {
        let connection = rig.connection()
        connection.retain()
        let (a, b) = (chats[0], chats[1])
        var stores = BoxLayoutSwitch.Stores()
        stores.windows = {
            [LayoutWindow(
                folder: rig.folder.path, chatIds: [b.id, a.id], editedAt: 1,
                groups: [LayoutGroup(id: "mine", name: "Ops", color: "teal", tabIds: [LayoutWindow.chatTab(b.id)])],
                order: [LayoutWindow.chatTab(b.id), LayoutWindow.chatTab(a.id)])]
        }
        stores.reminders = { [LayoutReminder(chatId: b.id, reminder: LinkReminder(at: Int64(Date().timeIntervalSince1970 * 1000) + 3_600_000))] }
        stores.held = { [LayoutHeld(chatId: a.id, id: "h1", text: "later", at: Int64(Date().timeIntervalSince1970 * 1000))] }
        stores.disarm = { held.disarmed += $0 }
        stores.drained = { held.drained += $0.map(\.id) }
        stores.writeLegacy = { held.legacy.append($0) }
        let defaults = UserDefaults(suiteName: "kore-s6b-" + UUID().uuidString)!
        let made = BoxLayoutSwitch(connection: connection, stores: stores, defaults: defaults)
        made.directory = NodeDirectory(defaults: defaults)
        return made
    }

    func window(_ rig: BoxRig, _ layouts: BoxLayoutSwitch) -> LinkWindow? { layouts.connection.window(of: rig.folder.path) }

    @Test func theFlipTakesThisMacsLayoutAndLetsGoWhatTheBoxHolds() async throws {
        let rig = try BoxRig()
        defer { rig.finish() }
        let chats = try ["a", "b", "c"].map { _ in try #require(rig.host.newChat(folder: rig.folder.path, provider: "claude", modelId: nil)) }
        let held = Held()
        let layouts = setUp(rig, held, chats: chats)
        defer { layouts.connection.release() }
        #expect(await until { layouts.connection.isOnline && layouts.offered })
        #expect(!layouts.active)

        guard case .switched(let receipt) = await layouts.flip() else { Issue.record("not switched"); return }
        #expect(receipt.items.contains { $0.kind == "window" && $0.outcome == .take })
        #expect(held.disarmed == [chats[1].id] && held.drained == ["h1"])
        #expect(await until { layouts.active })
        #expect(layouts.cutover != nil && !layouts.frozen)
        let made = try #require(window(rig, layouts))
        #expect(made.tabs.prefix(2).map(\.chatId) == [chats[1].id, chats[0].id])
        #expect(made.groups?.map(\.name) == ["Ops"] && made.tabs.first?.groupId == made.groups?.first?.id)

        // D15: the box lays out its windows already: asked, then this Mac's kept.
        #expect(await layouts.flip() == .choose(LayoutResult.choose(layouts.connection.layout?.by)))
        guard case .switched = await layouts.flip(keep: .mac) else { Issue.record("not kept"); return }

        // The shadow: the box's layout into this Mac's keys, for 30 days only.
        layouts.shadow()
        #expect(held.legacy.last?.windows.first { $0.folder == rig.folder.path }?.groups?.first?.name == "Ops")
        let count = held.legacy.count
        layouts.shadow(now: Date().addingTimeInterval(31 * 86400))
        #expect(held.legacy.count == count && layouts.cutover?.retired == true)

        // Back to this Mac's layout: the box's into this Mac's keys, the box no longer laying out.
        #expect(await layouts.rollback() == nil)
        #expect(held.legacy.count == count + 1 && held.legacy.last?.windows.isEmpty == false)
        #expect(await until { !layouts.active })
    }

    /// S8: 30 days after the latest switch, with no rollback since and the box laying out over a
    /// current link, this Mac's keys for it go under every name it went by, its layout kept in
    /// `layout-backup.json`; nothing writes them again until a rollback, and a new switch starts
    /// the 30 days again.
    @Test func thirtyDaysOnTheMacsCopiesGoAndABackupStays() async throws {
        let rig = try BoxRig()
        defer { rig.finish() }
        let chats = try ["a", "b"].map { _ in try #require(rig.host.newChat(folder: rig.folder.path, provider: "claude", modelId: nil)) }
        let held = Held()
        let layouts = setUp(rig, held, chats: chats)
        defer { layouts.connection.release() }
        let defaults = layouts.defaults
        // The box went by "oldest", then "mybox", before "local": each rekey journaled.
        let rekeys = UserDefaults(suiteName: "kore-s8-rekeys-" + UUID().uuidString)!
        let migration = NodeMigration(root: layouts.connection.cache.root.deletingLastPathComponent(), defaults: rekeys)
        for (old, new) in [("oldest", "mybox"), ("mybox", "local")] {
            rekeys.set("g", forKey: "boxGrant." + old)
            #expect(try migration.rekey(from: old, to: NodeID(new)) == .done)
        }
        #expect(layouts.names() == ["local", "mybox", "oldest"])
        let gone = [
            "boxReminders.mybox", "boxOpeners.local", "boxRecentsForgotten.oldest", "boxTabGroups.box:mybox:/w",
            "boxLayoutEdited.box:local:/w", "boxTabGroups.box:oldest:/x",
        ]
        let stay = ["boxReminders.other", "boxRecents.mybox", "boxGrant.mybox", "boxTabGroups.box:other:/w", "boxTabGroups.box:mybox2:/w"]
        for key in gone + stay { defaults.set(Data("x".utf8), forKey: key) }
        defaults.set([["box:mybox:c1", "own"], ["claude:s1", "drive"], ["box:local:c2", "watch"], ["box:other:c3", "own"]], forKey: "arsenalTiers")
        defaults.set(["box:mybox:c1": 1.0], forKey: "arsenalDeviceUntil")
        defaults.set(["mybox/c1": true], forKey: "syncChats")
        #expect(await until { layouts.connection.isOnline && layouts.offered })
        guard case .switched = await layouts.flip() else { Issue.record("not switched"); return }
        #expect(await until { layouts.active })
        let start = try #require(layouts.cutover).at
        #expect(layouts.cutover?.generation == layouts.connection.layout?.generation)

        // Inside the 30 days: shadowed, nothing goes.
        layouts.shadow(now: start.addingTimeInterval(29 * 86400))
        #expect(layouts.cutover?.retired == false && !held.legacy.isEmpty)
        #expect(gone.allSatisfy { defaults.object(forKey: $0) != nil })

        // Past them: the backup first, then the keys under every name; the rest stays.
        let count = held.legacy.count
        layouts.shadow(now: start.addingTimeInterval(30 * 86400))
        #expect(layouts.cutover?.retired == true && held.legacy.count == count)
        #expect(BoxLayoutSwitch.retired("local", defaults: defaults))
        let backup = try JSONDecoder().decode(BoxLayoutSwitch.LayoutBackup.self, from: Data(contentsOf: layouts.backupURL))
        #expect(backup.generation == layouts.cutover?.generation && backup.layout.windows.contains { $0.folder == rig.folder.path })
        #expect(gone.allSatisfy { defaults.object(forKey: $0) == nil }, "\(gone.filter { defaults.object(forKey: $0) != nil })")
        #expect(stay.allSatisfy { defaults.object(forKey: $0) != nil })
        #expect(defaults.array(forKey: "arsenalTiers") as? [[String]] == [["claude:s1", "drive"], ["box:other:c3", "own"]])
        #expect(defaults.dictionary(forKey: "arsenalDeviceUntil")?.isEmpty == false && defaults.dictionary(forKey: "syncChats")?.isEmpty == false)

        // Done once: no shadow writes after it.
        layouts.shadow(now: start.addingTimeInterval(40 * 86400))
        #expect(held.legacy.count == count)

        // A new switch: its own 30 days, shadowed again.
        guard case .switched = await layouts.flip(keep: .mac) else { Issue.record("not switched again"); return }
        #expect(await until { layouts.connection.layout?.generation == layouts.cutover?.generation })
        #expect(layouts.cutover?.retired == false && layouts.cutover.map { $0.at > start } == true)
        layouts.shadow(now: Date())
        #expect(held.legacy.count == count + 1 && layouts.cutover?.retired == false)

        // A switch another Mac made after the one counted here: its 30 days, from when it's seen.
        let generation = try #require(layouts.connection.layout?.generation)
        layouts.cutover = BoxLayoutSwitch.Cutover(generation: generation - 1, at: start.addingTimeInterval(-90 * 86400))
        let seen = Date()
        layouts.shadow(now: seen)
        #expect(layouts.cutover?.generation == generation && layouts.cutover.map { abs($0.at.timeIntervalSince(seen)) < 0.01 } == true)
        #expect(held.legacy.count == count + 2)

        // A rollback since: no 30 days run, nothing retires.
        defaults.set(Data("x".utf8), forKey: "boxReminders.mybox")
        #expect(await layouts.rollback() == nil)
        #expect(await until { !layouts.active })
        layouts.shadow(now: start.addingTimeInterval(80 * 86400))
        #expect(layouts.cutover == nil && defaults.object(forKey: "boxReminders.mybox") != nil)
        // Another Mac's rollback: what this Mac counted ends once it sees the box's layout `legacy`.
        layouts.cutover = BoxLayoutSwitch.Cutover(generation: generation, at: start)
        layouts.shadow(now: start.addingTimeInterval(80 * 86400))
        #expect(layouts.cutover == nil && defaults.object(forKey: "boxReminders.mybox") != nil)
    }

    /// The box away, or asking to fill from this Mac's keys (D16), or laying out under a switch
    /// newer than the one counted: they stay past the 30 days.
    @Test func theKeysStayWhileTheBoxIsAwayOrAsksToFill() async throws {
        let at = Date(timeIntervalSince1970: 2_000_000_000)
        let made = BoxLayoutSwitch.Cutover(generation: 3, at: at)
        let later = at.addingTimeInterval(30 * 86400)
        let state = LayoutState(mode: "active", generation: 3)
        #expect(BoxLayoutSwitch.retires(made, state, linked: true, now: later))
        #expect(!BoxLayoutSwitch.retires(made, state, linked: true, now: later.addingTimeInterval(-1)))
        #expect(!BoxLayoutSwitch.retires(made, state, linked: false, now: later))
        #expect(!BoxLayoutSwitch.retires(made, LayoutState(mode: "active", generation: 3, refill: true), linked: true, now: later))
        #expect(!BoxLayoutSwitch.retires(made, LayoutState(mode: "active", generation: 4), linked: true, now: later))
        #expect(!BoxLayoutSwitch.retires(made, LayoutState(mode: "frozen", generation: 3), linked: true, now: later))
        #expect(!BoxLayoutSwitch.retires(BoxLayoutSwitch.Cutover(generation: 3, at: at, retired: true), state, linked: true, now: later))

        // Away over a real link: nothing goes.
        let rig = try BoxRig()
        defer { rig.finish() }
        let chats = try ["a", "b"].map { _ in try #require(rig.host.newChat(folder: rig.folder.path, provider: "claude", modelId: nil)) }
        let held = Held()
        let layouts = setUp(rig, held, chats: chats)
        layouts.defaults.set(Data("x".utf8), forKey: "boxReminders.mybox")
        #expect(await until { layouts.connection.isOnline && layouts.offered })
        guard case .switched = await layouts.flip() else { Issue.record("not switched"); return }
        #expect(await until { layouts.active })
        let start = try #require(layouts.cutover).at
        layouts.connection.release()
        #expect(await until { !layouts.connection.isOnline })
        layouts.shadow(now: start.addingTimeInterval(31 * 86400))
        #expect(layouts.cutover?.retired == false && layouts.defaults.object(forKey: "boxReminders.mybox") != nil)
        // Past the 30 days: shadowed no more.
        #expect(held.legacy.isEmpty)
    }

    @Test func orderAndGroupsChangedHereAreSaidToTheBox() async throws {
        let rig = try BoxRig()
        defer { rig.finish() }
        let chats = try ["a", "b", "c"].map { _ in try #require(rig.host.newChat(folder: rig.folder.path, provider: "claude", modelId: nil)) }
        let layouts = setUp(rig, Held(), chats: chats)
        defer { layouts.connection.release() }
        #expect(await until { layouts.connection.isOnline && layouts.offered })
        guard case .switched = await layouts.flip() else { Issue.record("not switched"); return }
        #expect(await until { layouts.active && window(rig, layouts)?.tabs.count == 3 })

        // c, a, b here; a and c in a new group "Fix", rose; the box's "Ops" gone.
        let (a, b, c) = (LayoutWindow.chatTab(chats[0].id), LayoutWindow.chatTab(chats[1].id), LayoutWindow.chatTab(chats[2].id))
        let wanted = BoxLayoutPlan.Wanted(
            order: [c, a, b], member: [c: "k", a: "k"], groups: [BoxLayoutPlan.Group(key: "k", boxId: nil, name: "Fix", color: "rose", folded: false)])
        var made: [String: String] = [:]
        #expect(await layouts.sync(folder: rig.folder.path, wanted, made: &made))
        let id = try #require(made["k"])
        #expect(await until { window(rig, layouts)?.tabs.map(\.id) == [c, a, b] })
        let now = try #require(window(rig, layouts))
        #expect(now.groups?.map(\.id) == [id] && now.groups?.first?.name == "Fix" && now.groups?.first?.color == "rose")
        #expect(now.tabs.map(\.groupId) == [id, id, nil])

        // Away (D7): nothing said, the box's window stands.
        layouts.connection.release()
        #expect(await until { !layouts.connection.isOnline })
        #expect(!(await layouts.sync(folder: rig.folder.path, .init(order: [b, a, c], member: [:], groups: []), made: &made)))
    }

    /// The commands worked out against the box's window: looks, groups gone, each tab's group, then
    /// the order with the box's other tabs left where they are.
    @Test func thePlanSaysOnlyWhatDiffers() {
        func tab(_ id: String, _ group: String? = nil) -> LinkTab {
            var made = LinkTab(id: id, kind: id.hasPrefix("b") ? .board : .chat, title: id, chatId: id.hasPrefix("b") ? nil : id)
            made.groupId = group
            return made
        }
        var box = LinkWindow(id: "w", name: "w", path: "/w", tabs: [tab("t1", "g1"), tab("b1"), tab("t2", "g1"), tab("t3", "g2")], activeTabId: nil)
        box.groups = [LinkGroup(id: "g1", name: "A", color: "blue", folded: false), LinkGroup(id: "g2", name: "B", color: "teal", folded: false)]
        let same = BoxLayoutPlan.Wanted(
            order: ["t1", "t2", "t3"], member: ["t1": "x", "t2": "x", "t3": "y"],
            groups: [.init(key: "x", boxId: "g1", name: "A", color: "blue", folded: false), .init(key: "y", boxId: "g2", name: "B", color: "teal", folded: false)])
        #expect(BoxLayoutPlan.steps(same, box: box, made: [:]).isEmpty)

        let changed = BoxLayoutPlan.Wanted(
            order: ["t3", "t1", "t2"], member: ["t1": "x", "t3": "n"],
            groups: [.init(key: "x", boxId: "g1", name: "A", color: "rose", folded: true), .init(key: "n", boxId: nil, name: "", color: "grey", folded: false)])
        #expect(BoxLayoutPlan.steps(changed, box: box, made: [:]) == [
            .edit(groupId: "g1", name: nil, color: "rose", folded: true),
            .ungroup(groupId: "g2"),
            .set(tabId: "t3", groupId: nil, newKey: "n"),
            .set(tabId: "t2", groupId: nil, newKey: nil),
            .move(tabId: "t3", index: 0),
        ])
        // A group the box made for this Mac is named by its id from then on.
        #expect(BoxLayoutPlan.steps(changed, box: box, made: ["n": "g9"]).contains(.set(tabId: "t3", groupId: "g9", newKey: nil)))
    }

    /// Boards: a new one made, a section matched by its chats or as the box's empty one, a chat
    /// onto a board from a tab or across from another, one back to a tab, a section removed here.
    /// Chats this Mac doesn't show are left where the box has them; the order waits for the boards.
    @Test func theBoardsSayWhatDiffers() {
        func chat(_ id: String) -> LinkTab { LinkTab(id: LayoutWindow.chatTab(id), kind: .chat, title: id, chatId: id) }
        func board(_ id: String, _ sections: [LinkTab.Section]) -> LinkTab {
            LinkTab(id: id, kind: .board, title: "Board", board: .init(sections: sections))
        }
        let box = LinkWindow(
            id: "w", name: "w", path: "/w",
            tabs: [chat("c1"), board("b1", [.init(id: "s1", name: "", chatIds: []), .init(id: "s2", name: "Old", chatIds: ["c4"])]), chat("c2"),
                   board("b2", [.init(id: "s3", name: "X", chatIds: ["c3", "c5"])])],
            activeTabId: nil)
        let none = BoxLayoutPlan.Wanted(order: [], member: [:], groups: [], boards: [.init(key: "k", boxId: nil, sections: [])])
        #expect(BoxLayoutPlan.steps(none, box: box, made: [:]) == [.boardNew(key: "k")])

        // c1 onto the new board's first section (the box's empty one, named here), c3 across
        // from b2; s2 removed here and c4 back to a tab; c5 (closed here only) stays on b2.
        let wanted = BoxLayoutPlan.Wanted(
            order: [LayoutWindow.chatTab("c2"), "k", LayoutWindow.chatTab("c4")], member: [:], groups: [],
            boards: [
                .init(key: "k", boxId: nil, sections: [.init(key: "m1", boxId: nil, name: "Section 1", chatIds: ["c1", "c3"])], seen: ["s2"]),
                .init(key: "k2", boxId: "b2", sections: [.init(key: "m3", boxId: "s3", name: "X", chatIds: [])], seen: ["s3"]),
            ])
        #expect(BoxLayoutPlan.steps(wanted, box: box, made: ["k": "b1"]) == [
            .section(boardTabId: "b1", sectionId: "s2", name: nil),
            .section(boardTabId: "b1", sectionId: "s1", name: "Section 1"),
            .detach(boardTabId: "b2", chatId: "c3"),
            .detach(boardTabId: "b1", chatId: "c4"),
            .attach(boardTabId: "b1", chatId: "c1", sectionId: "s1"),
            .attach(boardTabId: "b1", chatId: "c3", sectionId: "s1"),
        ])

        // A new section's first chat goes on with the box making it; the rest once it has.
        var split = wanted
        split.boards[0].sections = [.init(key: "m1", boxId: "s1", name: "", chatIds: []), .init(key: "m2", boxId: nil, name: "", chatIds: ["c1", "c2"])]
        split.boards[0].seen = ["s1"]
        split.boards[1].sections[0].chatIds = ["c3", "c5"]
        let box2 = LinkWindow(id: "w", name: "w", path: "/w", tabs: [chat("c1"), chat("c2"), board("b1", [.init(id: "s1", name: "", chatIds: [])]), box.tabs[3]], activeTabId: nil)
        #expect(BoxLayoutPlan.steps(split, box: box2, made: ["k": "b1"]) == [.attach(boardTabId: "b1", chatId: "c1", sectionId: nil)])

        // Nothing left on the boards: the order's turn (the board by the id the box gave it).
        var settled = split
        settled.order = ["k", LayoutWindow.chatTab("c2")]
        settled.boards[0].sections = [.init(key: "m1", boxId: "s1", name: "", chatIds: [])]
        #expect(BoxLayoutPlan.steps(settled, box: box2, made: ["k": "b1"]) == [.move(tabId: "b1", index: 1)])
    }

    /// A layout command's result carries its receipt or the box's layout to this Mac.
    @Test func theResultCarriesTheReceiptAndTheLayout() throws {
        var result = LinkMessage.Result(id: "1", ok: true)
        result.receipt = LayoutReceipt(export: "e", dryRun: false, items: [.init(kind: "held", ref: "h1", outcome: .take)])
        result.layout = LayoutExport(export: "back", dryRun: false, windows: [], forgotten: ["/srv"])
        let line = try JSONEncoder().encode(LinkMessage.result(result))
        guard case .result(let back) = try JSONDecoder().decode(LinkMessage.self, from: line) else { Issue.record("not a result"); return }
        #expect(back.receipt == result.receipt && back.layout == result.layout)
    }
}
