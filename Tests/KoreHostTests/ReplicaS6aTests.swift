import Foundation
import KoreCore
import Testing

@testable import KoreHost
@testable import LinkProtocol
@testable import src

/// 0.3.14 S6a on the box (the replica plan's S6 row, §6, G6): the layout switch as one box
/// transaction, owner-flipped, refused while an older Mac is linked (D17), a second Mac asked
/// which layout to keep (D15), the box's layout kept after a downgrade with gaps filled (D16), the
/// way back (M6); and, once switched, box windows' order, groups and boards changed by intents
/// from any viewer (D4 C).
@Suite("replica S6a on the box", .serialized, .ownClock, .timeLimit(.minutes(1)))
@MainActor
struct ReplicaS6aTests {
    static let current = [LinkMessage.Client.boxOpeners, LayoutExport.authorityCap]

    func rig() throws -> (HostRig, StreamStandIn) {
        let rig = try HostRig()
        try rig.host.start()
        let backend = StreamStandIn()
        rig.host.services.backend = { _, _ in backend }
        return (rig, backend)
    }

    func apply(_ rig: HostRig, _ kind: ControlKind, _ args: ControlArgs) -> LinkMessage.Result {
        rig.host.apply(.control(kind, args), id: kind.rawValue, control: .full) { _ in } ?? .init(id: "", ok: false)
    }

    func win(_ rig: HostRig) -> LinkWindow? { rig.host.windows.first { $0.path.hasSuffix("work") } }

    /// A client's answer to command `id`.
    func result(_ client: StreamClient, _ id: String) -> LinkMessage.Result? {
        client.frames.lazy.compactMap { frame -> LinkMessage.Result? in
            if case .result(let result)? = try? LinkMessage.decode(frame), result.id == id { return result }
            return nil
        }.first
    }

    /// A layout of the rig's window: `b` first, then `a` in a group, `c` on a board.
    func export(_ rig: HostRig, _ a: HostChat, _ b: HostChat, _ c: HostChat, id: String = "e1", editedAt: Int64 = 10) -> LayoutExport {
        let board = LayoutBoard(tabId: "b-mac", title: "Plan", board: .init(sections: [.init(id: "s-1", name: "Now", chatIds: [c.id])]))
        let window = LayoutWindow(
            folder: rig.folder.path, chatIds: [b.id, a.id], boards: [board], editedAt: editedAt,
            groups: [LayoutGroup(id: "g-mac", name: "Fixes", color: "teal", tabIds: [LayoutWindow.chatTab(a.id)])],
            order: [LayoutWindow.chatTab(b.id), LayoutWindow.chatTab(a.id), "b-mac"])
        return LayoutExport(
            export: id, dryRun: false, windows: [window], reminders: [LayoutReminder(chatId: a.id, reminder: LinkReminder(at: 4_000_000_000_000, note: "ship"))],
            held: [LayoutHeld(chatId: b.id, id: "h-1", text: "after this", at: 1_900_000_000_000)], box: rig.host.deviceId, forgotten: ["/nowhere"])
    }

    /// M7, M4, M5, F5: the Mac's layout taken in one go, its reminders in their slots, its held
    /// messages drained once; active under a new generation; the same export again gets the same
    /// receipt and takes nothing twice.
    @Test func theSwitchTakesTheMacsLayoutInOneGo() async throws {
        let (rig, backend) = try rig()
        defer { rig.finish() }
        let a = try #require(rig.host.newChat(folder: rig.folder.path, provider: "claude", modelId: nil))
        let b = try #require(rig.host.newChat(folder: rig.folder.path, provider: "claude", modelId: nil))
        let c = try #require(rig.host.newChat(folder: rig.folder.path, provider: "codex", modelId: nil))
        #expect(rig.host.layoutState.mode == "legacy" && rig.host.switchExtras.layout?.active == false)
        // Before the switch, a window's layout is each Mac's.
        #expect(apply(rig, .groupSet, ControlArgs(tabId: LayoutWindow.chatTab(a.id), groupId: "new")).message == LayoutResult.notYet)

        let result = rig.host.layoutImport(export(rig, a, b, c), id: "1")
        let receipt = try #require(result.receipt)
        #expect(result.ok && !receipt.dryRun && receipt.generation == 1)
        #expect(receipt.items.map(\.kind) == ["window", "board", "reminder", "held"] && receipt.items.allSatisfy { $0.outcome == .take })
        #expect(rig.host.layoutStore.authority.mode == .active && rig.host.layoutState.by == "the Mac" && rig.host.layoutState.forgotten == nil)
        let window = try #require(win(rig))
        #expect(window.tabs.map(\.id) == [LayoutWindow.chatTab(b.id), LayoutWindow.chatTab(a.id), "b-mac"])
        #expect(window.tabs[1].groupId == "g-mac" && window.groups == [LinkGroup(id: "g-mac", name: "Fixes", color: "teal", folded: false)])
        #expect(window.tabs[2].kind == .board && window.tabs[2].board?.sections.first?.chatIds == [c.id])
        #expect(HostMeta.meta(a).reminder?.note == "ship" && a.record.reminderGen == 1 && rig.host.boxReminders.waitsUntil != nil)
        try await until { backend.calls.contains("send after this h-1") }
        #expect(!FileManager.default.fileExists(atPath: rig.host.layoutStore.pendingURL.path))

        let again = rig.host.layoutImport(export(rig, a, b, c), id: "2")
        #expect(again.receipt == receipt && rig.host.layoutStore.authority.generation == 1)
        #expect(backend.calls.filter { $0.hasPrefix("send after this") }.count == 1)
        // Made for another box: refused.
        var elsewhere = export(rig, a, b, c, id: "e9")
        elsewhere.box = "another-box"
        #expect(rig.host.layoutImport(elsewhere, id: "3").code == .invalid)
    }

    /// G6 (M4, M5): a switch cut short after its export was kept finishes at the next start; a
    /// reminder due in the gap fires once; a held message goes once.
    @Test func aSwitchCutShortFinishesAtTheNextStart() throws {
        let (rig, _) = try rig()
        defer { rig.finish() }
        let a = try #require(rig.host.newChat(folder: rig.folder.path, provider: "claude", modelId: nil))
        let b = try #require(rig.host.newChat(folder: rig.folder.path, provider: "claude", modelId: nil))
        let c = try #require(rig.host.newChat(folder: rig.folder.path, provider: "claude", modelId: nil))
        var made = export(rig, a, b, c)
        made.reminders = [LayoutReminder(chatId: a.id, reminder: LinkReminder(at: 1000))]
        made.held = nil
        #expect(rig.host.layoutStore.beginCutover(PendingCutover(export: made, by: "MacBook")))
        let fired = ReplicaS4cTests.Lines(a.id)
        rig.restart()
        rig.host.services.backend = { _, _ in StreamStandIn() }
        try rig.host.start()
        #expect(rig.host.layoutStore.authority.mode == .active && rig.host.layoutStore.authority.by == "MacBook")
        #expect(rig.host.layoutStore.receipt("e1")?.generation == 1 && rig.host.layoutStore.pendingCutover() == nil)
        #expect(rig.host.chat(a.id)?.record.reminder?.firedAt != nil && fired.count("reminder fired") == 1)
        rig.restart()
        try rig.host.start()
        #expect(fired.count("reminder fired") == 1 && rig.host.layoutStore.authority.generation == 1)
    }

    /// D17: an older Mac linked holds the switch, saying to update it; once switched, an older
    /// device's layout change is refused the same way, and its chats work as before.
    @Test func anOlderMacHoldsTheSwitchAndIsToldToUpdate() async throws {
        let (rig, _) = try rig()
        defer { rig.finish() }
        let a = try #require(rig.host.newChat(folder: rig.folder.path, provider: "claude", modelId: nil))
        let grant = try GrantStore(rig.paths.grants).allow("laptop", control: .full, socket: rig.paths.socket)
        let old = try await StreamClient(rig, grant: grant)
        let made = LayoutExport(export: "e1", dryRun: false, windows: [LayoutWindow(folder: rig.folder.path, chatIds: [a.id], editedAt: 1)])
        let held = rig.host.layoutImport(made, id: "1")
        #expect(held.code == .busy && held.message == LayoutResult.olderMac("laptop") && rig.host.layoutStore.authority.mode == .legacy)
        old.close()
        try await until { rig.host.olderMac == nil }
        let current = try await StreamClient(rig, grant: grant, caps: Self.current)
        #expect(rig.host.layoutImport(made, id: "2").ok)
        // Its own grant: a second link on one grant replaces the first.
        let other = try GrantStore(rig.paths.grants).allow("studio", control: .full, socket: rig.paths.socket)
        let older = try await StreamClient(rig, grant: other)
        older.socket.send(.cmd(id: "m1", .control(.tabMove, ControlArgs(tabId: LayoutWindow.chatTab(a.id), index: 0))))
        try await until { result(older, "m1") != nil }
        #expect(result(older, "m1")?.message == LayoutResult.updateKore)
        // The current one moves it; the layout state reached it.
        current.socket.send(.cmd(id: "m2", .control(.tabMove, ControlArgs(tabId: LayoutWindow.chatTab(a.id), index: 0))))
        try await until { result(current, "m2") != nil }
        #expect(result(current, "m2")?.ok == true)
        #expect(current.frames.contains { (try? LinkMessage.decode($0)).map { if case .delta(_, _, _, _, let extras, _) = $0 { extras?.layout?.active == true } else { false } } ?? false })
        older.close()
        current.close()
    }

    /// D15: a second Mac is asked which layout to keep; `box` keeps the box's windows and takes
    /// its reminders; `mac` takes its windows.
    @Test func aSecondMacIsAskedWhichLayoutToKeep() throws {
        let (rig, _) = try rig()
        defer { rig.finish() }
        let a = try #require(rig.host.newChat(folder: rig.folder.path, provider: "claude", modelId: nil))
        let b = try #require(rig.host.newChat(folder: rig.folder.path, provider: "claude", modelId: nil))
        #expect(rig.host.layoutImport(LayoutExport(export: "first", dryRun: false, windows: [LayoutWindow(folder: rig.folder.path, chatIds: [a.id, b.id], editedAt: 1)]), id: "1").ok)
        var second = LayoutExport(
            export: "second", dryRun: false, windows: [LayoutWindow(folder: rig.folder.path, chatIds: [b.id, a.id], editedAt: 99)],
            reminders: [LayoutReminder(chatId: b.id, reminder: LinkReminder(at: 4_000_000_000_000))])
        let asked = rig.host.layoutImport(second, id: "2")
        #expect(asked.code == .choose && asked.message == LayoutResult.choose("the Mac"))
        second.keep = .box
        let kept = try #require(rig.host.layoutImport(second, id: "3").receipt)
        #expect(kept.items.map(\.outcome) == [.keepBox, .take] && win(rig)?.tabs.compactMap(\.chatId) == [a.id, b.id])
        #expect(rig.host.chat(b.id)?.record.reminderGen == 1)
        second.export = "third"
        second.keep = .mac
        let taken = try #require(rig.host.layoutImport(second, id: "4").receipt)
        #expect(taken.items.map(\.outcome) == [.take, .keepBox] && win(rig)?.tabs.compactMap(\.chatId) == [b.id, a.id])
        #expect(rig.host.layoutStore.authority.generation == 3)
    }

    /// M6, D16: the way back gives the box's layout and reminders to the Mac, disarms the box's,
    /// keeps the queue on the box; a re-switch goes window by window by `editedAt`.
    @Test func theWayBackGivesTheLayoutBackAndAReSwitchGoesByEditedAt() throws {
        let (clock, put) = ReplicaS4cTests().clocked()
        defer { put() }
        let (rig, _) = try rig()
        defer { rig.finish() }
        let a = try #require(rig.host.newChat(folder: rig.folder.path, provider: "claude", modelId: nil))
        let b = try #require(rig.host.newChat(folder: rig.folder.path, provider: "claude", modelId: nil))
        let at = ReplicaS4cTests.ms(clock.now) + 60_000
        let first = LayoutExport(
            export: "first", dryRun: false, windows: [LayoutWindow(folder: rig.folder.path, chatIds: [a.id, b.id], editedAt: 1)],
            reminders: [LayoutReminder(chatId: a.id, reminder: LinkReminder(at: at))])
        #expect(rig.host.layoutImport(first, id: "1").ok && rig.host.boxReminders.waitsUntil != nil)
        // Changed on the box: b first.
        #expect(apply(rig, .tabMove, ControlArgs(tabId: LayoutWindow.chatTab(b.id), index: 0)).ok)
        let boxEdit = try #require(rig.host.layoutStore.layout.windows.first?.editedAt)

        let back = rig.host.layoutRollback(id: "2")
        let values = try #require(back.layout)
        #expect(back.ok && back.message == LayoutResult.rolledBack && rig.host.layoutStore.authority.mode == .legacy)
        #expect(values.windows.first?.order == [LayoutWindow.chatTab(b.id), LayoutWindow.chatTab(a.id)] && values.reminders?.first?.reminder.at == at)
        #expect(a.record.reminderGen == nil && rig.host.boxReminders.waitsUntil == nil && HostMeta.meta(a).reminder == nil)
        clock.move(120)
        #expect(a.record.reminder?.firedAt == nil)
        #expect(rig.host.layoutRollback(id: "3").code == .invalid)

        // Again: an older Mac edit keeps the box's window; a newer one takes it.
        var older = first
        older.export = "again"
        older.windows[0].editedAt = boxEdit - 1
        let kept = try #require(rig.host.layoutImport(older, id: "4").receipt)
        #expect(kept.items.first?.outcome == .keepBox && kept.items.last?.outcome == .take)
        #expect(rig.host.layoutRollback(id: "5").ok)
        var newer = first
        newer.export = "newer"
        newer.windows[0].editedAt = boxEdit + 1
        #expect(try #require(rig.host.layoutImport(newer, id: "6").receipt).items.first?.outcome == .take)
    }

    /// D16: after an older kore-host ran since the switch, the box's layout stays, `refill` says
    /// so, and a Mac's fill takes only windows the box has no layout for.
    @Test func afterADowngradeTheBoxsLayoutStaysAndAMacFillsGaps() throws {
        let (rig, _) = try rig()
        defer { rig.finish() }
        let other = rig.root.appendingPathComponent("other")
        try FileManager.default.createDirectory(at: other, withIntermediateDirectories: true)
        try HostConfig(folders: [rig.folder.path, other.path]).save(rig.paths.config)
        rig.restart()
        try rig.host.start()
        let a = try #require(rig.host.newChat(folder: rig.folder.path, provider: "claude", modelId: nil))
        let b = try #require(rig.host.newChat(folder: rig.folder.path, provider: "claude", modelId: nil))
        let made = LayoutExport(
            export: "first", dryRun: false,
            windows: [LayoutWindow(folder: rig.folder.path, chatIds: [b.id, a.id], editedAt: 1, order: [LayoutWindow.chatTab(b.id), LayoutWindow.chatTab(a.id)])])
        #expect(rig.host.layoutImport(made, id: "1").ok)
        // Downgraded a while: an older box rewrote a record.
        rig.host.stop()
        let meta = rig.paths.chats.appendingPathComponent(a.id).appendingPathComponent("meta.json")
        var record = try #require(try JSONSerialization.jsonObject(with: Data(contentsOf: meta)) as? [String: Any])
        record["writer"] = nil
        try JSONSerialization.data(withJSONObject: record).write(to: meta)
        rig.restart()
        try rig.host.start()
        #expect(rig.host.layoutState.active && rig.host.layoutState.refill == true)
        #expect(win(rig)?.tabs.compactMap(\.chatId) == [b.id, a.id])
        let fill = LayoutExport(
            export: "fill", dryRun: false,
            windows: [
                LayoutWindow(folder: rig.folder.path, chatIds: [a.id, b.id], editedAt: 50),
                LayoutWindow(folder: other.path, chatIds: [], editedAt: 50, open: false),
            ], fill: true)
        let receipt = try #require(rig.host.layoutImport(fill, id: "2").receipt)
        #expect(receipt.items.map(\.outcome) == [.keepBox, .take] && rig.host.layoutState.refill == nil)
        #expect(win(rig)?.tabs.compactMap(\.chatId) == [b.id, a.id] && rig.host.isClosed(other.path))
    }

    /// D4 C: once switched, any viewer orders, groups and boards the box's windows; a deleted
    /// group is a tombstone no import brings back; `chat.reminder` sets and clears.
    @Test func intentsChangeTheBoxsWindows() throws {
        let (rig, _) = try rig()
        defer { rig.finish() }
        let a = try #require(rig.host.newChat(folder: rig.folder.path, provider: "claude", modelId: nil))
        let b = try #require(rig.host.newChat(folder: rig.folder.path, provider: "claude", modelId: nil))
        let c = try #require(rig.host.newChat(folder: rig.folder.path, provider: "claude", modelId: nil))
        #expect(apply(rig, .chatReminder, ControlArgs(chatId: a.id, reminder: LinkReminder(at: 4_000_000_000_000))).message == LayoutResult.notYet)
        #expect(rig.host.layoutImport(LayoutExport(export: "e", dryRun: false, windows: [LayoutWindow(folder: rig.folder.path, chatIds: [a.id, b.id, c.id], editedAt: 1)]), id: "1").ok)
        let windowId = try #require(win(rig)?.id)

        let made = apply(rig, .groupSet, ControlArgs(tabId: LayoutWindow.chatTab(c.id), groupId: "new"))
        let group = try #require(made.tabId)
        #expect(made.ok && win(rig)?.groups?.first?.color == "blue")
        #expect(apply(rig, .groupSet, ControlArgs(tabId: LayoutWindow.chatTab(a.id), groupId: group)).ok)
        #expect(win(rig)?.tabs.map(\.chatId) == [b.id, c.id, a.id] && win(rig)?.tabs.filter { $0.groupId == group }.count == 2)
        #expect(apply(rig, .groupEdit, ControlArgs(groupId: group, name: "Review", color: "rose", folded: true)).ok)
        #expect(win(rig)?.groups == [LinkGroup(id: group, name: "Review", color: "rose", folded: true)])
        #expect(apply(rig, .groupEdit, ControlArgs(groupId: group, color: "plaid")).code == .invalid)
        #expect(apply(rig, .tabMove, ControlArgs(tabId: LayoutWindow.chatTab(b.id), index: 2)).ok)
        #expect(win(rig)?.tabs.map(\.chatId) == [c.id, a.id, b.id])
        // Dropped inside a group's run it joins; out of its group it goes after the group.
        #expect(apply(rig, .tabMove, ControlArgs(tabId: LayoutWindow.chatTab(b.id), index: 1)).ok)
        #expect(win(rig)?.tabs.map(\.chatId) == [c.id, b.id, a.id] && win(rig)?.tabs.filter { $0.groupId == group }.count == 3)
        #expect(apply(rig, .groupSet, ControlArgs(tabId: LayoutWindow.chatTab(b.id))).ok)
        #expect(win(rig)?.tabs.map(\.chatId) == [c.id, a.id, b.id] && win(rig)?.tabs.filter { $0.groupId == group }.count == 2)

        let board = try #require(apply(rig, .boardNew, ControlArgs(windowId: windowId)).tabId)
        #expect(apply(rig, .boardAttach, ControlArgs(chatId: b.id, boardTabId: board)).ok)
        #expect(apply(rig, .boardAttach, ControlArgs(chatId: c.id, boardTabId: board, sectionId: "new")).ok)
        var shown = try #require(win(rig)?.tabs.first { $0.id == board }?.board)
        #expect(shown.sections.map(\.chatIds) == [[b.id], [c.id]] && win(rig)?.tabs.compactMap(\.chatId) == [a.id])
        #expect(apply(rig, .boardSection, ControlArgs(name: "Later", boardTabId: board, sectionId: shown.sections[1].id)).ok)
        #expect(apply(rig, .boardSection, ControlArgs(boardTabId: board, sectionId: shown.sections[0].id, remove: true)).ok)
        shown = try #require(win(rig)?.tabs.first { $0.id == board }?.board)
        #expect(shown.sections.map(\.name) == ["Later"] && shown.sections[0].chatIds == [c.id, b.id])
        #expect(apply(rig, .boardDetach, ControlArgs(chatId: b.id, boardTabId: board)).ok)
        #expect(win(rig)?.tabs.map { $0.chatId ?? $0.id } == [a.id, board, b.id])

        #expect(apply(rig, .groupUngroup, ControlArgs(groupId: group)).ok && win(rig)?.groups == nil)
        #expect(rig.host.layoutStore.layout.deletedGroups == [group])
        var back = rig.host.layoutExport()
        back.export = "resurrect"
        back.keep = .mac
        back.windows[0].editedAt = Int64.max / 2
        back.windows[0].groups = [LayoutGroup(id: group, name: "Review", color: "rose", tabIds: [LayoutWindow.chatTab(a.id)])]
        #expect(rig.host.layoutImport(back, id: "2").ok && win(rig)?.groups == nil)

        #expect(apply(rig, .chatReminder, ControlArgs(chatId: a.id, reminder: LinkReminder(at: 4_000_000_000_000))).ok && a.record.reminderGen == 1)
        #expect(apply(rig, .chatReminder, ControlArgs(chatId: a.id)).ok && a.record.reminder == nil && a.record.reminderGen == 2)
        // Closed and reopened, a window comes back.
        #expect(apply(rig, .windowClose, ControlArgs(windowId: windowId, force: true)).ok && apply(rig, .windowReopen, ControlArgs()).windowId == windowId)
    }

    /// The wire: `layout` in a snapshot's extras, a reminder in `chat.reminder`, a peer from
    /// before reads the rest; the policy's bounds.
    @Test func theWireCarriesTheLayoutState() throws {
        let state = LayoutState(mode: "active", generation: 3, by: "MacBook", refill: true, forgotten: ["/srv"])
        let snapshot = LinkMessage.snapshot(rev: 1, windows: [], chats: [], extras: LinkExtras(layout: state))
        guard case .snapshot(_, _, _, let extras) = try LinkMessage.decode(JSONEncoder().encode(snapshot)) else { Issue.record("not a snapshot"); return }
        #expect(extras?.layout == state)
        let args = ControlArgs(chatId: "c1", reminder: LinkReminder(at: 5, zone: "Asia/Kolkata"))
        #expect(try JSONDecoder().decode(ControlArgs.self, from: JSONEncoder().encode(args)).reminder?.zone == "Asia/Kolkata")
        #expect(LinkPolicy.checkBox(.chatReminder, ControlArgs(chatId: "c1", reminder: LinkReminder(at: 5, zone: "../x")), nil, control: .standard) != .allow)
        #expect(LinkPolicy.checkBox(.layoutRollback, ControlArgs(), nil, control: .standard) != .allow)
        #expect(LinkPolicy.checkBox(.groupEdit, ControlArgs(groupId: "g", name: "a\nb"), nil, control: .standard) != .allow)
        #expect(LinkPolicy.checkBox(.boardSection, ControlArgs(name: "x", boardTabId: "b", sectionId: "s", remove: true), nil, control: .standard) != .allow)
        #expect(LinkPolicy.checkBox(.tabMove, ControlArgs(tabId: "t_c1", index: 1), nil, control: .standard) == .allow)
        #expect(ControlKind.layoutRollback.route == .layout(.layoutRollback) && ControlKind.chatReminder.route == .layout(.chatReminder))
    }
}
