import AgentTools
import Foundation
import KoreCore
@testable import src
import Testing
@testable import KoreLink
@testable import KoreUI

extension AgentChannelTests.SendWakeTests {
    func ownTurn(_ backend: WakeBackend, _ id: String, _ origin: TurnOrigin, during: [ChatEvent] = []) {
        backend.sink.yield(.turnStarted(id, origin: origin, at: .now))
        work(backend, id)
        for event in during { backend.sink.yield(event) }
        backend.sink.yield(.turnFinished(id, .completed, duration: nil))
    }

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

        cliB.sink.yield(.turnStarted("t2", origin: .cli, at: .now))
        cliB.sink.yield(.turnOrigin("t2", .agentFinished))
        work(cliB, "t2")
        cliB.sink.yield(.turnFinished("t2", .completed, duration: nil))
        #expect(await settles { heard.of(b).count == 2 }, "\(reports())")
        #expect(!b.arsenalRearmed && b.arsenalReportTo == nil)

        cliB.sink.yield(.turnStarted("t3", origin: .cli, at: .now))
        cliB.sink.yield(.turnFinished("t3", .completed, duration: nil))
        await quiet()
        #expect(heard.of(b).count == 2 && b.arsenalReportTo == nil)

        ownTurn(cliB, "t4", .schedule)
        #expect(await settles { heard.of(b).count == 3 }, "\(reports())")
        await quiet()
        #expect(heard.of(b) == [.endedTurn, .endedTurn, .endedTurn])
    }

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
        b.arsenal = .drive
        b.arsenalQueueReport(review)
        #expect(await settles { cliB.sent.contains { $0.hasPrefix(KoreReportWords.wakeHead) } }, "\(cliB.sent)")
        turn(cliB, "t2")
        #expect(await settles { heard.of(b).count == 2 }, "\(reports())")
    }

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

        ownTurn(cliB, "t2", .peer)
        ownTurn(cliB, "t3", .agentFinished)
        await quiet()
        #expect(heard.of(b).count == 1)

        _ = try await send(rig, "Builder", "build it again")
        turn(cliB, "t4")
        #expect(await settles { heard.of(b).count == 2 }, "\(reports())")
        let later = Date().addingTimeInterval(Chat.arsenalRearmWindow + 1)
        Chat.arsenalNow = { later }
        ownTurn(cliB, "t5", .agentFinished)
        await quiet()
        #expect(heard.of(b).count == 2)
        Chat.arsenalNow = { Date() }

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
