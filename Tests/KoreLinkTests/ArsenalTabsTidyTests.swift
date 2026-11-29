import AppKit
import Foundation
import Testing

@testable import KoreLink
@testable import KoreUI
@testable import LinkProtocol
@testable import src

/// Tabs an agent opens are its own, like sub-agents (the owner via Kore-main, 2026-11-30): each
/// opens beside the chat that opened it, knows that chat and the turn it was opened in, is listed
/// as that chat's, and is the user's once they take it over. A rollback past that turn unlinks it.
extension AgentChannelTests.ArsenalParityTests {
    /// The turn `chat` is in: a user message with CLI id `id` (`Chat.arsenalTurn`).
    func turn(_ chat: Chat, _ id: String) {
        chat.transcriptView.apply(.userMessage(text: "do \(id)", attachments: [], id: id))
    }

    /// The window's tabs as short ids, a group's in brackets: "a b [task: c d] e".
    func strip(_ window: Workspace) -> String {
        window.arsenalOrderLine().split(separator: ":", maxSplits: 1).last.map { String($0).trimmingCharacters(in: .whitespaces) }?
            .replacingOccurrences(of: "*", with: "") ?? ""
    }

    func opened(_ said: (ok: Bool, text: String)) -> String { data(said.text)["short"] as? String ?? "?" }

    func chat(_ short: String) -> Chat? { AgentReads.chatsByID().values.first { AgentReads.short($0.id.uuidString) == short } }

    /// Two of the user's tabs in a group of theirs, after the target: what no agent moves.
    func usersGroup(_ window: Workspace) -> (group: UUID, tabs: [ChatTab]) {
        let tabs = (0..<2).map { _ in
            let tab = ChatTab()
            tab.chat = Chat(provider: Registry.provider("claude")!, folder: window.folder)
            window.tabs.append(tab)
            return tab
        }
        let group = window.newGroup(with: tabs)!
        window.rename(group: group, to: "Mine")
        return (group, tabs)
    }

    @Test(arguments: clis)
    func aTabItOpensSitsBesideItIsItsOwnAndTheUsersOnceTakenOver(_ cli: String) async throws {
        let rig = try remindRig(cli)
        defer { finishRemind(rig) }
        rig.open(.drive)
        let mine = usersGroup(rig.mac)
        let (a, t) = (short(rig.macCaller), short(rig.macTarget))
        let (u1, u2) = (Workspace.arsenalShort(mine.tabs[0].chat!), Workspace.arsenalShort(mine.tabs[1].chat!))
        turn(rig.macCaller, "t1")

        // One, then another: beside it, in the order they came, the target and the user's group after.
        let one = opened(await call(rig, mac: true, "kore_new_chat", ["silent": true]))
        let two = opened(await call(rig, mac: true, "kore_new_chat", ["silent": true]))
        #expect(strip(rig.mac) == "\(a) \(one) \(two) \(t) [Mine: \(u1) \(u2)]")
        // Several for one task: their group, beside it, past what it opened already.
        let three = opened(await call(rig, mac: true, "kore_new_chat", ["silent": true, "group": "task"]))
        let four = opened(await call(rig, mac: true, "kore_new_chat", ["silent": true, "group": "task"]))
        #expect(strip(rig.mac) == "\(a) \(one) \(two) [task: \(three) \(four)] \(t) [Mine: \(u1) \(u2)]")
        // Where it says.
        let five = opened(await call(rig, mac: true, "kore_new_chat", ["silent": true, "to": "end"]))
        #expect(strip(rig.mac) == "\(a) \(one) \(two) [task: \(three) \(four)] \(t) [Mine: \(u1) \(u2)] \(five)")
        let bad = await call(rig, mac: true, "kore_new_chat", ["silent": true, "to": "middle"])
        #expect(bad.ok && message(bad.text).contains("to is start, end, before:<tab or group> or after:<tab or group>."), "\(bad)")
        // The user's group as it was.
        let users = try #require(rig.mac.tabGroups.group(mine.group))
        #expect(users.name == "Mine" && users.madeBy == nil && rig.mac.members(of: mine.group).map(\.id) == mine.tabs.map(\.id))

        // Each knows who opened it, and in which turn.
        let key = Workspace.openerKey(rig.macCaller)
        #expect(chat(one)?.opener == ArsenalOpener(by: key, turn: "t1"))
        #expect(rig.macTarget.opener == nil)
        // Listed: who opened it, and mine for the caller.
        let rows = data(await call(rig, mac: true, "kore_list_chats").text)["chats"] as? [[String: Any]] ?? []
        let row = { (short: String) in rows.first { $0["short"] as? String == short } ?? [:] }
        #expect(row(one)["openedBy"] as? String == a && row(one)["mine"] as? Bool == true)
        #expect(row(t)["openedBy"] == nil && row(t)["mine"] == nil && row(a)["own"] as? Bool == true)

        // Kept across a relaunch with its tab.
        let saved = try #require(rig.mac.saved.tabs.first { $0.opener != nil })
        let back = try JSONDecoder().decode(Workspace.Saved.Tab.self, from: JSONEncoder().encode(saved))
        #expect(Workspace.tab(back, in: rig.mac.folder).chat?.opener == ArsenalOpener(by: key, turn: "t1"))

        // Taken over: put in the user's own group, or typed in.
        let oneTab = try #require(rig.mac.tab(of: chat(one)!))
        rig.mac.add(oneTab, to: mine.group)
        rig.mac.userTookOver([oneTab])
        #expect(chat(one)?.opener == nil)
        let twoChat = try #require(chat(two))
        twoChat.draft = "mine now"
        twoChat.send()
        #expect(twoChat.opener == nil)
        // An agent's own group isn't the user's: a tab in it stays the agent's.
        rig.mac.userTookOver([rig.mac.tab(of: chat(three)!)!])
        #expect(chat(three)?.opener?.by == key)
        // A group the user makes theirs (renamed) takes its tabs with it.
        let task = try #require(rig.mac.tabGroups.group(of: rig.mac.tab(of: chat(three)!)!.id))
        rig.mac.rename(group: task.id, to: "Kept")
        #expect(chat(three)?.opener == nil && chat(four)?.opener == nil)
    }

    /// A caller in a group: its tabs open after the group, not inside it; from a box chat, in the
    /// box's window beside it.
    @Test(arguments: clis)
    func aCallerInAGroupOpensAfterItAndABoxChatBesideItself(_ cli: String) async throws {
        let rig = try remindRig(cli)
        defer { finishRemind(rig) }
        rig.open(.drive)
        let group = try #require(rig.mac.newGroup(with: [rig.mac.tabs[0], rig.mac.tabs[1]]))
        let (a, t) = (short(rig.macCaller), short(rig.macTarget))
        turn(rig.macCaller, "t1")
        let one = opened(await call(rig, mac: true, "kore_new_chat", ["silent": true]))
        #expect(strip(rig.mac) == "[\(rig.mac.arsenalGroupName(rig.mac.tabGroups.group(group)!)): \(a) \(t)] \(one)")

        turn(rig.boxCaller, "b1")
        let said = await call(rig, mac: false, "kore_new_chat", ["silent": true])
        let boxed = opened(said)
        #expect(strip(rig.box) == "\(short(rig.boxCaller)) \(boxed) \(short(rig.boxTarget))", "\(said)")
        #expect(chat(boxed)?.opener == ArsenalOpener(by: "bc1", turn: "b1"))
    }

    /// A rollback past the turn that opened them: those tabs stop reporting back and are no longer
    /// its; its asks from that turn end; the ones still working are offered to Stop, and Stop
    /// stops them. A tab from an earlier turn stays its own. What the cut turn did is said.
    @Test(arguments: clis)
    func aRollbackPastItsTurnLetsItsTabsGo(_ cli: String) async throws {
        let rig = try remindRig(cli)
        defer { finishRemind(rig) }
        rig.open(.drive)
        AgentGrants.set(.drive, chat: rig.macTarget.id.uuidString)
        turn(rig.macCaller, "t1")
        let early = opened(await call(rig, mac: true, "kore_new_chat", ["silent": true, "text": "early"]))
        turn(rig.macCaller, "t2")
        let busy = opened(await call(rig, mac: true, "kore_new_chat", ["silent": true, "text": "work"]))
        let idle = opened(await call(rig, mac: true, "kore_new_chat", ["silent": true, "text": "more"]))
        let asked = data(await call(rig, mac: true, "kore_ask", ["chat": short(rig.macTarget), "text": "why?"]).text)
        let askId = try #require(asked["ask"] as? String, "\(asked)")
        #expect(await call(rig, mac: true, "kore_send", ["chat": short(rig.macTarget), "text": "note"]).ok)
        let (b, i, e) = try (#require(chat(busy)), #require(chat(idle)), #require(chat(early)))
        for helper in [b, i, e] { #expect(helper.arsenalReportTo == rig.macCaller.id) }
        b.status.setRunning(true)
        i.status.setRunning(false)

        let entry = try #require(rig.macCaller.transcriptView.entries.first { $0.source == "t2" })
        rig.macCaller.rollBack(entry)
        for _ in 0..<200 where rig.macCaller.isRollingBack { await Task.yield() }
        #expect(!rig.macCaller.isRollingBack)
        // Unlinked: no report, no longer its; the earlier one is still its own.
        #expect(b.arsenalReportTo == nil && i.arsenalReportTo == nil && b.opener == nil && i.opener == nil)
        #expect(e.arsenalReportTo == rig.macCaller.id && e.opener?.turn == "t1")
        #expect(ArsenalAsks.shared.asks[askId]?.ended == .cancelled)
        // The one still working offered; the line says what the cut turn did that stays done.
        #expect(rig.macCaller.rollbackOrphans.map(\.id) == [b.id])
        #expect(rig.macCaller.rollbackOrphansLine == "1 chat it opened is still working")
        let notices = rig.macCaller.transcriptView.entries.filter { $0.kind == .notice }.map(\.text)
        #expect(notices.contains("Still done: 1 message to another chat"), "\(notices)")
        rig.macCaller.stopRollbackOrphans()
        #expect(rig.macCaller.rollbackOrphans.isEmpty && rig.macCaller.rollbackOrphansLine == nil)
    }

    /// A box chat's rollback, as the Mac holds its tabs: the same unlinking, by the box chat's id.
    @Test(arguments: clis)
    func aBoxChatsRollbackLetsItsTabsGoToo(_ cli: String) async throws {
        let rig = try remindRig(cli)
        defer { finishRemind(rig) }
        rig.open(.drive)
        turn(rig.boxCaller, "b1")
        let helper = opened(await call(rig, mac: false, "kore_new_chat", ["silent": true]))
        let h = try #require(chat(helper))
        #expect(h.opener == ArsenalOpener(by: "bc1", turn: "b1"))
        // Its message taken (no box here to start its CLI): it reports to the box chat.
        h.arsenalReportTo = rig.boxCaller.id
        h.status.setRunning(true)
        rig.boxCaller.afterRollback(cut: ["b1"], stillDone: nil)
        #expect(h.opener == nil && h.arsenalReportTo == nil && rig.boxCaller.rollbackOrphans.map(\.id) == [h.id])
        rig.boxCaller.keepRollbackOrphans()
        #expect(rig.boxCaller.rollbackOrphans.isEmpty && h.isBusy)
    }

    /// "Still done": commits and pushes the cut turns ran (finished, not failed or stopped), and
    /// what their agent did through Arsenal; nothing only mentioned.
    @Test func whatACutTurnDidIsSaid() {
        func tool(_ input: String, done: Bool = true, error: Bool = false) -> TranscriptLog.Entry {
            var entry = TranscriptLog.Entry(kind: .tool, text: String(input.prefix(20)), toolName: "Bash")
            entry.input = input
            entry.done = done
            entry.isError = error
            return entry
        }
        let tools = [
            tool("git add -A && git commit -m one"), tool("cd repo; GIT_AUTHOR_DATE=x git -C sub commit -m two && git push origin main"),
            tool("git commit -m failed", error: true), tool("git commit -m running", done: false), tool("echo git commit; git log --grep commit"),
        ]
        let deeds = [ArsenalDeed(turn: "t", kind: .message), ArsenalDeed(turn: "t", kind: .message), ArsenalDeed(turn: "t", kind: .close)]
        #expect(Chat.stillDoneLine(tools: tools, deeds: deeds) == "Still done: 2 commits, 1 push, 2 messages to other chats, 1 tab closed")
        #expect(Chat.stillDoneLine(tools: [tool("ls")], deeds: []) == nil)
        var search = tool("git commit")
        search.toolName = "Grep"
        #expect(Chat.stillDoneLine(tools: [search], deeds: []) == nil, "a search isn't a commit")
        #expect(Chat.gitRuns("commit", in: "/usr/bin/git -c user.name=x commit -m y") == 1)
    }
}
