import AgentTools
import AppKit
import Foundation
import KoreCore
@testable import LinkProtocol
@testable import src
import Testing
@testable import KoreLink
@testable import KoreUI

/// A chat that sent another one work hears once that work ends (the owner, 2026-11-29), pull
/// first (2026-12-02): the report waits for the sender, its next tool's result carries it (a
/// `reports` field and a note after the text), or, the sender idle, one wake message carries
/// every report waiting. Nothing when the owner or another chat sent after it, the sender closed
/// or switched its Arsenal off, or it asked for none.
extension AgentChannelTests.SendWakeTests {
    /// The caller (`cli` A, Arsenal on) and an open chat B of `other`, named `title`. Wakes run
    /// on the next pass, never on the clock.
    func reportRig(_ cli: String, _ other: String, _ title: String) throws -> (Rig, Chat) {
        let rig = try Rig([], callerCLI: cli)
        let tab = ChatTab()
        let chat = Chat(provider: try #require(Registry.provider(other)), folder: rig.home.folder)
        tab.chat = chat
        rig.home.tabs.append(tab)
        chat.status.name = title
        // A reaches B whatever their CLIs: a Codex chat keeps Kore's access at Full access only.
        rig.caller.setMode(cli == "codex" ? "fullAccess" : "auto", remember: false)
        chat.setMode(other == "codex" ? "approveForMe" : "auto", remember: false)
        rig.caller.arsenal = .drive
        Chat.arsenalSchedule = { _, work in Task { @MainActor in work() } }
        return (rig, chat)
    }

    func done(_ rig: Rig) {
        Chat.arsenalSchedule = Self.realSchedule
        rig.finish()
    }

    static let realSchedule = Chat.arsenalSchedule

    /// One `chat.send` as the caller's agent makes it, with `report` when given.
    func send(_ rig: Rig, _ chat: String, _ text: String, report: Bool? = nil) async throws -> (ok: Bool, code: String?, message: String, short: String?) {
        var args: [String: Any] = ["chat": chat, "text": text]
        if let report { args["report"] = report }
        let channel = try #require(AgentChannel.current)
        return Rig.said(await channel.boxCall(chat: rig.caller.id.uuidString, "chat.send", args))
    }

    /// Every report Kore's wakes carried to any CLI, oldest first.
    func reports() -> [String] { wakes().flatMap { KoreReportWords.lines($0) ?? [] } }

    /// Kore's wake messages, as the CLIs were sent them.
    func wakes() -> [String] { WakeBackend.made.flatMap(\.sent).filter { $0.hasPrefix(KoreReportWords.wakeHead) } }

    /// The other chat's CLI, as it took the message: a turn and its end.
    func backend(of text: String) async throws -> WakeBackend {
        _ = await until { WakeBackend.made.contains { $0.sent.contains(text) } }
        return try #require(WakeBackend.made.first { $0.sent.contains(text) })
    }

    func turn(_ backend: WakeBackend, _ id: String, _ outcome: TurnOutcome = .completed) {
        backend.sink.yield(.turnStarted(id, origin: .user, at: .now))
        work(backend, id)
        backend.sink.yield(.turnFinished(id, outcome, duration: nil))
    }

    /// A turn's work: one tool run (no answer, so its report has no last line).
    func work(_ backend: WakeBackend, _ turn: String) {
        backend.sink.yield(.toolStarted(ToolCall(id: "tool-\(turn)", name: "Bash", detail: "make")))
        backend.sink.yield(.toolFinished(id: "tool-\(turn)", output: "ok", isError: false))
    }

    /// Lets the chats take their events and Kore send its line: true once `check` holds.
    func settles(_ check: () -> Bool) async -> Bool { await until(check) }

    func line(_ chat: Chat, _ outcome: MessageSender.Outcome, last: String? = nil) -> String {
        MessageSender.reportItem(title: chat.title, short: AgentReads.short(chat.id.uuidString), outcome: outcome, last: last)
    }

    nonisolated static let pairs = [("claude", "claude"), ("claude", "codex"), ("codex", "claude"), ("codex", "codex")]

    /// B's turn ends, A idle: one wake to A's CLI with the report; B's next turn says nothing more.
    @Test(arguments: pairs)
    func aChatHearsOnceTheWorkItSentEnds(cli: String, other: String) async throws {
        let (rig, b) = try reportRig(cli, other, "Builder")
        defer { done(rig) }
        let sent = try await send(rig, "Builder", "build it")
        #expect(sent.ok, "\(sent)")
        let cliB = try await backend(of: "build it")
        turn(cliB, "t1")
        #expect(await settles { reports().count == 1 }, "\(reports())")
        #expect(reports() == [line(b, .endedTurn)])
        let wake = MessageSender.wakeText([try #require(MessageSender.report(item: line(b, .endedTurn)))])
        #expect(WakeBackend.made.contains { $0.sent == [wake] }, "A's own CLI took it")
        // Told once: another turn of B's (its own, or a task's) says nothing.
        turn(cliB, "t2")
        await quiet()
        #expect(reports().count == 1)
        // In A: chips only, no message box of Kore's report words in its recall.
        #expect(rig.caller.transcript.sentMessages.isEmpty, "\(rig.caller.transcript.sentMessages)")
    }

    /// Stopped, and its CLI ending mid-turn, are said as such.
    @Test func aStopAndAnEndedCLIAreSaid() async throws {
        let (rig, b) = try reportRig("claude", "claude", "Builder")
        defer { done(rig) }
        _ = try await send(rig, "Builder", "build it")
        let cliB = try await backend(of: "build it")
        turn(cliB, "t1", .interrupted)
        #expect(await settles { reports() == [line(b, .stopped)] }, "\(reports())")
        // A's turn for that wake ends: it's idle again for the next.
        let cliA = try #require(WakeBackend.made.first { $0.sent.contains { $0.hasPrefix(KoreReportWords.wakeHead) } })
        turn(cliA, "a1")
        _ = try await send(rig, "Builder", "again")
        cliB.sink.yield(.turnStarted("t2", origin: .user, at: .now))
        cliB.sink.yield(.exited(status: 1))
        #expect(await settles { reports().count == 2 }, "\(reports())")
        #expect(reports().last == line(b, .cliEnded, last: "Claude exited (code 1)"))
    }

    /// The owner's message after A's: B's work is the owner's then, and A hears nothing.
    @Test(arguments: ["claude", "codex"])
    func nothingAfterTheOwnersMessage(other: String) async throws {
        let (rig, b) = try reportRig("claude", other, "Builder")
        defer { done(rig) }
        _ = try await send(rig, "Builder", "build it")
        let cliB = try await backend(of: "build it")
        turn(cliB, "t1")
        #expect(await settles { reports().count == 1 }, "a report at all: \(reports())")
        _ = try await send(rig, "Builder", "and test it")
        b.draft = "no, leave it"
        b.send()
        turn(cliB, "t2")
        await quiet()
        #expect(reports().count == 1, "\(reports())")
    }

    /// Several messages from A: one report, once B's queue has drained after the last.
    @Test(arguments: ["claude", "codex"])
    func oneLinePerDrainedQueue(other: String) async throws {
        let (rig, b) = try reportRig("claude", other, "Builder")
        defer { done(rig) }
        _ = try await send(rig, "Builder", "one")
        let cliB = try await backend(of: "one")
        cliB.sink.yield(.turnStarted("t1", origin: .user, at: .now))
        #expect(await settles { b.status.isRunning })
        // Into the running turn (`when: now`): its CLI holds it.
        _ = try await send(rig, "Builder", "two", when: "now")
        #expect(await settles { cliB.queuedIDs.count == 1 }, "\(cliB.queuedIDs)")
        let queued = try #require(cliB.queuedIDs.first)
        cliB.sink.yield(.turnFinished("t1", .completed, duration: nil))
        await quiet()
        #expect(reports().isEmpty, "while one waits: \(reports())")
        cliB.sink.yield(.queuedMessage(id: queued, .nextTurn("t2")))
        turn(cliB, "t2")
        #expect(await settles { reports().count == 1 }, "\(reports())")
        await quiet()
        #expect(reports() == [line(b, .endedTurn)])
    }

    /// A with its Arsenal off, or closed, by the time B ends: nothing (after a first one that it heard).
    @Test func noneToAClosedChatOrOneWithArsenalOff() async throws {
        let (rig, b) = try reportRig("claude", "claude", "Builder")
        defer { done(rig) }
        _ = try await send(rig, "Builder", "build it")
        let cliB = try await backend(of: "build it")
        turn(cliB, "t1")
        #expect(await settles { reports() == [line(b, .endedTurn)] }, "open, Arsenal on: \(reports())")
        _ = try await send(rig, "Builder", "again")
        AgentGrants.set(.off, chat: rig.caller.id.uuidString)
        turn(cliB, "t2")
        await quiet()
        #expect(reports().count == 1, "Arsenal off: \(reports())")
        AgentGrants.set(.drive, chat: rig.caller.id.uuidString)
        _ = try await send(rig, "Builder", "once more")
        let tab = try #require(rig.home.tabs.first { $0.chat === rig.caller })
        rig.home.close(tab, remember: false)
        turn(cliB, "t3")
        await quiet()
        #expect(reports().count == 1, "closed: \(reports())")
    }

    /// A report is never a message that earns one: A's turn on its wake ends, B hears nothing.
    @Test(arguments: ["claude", "codex"])
    func noPingPong(other: String) async throws {
        let (rig, b) = try reportRig("claude", other, "Builder")
        defer { done(rig) }
        _ = try await send(rig, "Builder", "build it")
        let cliB = try await backend(of: "build it")
        turn(cliB, "t1")
        #expect(await settles { reports().count == 1 }, "\(reports())")
        let cliA = try #require(WakeBackend.made.first { $0.sent.contains { $0.hasPrefix(KoreReportWords.wakeHead) } })
        turn(cliA, "a1")
        await quiet()
        #expect(reports().count == 1, "\(reports())")
        #expect(cliB.sent == ["build it"], "\(cliB.sent)")
        #expect(b.arsenalReportTo == nil && rig.caller.arsenalReportTo == nil)
    }

    /// `report: false`: that message earns no report; the next without it does.
    @Test(arguments: ["claude", "codex"])
    func reportFalseOptsOut(other: String) async throws {
        let (rig, b) = try reportRig("claude", other, "Builder")
        defer { done(rig) }
        _ = try await send(rig, "Builder", "quietly", report: false)
        let cliB = try await backend(of: "quietly")
        turn(cliB, "t1")
        await quiet()
        #expect(reports().isEmpty, "\(reports())")
        _ = try await send(rig, "Builder", "out loud")
        turn(cliB, "t2")
        #expect(await settles { reports() == [line(b, .endedTurn)] }, "\(reports())")
    }

    /// A works when B's report comes: no message in A. A's next tool call (any) carries it, in
    /// a `reports` field and as a note after the text its agent reads; the one after doesn't.
    @Test(arguments: ["claude", "codex"])
    func aBusySendersNextToolResultCarriesTheReport(cli: String) async throws {
        let (rig, b) = try reportRig(cli, "claude", "Builder")
        defer { done(rig) }
        _ = try await send(rig, "Builder", "build it")
        let cliB = try await backend(of: "build it")
        // A busy with a turn of its own.
        rig.caller.draft = "keep going"
        rig.caller.send()
        let cliA = try await backend(of: "keep going")
        cliA.sink.yield(.turnStarted("a1", origin: .user, at: .now))
        #expect(await settles { rig.caller.status.isRunning })
        turn(cliB, "t1")
        #expect(await settles { rig.caller.pendingReports.count == 1 })
        await quiet()
        #expect(wakes().isEmpty && cliA.sent == ["keep going"], "\(cliA.sent)")
        // The next tool call: the report on its result, then a chip in A.
        let channel = try #require(AgentChannel.current)
        let raw = await channel.boxCall(chat: rig.caller.id.uuidString, "chats.list", [:])
        let object = try #require((try? JSONSerialization.jsonObject(with: raw)) as? [String: Any])
        let carried = object["reports"] as? [[String: Any]] ?? []
        #expect(carried.count == 1 && carried.first?["line"] as? String == line(b, .endedTurn) && carried.first?["outcome"] as? String == "ended its turn")
        let text = AgentTools.answer(object, box: false).text
        #expect(text.hasSuffix("\n\nReports: " + line(b, .endedTurn)), "\(text.suffix(200))")
        #expect(rig.caller.pendingReports.isEmpty)
        #expect(rig.caller.transcript.entries.filter(\.isReportRow).map { $0.sender?.name } == ["Builder"])
        // Once only.
        let again = await channel.boxCall(chat: rig.caller.id.uuidString, "chats.list", [:])
        #expect(((try? JSONSerialization.jsonObject(with: again)) as? [String: Any])?["reports"] == nil)
        // Its turn ends with nothing waiting: no wake.
        cliA.sink.yield(.turnFinished("a1", .completed, duration: nil))
        await quiet()
        #expect(wakes().isEmpty)
    }

    /// The phone's rows carry the sender: the tag's, a wake's reports, a given report's chip.
    @Test func theWireCarriesWhoSentAMessage() throws {
        var entry = TranscriptLog.Entry(kind: .user, text: "From Kore-main: restore it")
        entry.sender = MessageSender(kind: .chat, key: "k", name: "Kore-main", short: "10ea5a9b", at: Date(timeIntervalSince1970: 1))
        let tag = LinkProjection.sender(entry, try #require(entry.sender))
        #expect(tag.kind == "chat" && tag.name == "Kore-main" && tag.short == "10ea5a9b" && tag.shown == "restore it" && tag.at == 1000)
        let report = MessageSender(kind: .report, key: "b", name: "Chats", short: "ebf51ea0", outcome: .waitingOnCard, last: "Allow it?")
        entry.text = MessageSender.wakeText([report])
        entry.sender = .wake([report])
        let wake = LinkProjection.sender(entry, try #require(entry.sender))
        #expect(wake.kind == "report" && wake.reports?.first?.outcome == "waiting on a card" && wake.reports?.first?.last == "Allow it?" && wake.shown == nil)
        // An older peer reads it without the field.
        let data = try JSONEncoder().encode(LinkEntry(id: "e", kind: .user, textLen: 1, done: true))
        #expect(!String(decoding: data, as: UTF8.self).contains("sender"))
    }
}
