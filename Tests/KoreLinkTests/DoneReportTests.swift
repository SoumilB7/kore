import AgentTools
import AppKit
import Foundation
import KoreCore
@testable import LinkProtocol
@testable import src
import Testing
@testable import KoreLink
@testable import KoreUI

/// A chat that sent another one work hears once that work ends (the owner, 2026-11-29): one line
/// from Kore when the other chat's turn ends with nothing queued, unless the owner or another chat
/// sent it something after, the sender closed or switched its Arsenal off, or it asked for none.
extension AgentChannelTests.SendWakeTests {
    /// The caller (`cli` A, Arsenal on) and an open chat B of `other`, named `title`.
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
        return (rig, chat)
    }

    /// One `chat.send` as the caller's agent makes it, with `report` when given.
    func send(_ rig: Rig, _ chat: String, _ text: String, report: Bool? = nil) async throws -> (ok: Bool, code: String?, message: String, short: String?) {
        var args: [String: Any] = ["chat": chat, "text": text]
        if let report { args["report"] = report }
        let channel = try #require(AgentChannel.current)
        return Rig.said(await channel.boxCall(chat: rig.caller.id.uuidString, "chat.send", args))
    }

    /// What Kore told the caller: every report line any CLI was sent.
    func reports() -> [String] { WakeBackend.made.flatMap(\.sent).filter { $0.hasPrefix("From Kore: ") } }

    /// The other chat's CLI, as it took the message: a turn and its end.
    func backend(of text: String) async throws -> WakeBackend {
        _ = await until { WakeBackend.made.contains { $0.sent.contains(text) } }
        return try #require(WakeBackend.made.first { $0.sent.contains(text) })
    }

    func turn(_ backend: WakeBackend, _ id: String, _ outcome: TurnOutcome = .completed) {
        backend.sink.yield(.turnStarted(id, origin: .user, at: .now))
        backend.sink.yield(.turnFinished(id, outcome, duration: nil))
    }

    /// Lets the chats take their events and Kore send its line: true once `check` holds.
    func settles(_ check: () -> Bool) async -> Bool { await until(check) }

    func line(_ chat: Chat, _ how: String) -> String {
        Chat.arsenalReportLine(title: chat.title, short: AgentReads.short(chat.id.uuidString), how: how)
    }

    nonisolated static let pairs = [("claude", "claude"), ("claude", "codex"), ("codex", "claude"), ("codex", "codex")]

    /// B's turn ends: A is sent one line, its CLI woken for it; B's next turn says nothing more.
    @Test(arguments: pairs)
    func aChatHearsOnceTheWorkItSentEnds(cli: String, other: String) async throws {
        let (rig, b) = try reportRig(cli, other, "Builder")
        defer { rig.finish() }
        let sent = try await send(rig, "Builder", "build it")
        #expect(sent.ok, "\(sent)")
        let cliB = try await backend(of: "build it")
        turn(cliB, "t1")
        #expect(await settles { reports().count == 1 }, "\(reports())")
        #expect(reports() == [line(b, "done")])
        #expect(WakeBackend.made.contains { $0.sent == [line(b, "done")] }, "a CLI of A's own took it")
        // Told once: another turn of B's (its own, or a task's) says nothing.
        turn(cliB, "t2")
        _ = await settles { false }
        #expect(reports().count == 1)
    }

    /// Stopped, and its CLI ending mid-turn, are said as such.
    @Test func aStopAndAnEndedCLIAreSaid() async throws {
        let (rig, b) = try reportRig("claude", "claude", "Builder")
        defer { rig.finish() }
        _ = try await send(rig, "Builder", "build it")
        let cliB = try await backend(of: "build it")
        turn(cliB, "t1", .interrupted)
        #expect(await settles { reports() == [line(b, "stopped")] }, "\(reports())")
        _ = try await send(rig, "Builder", "again")
        cliB.sink.yield(.turnStarted("t2", origin: .user, at: .now))
        cliB.sink.yield(.exited(status: 1))
        #expect(await settles { reports().count == 2 }, "\(reports())")
        #expect(reports().last == line(b, "its CLI ended"))
    }

    /// The owner's message after A's: B's work is the owner's then, and A hears nothing.
    @Test(arguments: ["claude", "codex"])
    func nothingAfterTheOwnersMessage(other: String) async throws {
        let (rig, b) = try reportRig("claude", other, "Builder")
        defer { rig.finish() }
        _ = try await send(rig, "Builder", "build it")
        let cliB = try await backend(of: "build it")
        turn(cliB, "t1")
        #expect(await settles { reports().count == 1 }, "a report at all: \(reports())")
        _ = try await send(rig, "Builder", "and test it")
        b.draft = "no, leave it"
        b.send()
        turn(cliB, "t2")
        _ = await settles { false }
        #expect(reports().count == 1, "\(reports())")
    }

    /// Several messages from A: one line, once B's queue has drained after the last.
    @Test(arguments: ["claude", "codex"])
    func oneLinePerDrainedQueue(other: String) async throws {
        let (rig, b) = try reportRig("claude", other, "Builder")
        defer { rig.finish() }
        _ = try await send(rig, "Builder", "one")
        let cliB = try await backend(of: "one")
        cliB.sink.yield(.turnStarted("t1", origin: .user, at: .now))
        #expect(await settles { b.status.isRunning })
        _ = try await send(rig, "Builder", "two")
        #expect(await settles { cliB.queuedIDs.count == 1 }, "\(cliB.queuedIDs)")
        let queued = try #require(cliB.queuedIDs.first)
        cliB.sink.yield(.turnFinished("t1", .completed, duration: nil))
        _ = await settles { false }
        #expect(reports().isEmpty, "while one waits: \(reports())")
        cliB.sink.yield(.queuedMessage(id: queued, .nextTurn("t2")))
        turn(cliB, "t2")
        #expect(await settles { reports().count == 1 }, "\(reports())")
        _ = await settles { false }
        #expect(reports() == [line(b, "done")])
    }

    /// A with its Arsenal off, or closed, by the time B ends: nothing (after a first one that it heard).
    @Test func noneToAClosedChatOrOneWithArsenalOff() async throws {
        let (rig, b) = try reportRig("claude", "claude", "Builder")
        defer { rig.finish() }
        _ = try await send(rig, "Builder", "build it")
        let cliB = try await backend(of: "build it")
        turn(cliB, "t1")
        #expect(await settles { reports() == [line(b, "done")] }, "open, Arsenal on: \(reports())")
        _ = try await send(rig, "Builder", "again")
        AgentGrants.set(.off, chat: rig.caller.id.uuidString)
        turn(cliB, "t2")
        _ = await settles { false }
        #expect(reports().count == 1, "Arsenal off: \(reports())")
        AgentGrants.set(.drive, chat: rig.caller.id.uuidString)
        _ = try await send(rig, "Builder", "once more")
        let tab = try #require(rig.home.tabs.first { $0.chat === rig.caller })
        rig.home.close(tab, remember: false)
        turn(cliB, "t3")
        _ = await settles { false }
        #expect(reports().count == 1, "closed: \(reports())")
    }

    /// A report is never a message that earns one: A's turn on it ends, B hears nothing.
    @Test(arguments: ["claude", "codex"])
    func noPingPong(other: String) async throws {
        let (rig, b) = try reportRig("claude", other, "Builder")
        defer { rig.finish() }
        _ = try await send(rig, "Builder", "build it")
        let cliB = try await backend(of: "build it")
        turn(cliB, "t1")
        #expect(await settles { reports().count == 1 }, "\(reports())")
        let cliA = try #require(WakeBackend.made.first { $0.sent.contains(line(b, "done")) })
        turn(cliA, "a1")
        _ = await settles { false }
        #expect(reports().count == 1, "\(reports())")
        #expect(cliB.sent == ["build it"], "\(cliB.sent)")
        #expect(b.arsenalReportTo == nil && rig.caller.arsenalReportTo == nil)
    }

    /// `report: false`: that message earns no line; the next without it does.
    @Test(arguments: ["claude", "codex"])
    func reportFalseOptsOut(other: String) async throws {
        let (rig, b) = try reportRig("claude", other, "Builder")
        defer { rig.finish() }
        _ = try await send(rig, "Builder", "quietly", report: false)
        let cliB = try await backend(of: "quietly")
        turn(cliB, "t1")
        _ = await settles { false }
        #expect(reports().isEmpty, "\(reports())")
        _ = try await send(rig, "Builder", "out loud")
        turn(cliB, "t2")
        #expect(await settles { reports() == [line(b, "done")] }, "\(reports())")
    }
}
