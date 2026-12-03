import AgentTools
import AppKit
import Foundation
import HostClient
import KoreCore
@testable import LinkProtocol
@testable import src
import Testing

@testable import KoreLink
@testable import KoreUI

/// A clock moved by hand, for reminders' one timer.
@MainActor
final class RemindClock: AwakeClock {
    var now = Date(timeIntervalSince1970: 1_793_000_000)
    private var due: [(at: Date, id: Int, action: @MainActor () -> Void)] = []
    private var next = 0
    private let cancelled = Cancelled()

    func at(_ date: Date, _ action: @escaping @MainActor () -> Void) -> AwakeTimer {
        next += 1
        let id = next
        due.append((date, id, action))
        let cancelled = cancelled
        return AwakeTimer { cancelled.add(id) }
    }

    func advance(by seconds: TimeInterval) {
        let end = now.addingTimeInterval(seconds)
        while let first = due.filter({ $0.at <= end && !cancelled.contains($0.id) }).min(by: { $0.at < $1.at }) {
            due.removeAll { $0.id == first.id }
            now = max(now, first.at)
            first.action()
        }
        now = end
    }

    private final class Cancelled: @unchecked Sendable {
        private var ids: Set<Int> = []
        private let lock = NSLock()
        func add(_ id: Int) { lock.withLock { _ = ids.insert(id) } }
        func contains(_ id: Int) -> Bool { lock.withLock { ids.contains(id) } }
    }
}

/// Reminders through Arsenal (the owner via Kore-main, 2026-11-30): a chat sets its own reminder at
/// any tier, Off too ("not mandatory on a chat but doable nonetheless when I say"); another chat's
/// at Workspace (never a freer one's), another device's at Device; one a chat, 1 min to 7
/// days off, the user's own left alone, and a due one wakes no one. A Mac chat calls as `kore mcp`
/// does, a box chat as kore-host passes its calls to the Mac.
extension AgentChannelTests.ArsenalParityTests {
    /// The rig with names, the clock at 18:00 today, and each caller freer than the chat beside it.
    func remindRig(_ cli: String) throws -> Rig {
        let rig = try Rig(cli)
        rig.clock.now = Self.six
        for (chat, name) in [(rig.macCaller, "Lead"), (rig.macTarget, "Worker"), (rig.boxCaller, "Box lead"), (rig.boxTarget, "Box worker")] {
            chat.status.name = name
        }
        for caller in [rig.macCaller, rig.boxCaller] { caller.setMode(cli == "codex" ? "fullAccess" : "auto", remember: false) }
        for target in [rig.macTarget, rig.boxTarget] { target.setMode("default", remember: false) }
        return rig
    }

    func finishRemind(_ rig: Rig) {
        AgentGrants.ownReminders = false
        rig.finish()
    }

    nonisolated static let clis = ["claude", "codex"]

    /// 18:00 today, this Mac's clock.
    static var six: Date {
        Calendar.current.date(bySettingHour: 18, minute: 0, second: 0, of: Date())!
    }

    /// One tool call as the caller's agent makes it: the Mac chat's over Kore's socket, its tier
    /// checked against the welcome as `kore mcp` checks it; the box chat's as kore-host passes it on.
    func call(_ rig: Rig, mac: Bool, _ tool: String, _ args: [String: Any] = [:]) async -> (ok: Bool, text: String) {
        guard mac else {
            let json = try? JSONValue.parse(JSONSerialization.data(withJSONObject: args))
            let result = await AgentBoxCalls.answer(rig.connection, BoxToolCall(id: "r", chatId: "bc1", tool: tool, args: json))
            return (result.ok, result.text)
        }
        let (path, pass, call) = (rig.socket, rig.macCaller.agentPass, Call(tool: tool, args: args))
        return await off {
            guard let client = AgentTestClient(path: path) else { return (false, "no client") }
            defer { client.close() }
            guard let welcome = client.hello(pass: pass) else { return (false, "no welcome") }
            if welcome["type"] as? String == "bye" {
                let said = AgentTools.answer(welcome.object, box: false)
                return (said.ok, said.text)
            }
            guard let tool = AgentTools.tool(call.tool) else { return (false, "No such tool") }
            guard (welcome["commands"] as? [String] ?? []).contains(tool.command) else {
                let tier = welcome["tier"] as? String ?? "off"
                return (false, tier == "off" ? AgentTools.offLine() : AgentTools.tierLine(tool.command, has: tier))
            }
            guard let line = client.command("r", tool.command, AgentTools.arguments(tool, call.args)) else { return (false, "no answer") }
            let said = AgentTools.answer(line.object, box: false)
            return (said.ok, said.text)
        }
    }

    /// A result's data, as the agent reads its text.
    func data(_ text: String) -> [String: Any] { (try? JSONSerialization.jsonObject(with: Data(text.utf8))) as? [String: Any] ?? [:] }
    func message(_ text: String) -> String { data(text)["message"] as? String ?? text }

    func short(_ chat: Chat) -> String { AgentReads.short(chat.id.uuidString) }

    /// Its own chat at every tier, Off too, from the Mac and from a box: set 45 min on, its note
    /// and who set it kept, and cleared and listed alike.
    @Test(arguments: clis)
    func itsOwnChatAtEveryTierOffToo(_ cli: String) async throws {
        let rig = try remindRig(cli)
        defer { finishRemind(rig) }
        for mac in [true, false] {
            let caller = mac ? rig.macCaller : rig.boxCaller
            for tier in [AgentTier.off, .watch, .own, .drive, .device] {
                rig.open(tier)
                caller.clearReminder()
                let said = await call(rig, mac: mac, "kore_remind", ["after": "45m", "note": "check the build"])
                let side = "\(cli) \(mac ? "mac" : "box") \(tier.rawValue)"
                #expect(said.ok, "\(side) \(said)")
                let title = mac ? "Lead" : "Box lead"
                #expect(caller.reminder == ChatReminder(at: Self.six.addingTimeInterval(45 * 60), note: "check the build", setBy: .chat(title)), "\(side)")
                #expect(
                    message(said.text) == "Reminder on this chat for 18:45 (in 45 min): check the build. When it's due, its tab shows a dot for the user; nothing is sent to the chat.",
                    "\(side) \(said)")
                // By its own short id too, and its list; at Off the list is its own alone.
                let listed = await call(rig, mac: mac, "kore_reminders")
                let rows = data(listed.text)["reminders"] as? [[String: Any]] ?? []
                #expect(listed.ok && rows.contains { $0["short"] as? String == short(caller) }, "\(side) \(listed)")
                rig.macTarget.remind(at: Self.six.addingTimeInterval(600), by: .user)
                let all = data(await call(rig, mac: mac, "kore_reminders").text)["reminders"] as? [[String: Any]] ?? []
                #expect(all.contains { $0["short"] as? String == short(rig.macTarget) } == (tier != .off), "\(side) \(all)")
                rig.macTarget.clearReminder()
                let cleared = await call(rig, mac: mac, "kore_remind_clear", ["chat": short(caller)])
                #expect(cleared.ok && caller.reminder == nil, "\(side) \(cleared)")
            }
        }
    }

    /// Another chat on the caller's own device: Window sets it in its window (Workspace in any),
    /// the caller named as its setter; Read doesn't; a chat freer than the caller is only the
    /// user's, at any tier.
    @Test(arguments: clis)
    func anotherChatNeedsWindowAndNoFreer(_ cli: String) async throws {
        let rig = try remindRig(cli)
        defer { finishRemind(rig) }
        for mac in [true, false] {
            let (caller, target) = mac ? (rig.macCaller, rig.macTarget) : (rig.boxCaller, rig.boxTarget)
            let side = "\(cli) \(mac ? "mac" : "box")"
            // Off: Off's refusal, nothing else; Read: the tier it needs.
            rig.open(.off)
            var said = await call(rig, mac: mac, "kore_remind", ["chat": short(target), "at": "19:30"])
            #expect(!said.ok && said.text == AgentTools.offLine(box: !mac), "\(side) \(said)")
            said = await call(rig, mac: mac, "kore_remind_clear", ["chat": short(target)])
            #expect(!said.ok && said.text == AgentTools.offLine(box: !mac), "\(side) \(said)")
            // Any other tool at Off says the same.
            said = await call(rig, mac: mac, "kore_list_chats")
            #expect(!said.ok && said.text == AgentTools.offLine(box: !mac), "\(side) \(said)")
            rig.open(.watch)
            for tool in ["kore_remind", "kore_remind_clear"] {
                said = await call(rig, mac: mac, tool, ["chat": short(target), "at": "19:30"])
                #expect(!said.ok && said.text.hasPrefix("Another chat's reminder needs Arsenal's Window tier; this chat has Read."), "\(side) \(said)")
            }
            #expect(target.reminder == nil, "\(side)")
            // Window: a chat in its window.
            rig.open(.own)
            said = await call(rig, mac: mac, "kore_remind", ["chat": short(target), "at": "19:30"])
            #expect(said.ok && target.reminder?.setBy == .chat(caller.title), "\(side) \(said)")
            said = await call(rig, mac: mac, "kore_remind_clear", ["chat": short(target)])
            #expect(said.ok && target.reminder == nil, "\(side) \(said)")

            rig.open(.drive)
            said = await call(rig, mac: mac, "kore_remind", ["chat": short(target), "at": "19:30", "note": "ship it"])
            #expect(said.ok, "\(side) \(said)")
            #expect(target.reminder == ChatReminder(at: Self.six.addingTimeInterval(90 * 60), note: "ship it", setBy: .chat(caller.title)), "\(side)")
            #expect(caller.reminder == nil, "\(side)")

            // Freer than the caller: refused, its reminder left as it was, at Device too.
            target.clearReminder()
            caller.setMode(cli == "codex" ? CodexModes.readOnly : "default", remember: false)
            target.setMode("auto", remember: false)
            for tier in [AgentTier.drive, .device] {
                rig.open(tier)
                said = await call(rig, mac: mac, "kore_remind", ["chat": short(target), "after": "1h"])
                #expect(!said.ok && said.text == target.freerLine(than: caller), "\(side) \(tier.rawValue) \(said)")
                #expect(target.reminder == nil, "\(side) \(tier.rawValue)")
            }
            caller.setMode(cli == "codex" ? "fullAccess" : "auto", remember: false)
            target.setMode("default", remember: false)
        }
    }

    /// A chat on another device than the caller's (a box's for the Mac's chat, the Mac's for the
    /// box's): Device only; Workspace says so.
    @Test(arguments: clis)
    func aChatOnAnotherDeviceNeedsDevice(_ cli: String) async throws {
        let rig = try remindRig(cli)
        defer { finishRemind(rig) }
        for mac in [true, false] {
            let (caller, across) = mac ? (rig.macCaller, rig.boxTarget) : (rig.boxCaller, rig.macTarget)
            let side = "\(cli) \(mac ? "mac" : "box")"
            rig.open(.drive)
            var said = await call(rig, mac: mac, "kore_remind", ["chat": short(across), "after": "2h"])
            #expect(!said.ok, "\(side) \(said)")
            #expect(said.text.hasPrefix("A chat on another device needs Arsenal's Device tier; this chat has Workspace."), "\(side) \(said)")
            #expect(across.reminder == nil, "\(side)")

            rig.open(.device)
            said = await call(rig, mac: mac, "kore_remind", ["chat": short(across), "after": "2h"])
            #expect(said.ok, "\(side) \(said)")
            #expect(across.reminder?.at == Self.six.addingTimeInterval(2 * 3600) && across.reminder?.setBy == .chat(caller.title), "\(side)")

            // Clearing it is the same reach.
            rig.open(.drive)
            said = await call(rig, mac: mac, "kore_remind_clear", ["chat": short(across)])
            #expect(!said.ok && said.text.hasPrefix("A chat on another device needs"), "\(side) \(said)")
            #expect(across.reminder != nil, "\(side)")
            rig.open(.device)
            said = await call(rig, mac: mac, "kore_remind_clear", ["chat": short(across)])
            #expect(said.ok && message(said.text) == "Reminder on “\(across.title)” for 20:00 cleared.", "\(side) \(said)")
            #expect(across.reminder == nil, "\(side)")
        }
    }

    /// kore_reminders lists the open chats' reminders (Read): when, what for, who set it; a clear
    /// takes one off, and a second clear says there's none.
    @Test(arguments: clis)
    func listAndClear(_ cli: String) async throws {
        let rig = try remindRig(cli)
        defer { finishRemind(rig) }
        rig.open(.drive)
        #expect(await call(rig, mac: true, "kore_remind", ["after": "1h30m", "note": "standup"]).ok)
        rig.macTarget.remind(at: Self.six.addingTimeInterval(24 * 3600), by: .user)

        rig.open(.watch)
        let listed = await call(rig, mac: true, "kore_reminders")
        #expect(listed.ok, "\(listed)")
        let rows = data(listed.text)["reminders"] as? [[String: Any]] ?? []
        let mine = try #require(rows.first { $0["short"] as? String == short(rig.macCaller) }, "\(listed)")
        #expect(mine["shown"] as? String == "19:30" && mine["due"] as? String == "in 1 h 30 min" && mine["note"] as? String == "standup" && mine["by"] as? String == "Lead")
        #expect(mine["at"] as? String == ISO8601DateFormatter().string(from: Self.six.addingTimeInterval(90 * 60)))
        let theirs = try #require(rows.first { $0["short"] as? String == short(rig.macTarget) }, "\(listed)")
        #expect(theirs["shown"] as? String == "tomorrow 18:00" && theirs["by"] == nil, "the user's own: no setter")
        // The box chat's tab reads them too.
        let fromBox = await call(rig, mac: false, "kore_reminders")
        #expect(fromBox.ok && (data(fromBox.text)["reminders"] as? [[String: Any]])?.count == rows.count, "\(fromBox)")

        rig.open(.own)
        var said = await call(rig, mac: true, "kore_remind_clear")
        #expect(said.ok && message(said.text) == "Reminder on this chat for 19:30 cleared.", "\(said)")
        #expect(rig.macCaller.reminder == nil)
        said = await call(rig, mac: true, "kore_remind_clear")
        #expect(said.ok && message(said.text) == "This chat has no reminder.", "\(said)")
        let after = data(await call(rig, mac: true, "kore_reminders").text)["reminders"] as? [[String: Any]] ?? []
        #expect(!after.contains { $0["short"] as? String == short(rig.macCaller) })
    }

    /// One a chat: a new one replaces the one an agent set, and says which; the user's own is
    /// neither replaced nor cleared by an agent.
    @Test(arguments: clis)
    func aNewOneReplacesTheOldTheUsersStays(_ cli: String) async throws {
        let rig = try remindRig(cli)
        defer { finishRemind(rig) }
        rig.open(.own)
        for mac in [true, false] {
            let caller = mac ? rig.macCaller : rig.boxCaller
            #expect(await call(rig, mac: mac, "kore_remind", ["after": "45m"]).ok)
            let said = await call(rig, mac: mac, "kore_remind", ["after": "2h", "note": "second"])
            #expect(said.ok && message(said.text).contains(": second. It replaces the one for 18:45."), "\(said)")
            #expect(caller.reminder?.at == Self.six.addingTimeInterval(2 * 3600) && caller.reminder?.note == "second")

            let users = ChatReminder(at: Self.six.addingTimeInterval(3600), note: "mine", setBy: .user)
            caller.remind(at: users.at, note: users.note, by: .user)
            for (tool, args) in [("kore_remind", ["after": "10m"]), ("kore_remind_clear", [:])] {
                let refused = await call(rig, mac: mac, tool, args)
                #expect(!refused.ok && refused.text == "The user set this chat's reminder (for 19:00): only they change it.", "\(tool) \(refused)")
                #expect(caller.reminder == users, "\(tool)")
            }
        }
    }

    /// A time it can't read, or outside 1 min to 7 days, is refused in a plain line; spans and
    /// clock times read as a person writes them, a clock time that's passed being tomorrow's.
    @Test(arguments: clis)
    func badTimesAreRefusedGoodOnesRead(_ cli: String) async throws {
        let rig = try remindRig(cli)
        defer { finishRemind(rig) }
        rig.open(.own)
        let range = "A reminder is 1 min to 7 days off."
        let when = "Say when: after (45m, 2h, 1h30m, 1d) or at (17:30, or an ISO time like 2026-12-01T09:00)."
        let bad: [([String: Any], String)] = [
            ([:], when),
            (["after": "1h", "at": "19:00"], "Say after or at, not both."),
            (["after": "30s"], "That's under a minute away. " + range),
            (["after": "8d"], "That's more than 7 days away. " + range),
            (["after": "soon"], "“soon” isn't a span. " + when),
            (["after": "45"], "“45” isn't a span. " + when),
            (["at": "25:00"], "“25:00” isn't a time. " + when),
            (["at": "next week"], "“next week” isn't a time. " + when),
            (["at": ISO8601DateFormatter().string(from: Self.six.addingTimeInterval(-60))], "That time has passed. " + range),
            (["at": ISO8601DateFormatter().string(from: Self.six.addingTimeInterval(8 * 86400))], "That's more than 7 days away. " + range),
            (["after": "1h", "note": String(repeating: "n", count: 201)], "A note is 200 characters at most."),
        ]
        for mac in [true, false] {
            let caller = mac ? rig.macCaller : rig.boxCaller
            for (args, line) in bad {
                let said = await call(rig, mac: mac, "kore_remind", args)
                #expect(!said.ok && said.text == line, "\(cli) \(args) \(said)")
                #expect(caller.reminder == nil, "\(args)")
            }
        }
        let cal = Calendar.current
        let good: [([String: Any], Date)] = [
            (["after": "1m"], Self.six.addingTimeInterval(60)),
            (["after": "1h30m"], Self.six.addingTimeInterval(90 * 60)),
            (["after": "2 hours"], Self.six.addingTimeInterval(2 * 3600)),
            (["after": "7d"], Self.six.addingTimeInterval(7 * 86400)),
            (["at": "19:15"], Self.six.addingTimeInterval(75 * 60)),
            (["at": "17:30"], cal.date(byAdding: .day, value: 1, to: Self.six)!.addingTimeInterval(-30 * 60)),
            (["at": "9pm"], Self.six.addingTimeInterval(3 * 3600)),
            (["at": ISO8601DateFormatter().string(from: Self.six.addingTimeInterval(86400))], Self.six.addingTimeInterval(86400)),
        ]
        for (args, at) in good {
            let said = await call(rig, mac: true, "kore_remind", args)
            #expect(said.ok, "\(args) \(said)")
            #expect(rig.macCaller.reminder?.at == at, "\(args)")
        }
    }

    /// Every chat Off (Kore as it runs, no grant anywhere): the socket stays up for a chat's own
    /// reminder while the switch is on, and only for that; off with the switch.
    @Test(arguments: clis)
    func everyChatOffStillSetsItsOwn(_ cli: String) async throws {
        let rig = try remindRig(cli)
        defer { finishRemind(rig) }
        AgentGrants.stopAll()
        AgentGrants.ownReminders = true
        AgentGrants.setEnabled(true)
        #expect(AgentGrants.tiers.isEmpty && AgentChannel.current != nil)
        for mac in [true, false] {
            let caller = mac ? rig.macCaller : rig.boxCaller
            let said = await call(rig, mac: mac, "kore_remind", ["at": "19:00", "note": "come back"])
            #expect(said.ok && caller.reminder?.at == Self.six.addingTimeInterval(3600), "\(cli) \(mac) \(said)")
            for (tool, args) in [("kore_list_chats", [:]), ("kore_whoami", [:]), ("kore_remind", ["chat": short(rig.macTarget), "after": "1h"])] {
                let refused = await call(rig, mac: mac, tool, args)
                #expect(!refused.ok && refused.text == AgentTools.offLine(box: !mac), "\(cli) \(mac) \(tool) \(refused)")
            }
        }
        #expect(rig.macTarget.reminder == nil)
        // Stop all cuts every caller off; a chat's own reminder reaches Kore again after.
        AgentGrants.stopAll()
        #expect(AgentChannel.current != nil)
        #expect(await call(rig, mac: true, "kore_remind_clear").ok)
        // The switch off: no socket, nothing answers.
        AgentGrants.setEnabled(false)
        #expect(AgentChannel.current == nil)
        let gone = await call(rig, mac: true, "kore_remind", ["after": "1h"])
        #expect(!gone.ok, "\(gone)")
        AgentGrants.ownReminders = false
        AgentGrants.setEnabled(true)
        AgentGrants.stopAll()
        #expect(AgentChannel.current == nil, "without its own reminders, no grant: no socket, as before")
    }

    /// A reminder an agent set comes due: its dot shows (due), and nothing goes to any chat: no
    /// message, no turn, no CLI woken. The user's message in it clears it.
    @Test(arguments: clis)
    func aDueReminderWakesNoOne(_ cli: String) async throws {
        let rig = try remindRig(cli)
        defer { finishRemind(rig) }
        rig.open(.drive)
        final class Started { var count = 0 }
        let started = Started()
        StorylineSeams.backend = { _, _ in
            started.count += 1
            return ParityStandIn()
        }
        let rows = [rig.macCaller, rig.macTarget].map(\.transcript.entries.count)
        #expect(await call(rig, mac: true, "kore_remind", ["after": "10m", "note": "look"]).ok)
        #expect(await call(rig, mac: true, "kore_remind", ["chat": short(rig.macTarget), "after": "20m"]).ok)
        // The scheduler still waits, at or before the first one's time (a tab's label may change first).
        let until = try #require(rig.reminders.waitsUntil)
        #expect(rig.reminders.waiting && until > Self.six && until <= Self.six.addingTimeInterval(600), "\(until)")
        rig.clock.advance(by: 25 * 60)
        #expect(rig.macCaller.reminderDue && rig.macTarget.reminderDue)
        let listed = data(await call(rig, mac: true, "kore_reminders").text)["reminders"] as? [[String: Any]] ?? []
        #expect(listed.filter { $0["due"] as? String == "due" }.count == 2, "\(listed)")
        for chat in [rig.macCaller, rig.macTarget] {
            #expect(!chat.isBusy && chat.queuedCount == 0, "nothing sent to it")
        }
        #expect(started.count == 0, "no CLI started")
        #expect([rig.macCaller, rig.macTarget].map(\.transcript.entries.count) == rows)
        #expect(!rig.reminders.waiting)
    }
}
