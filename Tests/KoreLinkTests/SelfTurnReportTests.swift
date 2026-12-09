import AgentTools
import Foundation
import KoreCore
@testable import src
import Testing
@testable import KoreLink
@testable import KoreUI

/// A turn a chat starts by itself soon after its report went (its CLI's, for a background task
/// that ended after the report, a scheduled job; or Kore's wake for reports waiting for it) goes
/// back to the chat that sent the work as its work ends: one more report (the owner,
/// 2026-12-04). Nothing for a turn that did nothing, after a message from anyone, a peer's turn,
/// or past the window; still held while work runs (`workEnded`).
extension AgentChannelTests.SendWakeTests {
    /// B's own turn: its CLI starts it (`origin`), works, ends.
    func ownTurn(_ backend: WakeBackend, _ id: String, _ origin: TurnOrigin, during: [ChatEvent] = []) {
        backend.sink.yield(.turnStarted(id, origin: origin, at: .now))
        work(backend, id)
        for event in during { backend.sink.yield(event) }
        backend.sink.yield(.turnFinished(id, .completed, duration: nil))
    }

    /// Every report Kore hands on, as it hands it (a wake, or A's next tool's result, carries it).
    @MainActor final class Heard {
        var reports: [MessageSender] = []
        let kept = Chat.arsenalReportSend

        init() {
            Chat.arsenalReportSend = { [unowned self, kept] to, from, report in
                reports.append(report)
                kept?(to, from, report)
            }
        }

        func of(_ chat: Chat) -> [MessageSender.Outcome?] { reports.filter { $0.key == chat.asSender.key }.map(\.outcome) }
        func restore() { Chat.arsenalReportSend = kept }
    }

    /// Claude: a background task Kore never saw running ends after the report; the turn its end
    /// starts (a `.cli` turn its transcript says is a task's) reports once more, and a scheduled
    /// job's turn after it too. A turn of its own that did nothing says nothing.
    @Test(arguments: ["claude", "codex"])
    func aBackgroundTaskEndingAfterTheReportReportsItsTurn(cli: String) async throws {
        let (rig, b) = try reportRig(cli, "claude", "Builder")
        let heard = Heard()
        defer {
            heard.restore()
            done(rig)
        }
        _ = Grace()
        _ = try await send(rig, "Builder", "run the storylines")
        let cliB = try await backend(of: "run the storylines")
        turn(cliB, "t1")
        #expect(await settles { heard.of(b).count == 1 }, "\(reports())")
        #expect(b.arsenalReportTo == nil && b.arsenalReported != nil)

        // The task's end: the CLI's own turn, its origin read later.
        cliB.sink.yield(.turnStarted("t2", origin: .cli, at: .now))
        cliB.sink.yield(.turnOrigin("t2", .agentFinished))
        work(cliB, "t2")
        cliB.sink.yield(.turnFinished("t2", .completed, duration: nil))
        #expect(await settles { heard.of(b).count == 2 }, "\(reports())")
        #expect(!b.arsenalRearmed && b.arsenalReportTo == nil)

        // A turn of its own with nothing in it: nothing, and nothing kept for later.
        cliB.sink.yield(.turnStarted("t3", origin: .cli, at: .now))
        cliB.sink.yield(.turnFinished("t3", .completed, duration: nil))
        await quiet()
        #expect(heard.of(b).count == 2 && b.arsenalReportTo == nil)

        // A scheduled job's turn: once more.
        ownTurn(cliB, "t4", .schedule)
        #expect(await settles { heard.of(b).count == 3 }, "\(reports())")
        await quiet()
        #expect(heard.of(b) == [.endedTurn, .endedTurn, .endedTurn])
    }

    /// Both CLIs: Kore wakes B for a report waiting for it (from a chat B sent work); that turn's
    /// end goes back to A, whose work it is.
    @Test(arguments: ["claude", "codex"])
    func koresWakeForAReportReportsItsTurn(other: String) async throws {
        let (rig, b) = try reportRig("claude", other, "Builder")
        let heard = Heard()
        defer {
            heard.restore()
            done(rig)
        }
        _ = Grace()
        _ = try await send(rig, "Builder", "get it reviewed")
        let cliB = try await backend(of: "get it reviewed")
        turn(cliB, "t1")
        #expect(await settles { heard.of(b).count == 1 }, "\(reports())")

        let review = try #require(MessageSender.report(item: line(rig.caller, .endedTurn, last: "Looks good.")))
        // A report reaches a chat whose Arsenal is on (off, it waits: `arsenalHoldReport`).
        b.arsenal = .drive
        b.arsenalQueueReport(review)
        #expect(await settles { cliB.sent.contains { $0.hasPrefix(KoreReportWords.wakeHead) } }, "\(cliB.sent)")
        // The wake's turn, as the CLI starts it for Kore's message.
        turn(cliB, "t2")
        #expect(await settles { heard.of(b).count == 2 }, "\(reports())")
    }

    /// The re-armed turn ends with a shell running: held until it ends (`workEnded`), then once.
    @Test func aRearmedTurnWaitsForItsBackgroundWork() async throws {
        let (rig, b) = try reportRig("claude", "claude", "Builder")
        let heard = Heard()
        defer {
            heard.restore()
            done(rig)
        }
        let grace = Grace()
        _ = try await send(rig, "Builder", "build it")
        let cliB = try await backend(of: "build it")
        turn(cliB, "t1")
        #expect(await settles { heard.of(b).count == 1 }, "\(reports())")
        ownTurn(cliB, "t2", .agentFinished, during: [shell("c1")])
        await quiet()
        #expect(heard.of(b).count == 1 && b.arsenalReportHeld)
        cliB.sink.yield(.commandEnded(id: "c1", .completed, at: .now))
        await quiet()
        grace.run()
        #expect(await settles { heard.of(b).count == 2 }, "\(reports())")
    }

    /// Nothing more after the owner's message, a peer's turn, or past two hours.
    @Test func noMoreAfterAMessageAPeerOrTheWindow() async throws {
        let (rig, b) = try reportRig("claude", "claude", "Builder")
        let heard = Heard()
        defer {
            Chat.arsenalNow = { Date() }
            heard.restore()
            done(rig)
        }
        _ = Grace()
        _ = try await send(rig, "Builder", "build it")
        let cliB = try await backend(of: "build it")
        turn(cliB, "t1")
        #expect(await settles { heard.of(b).count == 1 }, "\(reports())")

        // A peer's message starts a turn: someone else's; and nothing is kept after it.
        ownTurn(cliB, "t2", .peer)
        ownTurn(cliB, "t3", .agentFinished)
        await quiet()
        #expect(heard.of(b).count == 1)

        // Again, then two hours pass.
        _ = try await send(rig, "Builder", "build it again")
        turn(cliB, "t4")
        #expect(await settles { heard.of(b).count == 2 }, "\(reports())")
        let later = Date().addingTimeInterval(Chat.arsenalRearmWindow + 1)
        Chat.arsenalNow = { later }
        ownTurn(cliB, "t5", .agentFinished)
        await quiet()
        #expect(heard.of(b).count == 2)
        Chat.arsenalNow = { Date() }

        // Again, then the owner's message.
        _ = try await send(rig, "Builder", "and once more")
        turn(cliB, "t6")
        #expect(await settles { heard.of(b).count == 3 }, "\(reports())")
        b.draft = "thanks, I'll take it from here"
        b.send()
        turn(cliB, "t7")
        ownTurn(cliB, "t8", .agentFinished)
        await quiet()
        #expect(heard.of(b).count == 3)
    }
}
