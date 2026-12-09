import AgentTools
import Foundation
import KoreCore
import Testing

@testable import KoreHost
@testable import LinkProtocol
@testable import src

/// 0.3.14 S6c on the box (the replica plan's S6 row; F20, D3, D9, the parity table's rows 10, 11
/// and 33): once the box lays out its windows, what a box chat opens is placed in its box window
/// by the Mac's rules, `kore_arrange` arranges it, a box chat's reminder is the box's to set,
/// clear and list, and a window a chat needs is made on the box. Before the switch, all of it
/// stays the Mac's.
@Suite("replica S6c on the box", .serialized, .ownClock, .timeLimit(.minutes(1)))
@MainActor
struct ReplicaS6cTests {
    func rig(folders extra: Int = 0) throws -> HostRig {
        let rig = try HostRig()
        rig.host.sessionEnv["HOME"] = rig.root.path
        var folders = [rig.folder.path]
        for i in 0..<extra {
            let other = rig.root.appendingPathComponent("other\(i)")
            try FileManager.default.createDirectory(at: other, withIntermediateDirectories: true)
            folders.append(other.path)
        }
        try HostConfig(folders: folders).save(rig.paths.config)
        if extra > 0 {
            rig.restart()
            rig.host.sessionEnv["HOME"] = rig.root.path
        }
        try rig.host.start()
        rig.host.services.backend = { _, _ in StreamStandIn() }
        return rig
    }

    func new(_ rig: HostRig, _ folder: String? = nil) throws -> HostChat {
        try #require(rig.host.newChat(folder: folder ?? rig.folder.path, provider: "claude", modelId: nil))
    }

    /// The switch, the box's window as it is now.
    func switched(_ rig: HostRig, _ chats: [HostChat]) {
        let window = LayoutWindow(folder: rig.folder.path, chatIds: chats.map(\.id), editedAt: 1)
        #expect(rig.host.layoutImport(LayoutExport(export: "e1", dryRun: false, windows: [window], box: rig.host.deviceId), id: "1").ok)
    }

    func call(_ rig: HostRig, _ hc: HostChat, _ tool: String, _ args: [String: Any] = [:]) async -> (ok: Bool, message: String, data: [String: Any]) {
        let line = await rig.host.arsenalCall(hc, tool, args)
        let object = (try? JSONSerialization.jsonObject(with: line)) as? [String: Any] ?? [:]
        let data = object["data"] as? [String: Any] ?? [:]
        return (object["ok"] as? Bool == true, (data["message"] ?? object["message"]) as? String ?? "", data)
    }

    func apply(_ rig: HostRig, _ kind: ControlKind, _ args: ControlArgs) -> LinkMessage.Result {
        rig.host.apply(.control(kind, args), id: kind.rawValue, control: .full) { _ in } ?? .init(id: "", ok: false)
    }

    func win(_ rig: HostRig, _ folder: String? = nil) -> LinkWindow? {
        let id = HostDaemon.windowID(folder ?? rig.folder.path)
        return rig.host.windows.first { $0.id == id }
    }

    func tabs(_ rig: HostRig) -> [String] { win(rig)?.tabs.compactMap(\.chatId) ?? [] }

    func made(_ rig: HostRig, after: Set<String>) -> HostChat? { rig.host.chats.first { !after.contains($0.id) } }

    /// F20 (row 33): a chat an agent opens sits just after its opener, past what it opened there
    /// already, and joins or makes the group it names (made by the caller, `madeBy`); a user's
    /// group takes it but keeps its own; before the switch none of it is the box's.
    @Test func whatABoxChatOpensSitsBesideIt() async throws {
        let rig = try rig()
        defer { rig.finish() }
        let lead = try new(rig)
        let other = try new(rig)
        rig.host.arsenalSaid("drive", lead)
        #expect(!rig.host.answersHere(lead, "kore_arrange", ["tabs": [AgentRefs.short(other.id)]], mac: true))
        switched(rig, [lead, other])
        #expect(rig.host.answersHere(lead, "kore_arrange", ["tabs": [AgentRefs.short(other.id)]], mac: true))

        var seen = Set(rig.host.chats.map(\.id))
        let first = await call(rig, lead, "kore_new_chat")
        let one = try #require(made(rig, after: seen))
        #expect(first.ok && tabs(rig) == [lead.id, one.id, other.id], "\(first.message)")
        seen.insert(one.id)
        let second = await call(rig, lead, "kore_new_chat", ["group": "Work"])
        let two = try #require(made(rig, after: seen))
        #expect(second.ok && second.message.hasSuffix("In group “Work”."), "\(second.message)")
        #expect(tabs(rig) == [lead.id, one.id, two.id, other.id])
        let work = try #require(win(rig)?.groups?.first)
        #expect(work.name == "Work" && work.madeBy == lead.id && rig.host.layoutStore.layout.windows.first?.byBox == true)
        seen.insert(two.id)
        // Past the group it made, too.
        _ = await call(rig, lead, "kore_new_chat")
        let three = try #require(made(rig, after: seen))
        #expect(tabs(rig) == [lead.id, one.id, two.id, three.id, other.id])
        seen.insert(three.id)
        // `to` places it; one that names nothing says so, and it stays where it opened.
        _ = await call(rig, lead, "kore_new_chat", ["to": "start"])
        let four = try #require(made(rig, after: seen))
        #expect(tabs(rig).first == four.id)
        seen.insert(four.id)
        let lost = await call(rig, lead, "kore_new_chat", ["to": "after:zzzz"])
        #expect(lost.ok && lost.message.contains("No tab or group zzzz in this window."), "\(lost.message)")

        // The list says the group and who made it.
        let listed = await call(rig, lead, "kore_list_chats")
        let windows = listed.data["windows"] as? [[String: Any]] ?? []
        let groups = windows.first?["groups"] as? [[String: Any]] ?? []
        #expect(groups.first?["name"] as? String == "Work" && groups.first?["by"] as? String == AgentRefs.short(lead.id) && groups.first?["tabs"] as? [String] == [AgentRefs.short(two.id)])

        // A user's group (a viewer's): it takes a tab, but nothing of it moves without an ask.
        let users = apply(rig, .groupSet, ControlArgs(tabId: LayoutWindow.chatTab(other.id), groupId: "new"))
        let theirs = try #require(users.tabId)
        #expect(win(rig)?.groups?.first { $0.id == theirs }?.madeBy == nil)
        let out = await call(rig, lead, "kore_arrange", ["tabs": [AgentRefs.short(other.id)], "group": ""])
        #expect(!out.ok && out.message.contains("is the user's group"), "\(out.message)")
        let asked = await call(rig, lead, "kore_arrange", ["tabs": [AgentRefs.short(other.id)], "group": "", "asked": true])
        #expect(asked.ok && asked.message.hasPrefix(HostDaemon.boxName + " · "), "\(asked.message)")
        #expect(win(rig)?.groups?.contains { $0.id == theirs } == false)
        // Folded, renamed and moved: a group the caller made.
        let folded = await call(rig, lead, "kore_arrange", ["group": "Work", "fold": true, "to": "end"])
        #expect(folded.ok && folded.message.hasSuffix("[Work, folded: \(AgentRefs.short(two.id))]"), "\(folded.message)")
        #expect(win(rig)?.groups?.first { $0.name == "Work" }?.folded == true && tabs(rig).last == two.id)
    }

    /// The user's acts on a group a chat made make it theirs (`Workspace.userTookOver`): a rename
    /// or a colour, not a fold; a tab the user moves into a group of theirs is theirs too.
    @Test func aViewersRenameMakesAGroupTheUsers() async throws {
        let rig = try rig()
        defer { rig.finish() }
        let lead = try new(rig)
        rig.host.arsenalSaid("drive", lead)
        switched(rig, [lead])
        _ = await call(rig, lead, "kore_new_chat", ["group": "Help"])
        let helper = try #require(rig.host.chats.first { $0 !== lead })
        let group = try #require(win(rig)?.groups?.first)
        #expect(helper.isHelper(of: lead.id) && group.madeBy == lead.id)
        #expect(apply(rig, .groupEdit, ControlArgs(groupId: group.id, folded: true)).ok)
        #expect(helper.isHelper(of: lead.id) && win(rig)?.groups?.first?.madeBy == lead.id)
        #expect(apply(rig, .groupEdit, ControlArgs(groupId: group.id, name: "Mine")).ok)
        #expect(!helper.isHelper && win(rig)?.groups?.first?.madeBy == nil)
    }

    /// D9, D10 (row 11): from the switch the box keeps its chats' reminders, so an agent sets,
    /// lists and clears them on the box: its own at Off too, the user's never; before it they
    /// are the Mac's.
    @Test func theBoxKeepsItsChatsRemindersFromTheSwitch() async throws {
        let rig = try rig()
        defer { rig.finish() }
        let lead = try new(rig)
        let other = try new(rig)
        #expect(!rig.host.answersHere(lead, "kore_remind", ["after": "45m"], mac: true))
        switched(rig, [lead, other])
        // At Off: its own reminder only, here.
        #expect(rig.host.answersHere(lead, "kore_remind", ["after": "45m"], mac: true))
        #expect(!rig.host.answersHere(lead, "kore_list_chats", [:], mac: true))
        let set = await call(rig, lead, "kore_remind", ["after": "45m", "note": "check the build"])
        #expect(set.ok && set.message.hasPrefix("Reminder on this chat for "), "\(set.message)")
        let slot = try #require(lead.record.reminder)
        #expect(slot.note == "check the build" && slot.by == HostDaemon.title(lead.title) && slot.zone != nil && lead.record.reminderGen == 1)
        #expect(rig.host.boxReminders.waitsUntil != nil)
        let refused = await call(rig, lead, "kore_remind", ["chat": AgentRefs.short(other.id), "after": "1h"])
        #expect(!refused.ok)

        let listed = await call(rig, lead, "kore_reminders")
        let rows = listed.data["reminders"] as? [[String: Any]] ?? []
        #expect(rows.count == 1 && rows.first?["chat"] as? String == lead.id && rows.first?["note"] as? String == "check the build")

        // Another chat's needs Own; the user's (a viewer's) no agent changes.
        rig.host.arsenalSaid("drive", lead)
        #expect(apply(rig, .chatReminder, ControlArgs(chatId: other.id, reminder: LinkReminder(at: 4_000_000_000_000))).ok)
        let theirs = await call(rig, lead, "kore_remind", ["chat": AgentRefs.short(other.id), "after": "1h"])
        #expect(!theirs.ok && theirs.message.hasPrefix("The user set this chat's reminder"), "\(theirs.message)")
        let clearTheirs = await call(rig, lead, "kore_remind_clear", ["chat": AgentRefs.short(other.id)])
        #expect(!clearTheirs.ok && other.record.reminder != nil)
        let cleared = await call(rig, lead, "kore_remind_clear")
        #expect(cleared.ok && lead.record.reminder == nil && lead.record.reminderGen == 2, "\(cleared.message)")
        let none = await call(rig, lead, "kore_remind_clear")
        #expect(none.ok && none.message == "This chat has no reminder.")
    }

    /// D3: a chat that needs a window that isn't open makes it on the box (made there, not a
    /// default); its viewers see it in the windows, and the box sends nothing to open it.
    @Test func aWindowAChatNeedsIsMadeOnTheBox() async throws {
        let rig = try rig(folders: 1)
        defer { rig.finish() }
        let lead = try new(rig)
        rig.host.arsenalSaid("device", until: Int64((HostChat.now().timeIntervalSince1970 + 3600) * 1000), lead)
        switched(rig, [lead])
        let elsewhere = rig.root.appendingPathComponent("other0").path
        // Its window closed: nothing of it on the box.
        #expect(apply(rig, .windowClose, ControlArgs(windowId: HostDaemon.windowID(elsewhere))).ok)
        #expect(win(rig, elsewhere) == nil && !rig.host.layoutStore.layout.windows.contains { $0.folder == elsewhere })
        let opened = await call(rig, lead, "kore_new_chat", ["folder": elsewhere])
        #expect(opened.ok, "\(opened.message)")
        let kept = try #require(rig.host.layoutStore.layout.windows.first { $0.folder == elsewhere })
        #expect(kept.byBox == true && kept.editedAt > 0 && win(rig, elsewhere)?.tabs.count == 1)
    }

    /// Legacy writes once the box lays out its windows: an explicit act is translated (an older
    /// Mac's new chat with a group of its own is opened at the end), the layout refused (S6a).
    @Test func anOlderMacsNewChatIsTranslated() throws {
        let rig = try rig()
        defer { rig.finish() }
        let lead = try new(rig)
        switched(rig, [lead])
        let result = apply(rig, .chatNew, ControlArgs(provider: "claude", place: ChatPlace(groupId: "mac-group"), folder: rig.folder.path))
        #expect(result.ok && tabs(rig).count == 2 && tabs(rig).first == lead.id && win(rig)?.groups == nil)
    }

    /// `board.close` (as a Mac's board tab closing): the board goes, its chats back to tabs where
    /// it was, still open; any viewer may, as with the other board commands.
    @Test func aClosedBoardGivesItsChatsBack() throws {
        let rig = try rig()
        defer { rig.finish() }
        let a = try new(rig)
        let b = try new(rig)
        let c = try new(rig)
        switched(rig, [a, b, c])
        let windowId = try #require(win(rig)?.id)
        let made = apply(rig, .boardNew, ControlArgs(windowId: windowId))
        let board = try #require(made.tabId)
        #expect(apply(rig, .boardAttach, ControlArgs(chatId: b.id, boardTabId: board)).ok)
        #expect(apply(rig, .tabMove, ControlArgs(tabId: board, index: 1)).ok)
        #expect(win(rig)?.tabs.map(\.id) == [LayoutWindow.chatTab(a.id), board, LayoutWindow.chatTab(c.id)])
        #expect(apply(rig, .boardClose, ControlArgs(boardTabId: board)).ok)
        #expect(win(rig)?.tabs.map(\.id) == [LayoutWindow.chatTab(a.id), LayoutWindow.chatTab(b.id), LayoutWindow.chatTab(c.id)])
        #expect(rig.host.layoutStore.layout.windows.first?.boards?.isEmpty != false && rig.host.chat(b.id) != nil)
        #expect(apply(rig, .boardClose, ControlArgs(boardTabId: board)).code == .goneTab)
        #expect(ControlKind.boardClose.route == .window(.boardClose) && LinkAsk.allows(.boardClose))
        #expect(LinkPolicy.checkBox(.boardClose, ControlArgs(), nil, control: .standard) != .allow)
    }

    /// The strip's rules, as the Mac's: a tab dropped inside another group's run lands past it;
    /// a group's tabs past its first run leave it; a group with no tabs goes.
    @Test func theStripKeepsGroupsTogether() {
        var strip = ArsenalStrip(
            tabs: ["a", "b", "c", "d"], groups: [.init(id: "g", name: "G", color: "blue")], member: ["b": "g", "c": "g"], names: ["a": "a", "b": "b", "c": "c", "d": "d"])
        strip.moveTab("d", to: 2, group: nil)
        #expect(strip.tabs == ["a", "b", "c", "d"] && strip.member["d"] == nil)
        strip.moveTab("c", to: 3, group: nil)
        #expect(strip.tabs == ["a", "b", "d", "c"] && strip.member["c"] == nil)
        strip.removeFromGroup("b")
        #expect(strip.groups.isEmpty && strip.member.isEmpty)
        #expect(strip.settle("a", to: "middle", caller: nil, made: { _ in false }, helper: { _ in false }) == ArsenalStrip.placeRefusal("middle"))
    }
}
