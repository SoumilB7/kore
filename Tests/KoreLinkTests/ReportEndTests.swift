import AgentTools
import Foundation
import KoreCore
@testable import src
import Testing
@testable import KoreLink
@testable import KoreUI

extension AgentChannelTests.SendWakeTests {
    func card(_ id: String, _ title: String) -> Approval {
        Approval(id: id, title: title, detail: nil, body: "git push", canAlwaysAllow: false, questions: [])
    }

    func senderIdle(_ turn: String) async throws {
        let cliA = try #require(WakeBackend.made.last { $0.sent.contains { $0.hasPrefix(KoreReportWords.wakeHead) } })
        self.turn(cliA, turn)
        await quiet()
    }

    @Test(arguments: ["claude", "codex"])
    func aCardThenItsAnswerThenTheEndReportsTwice(other: String) async throws {
        let (rig, b) = try reportRig("claude", other, "Builder")
        defer { done(rig) }
        _ = Grace()
        _ = try await send(rig, "Builder", "push it")
        let cliB = try await backend(of: "push it")
        cliB.sink.yield(.turnStarted("t1", origin: .user, at: .now))
        work(cliB, "t1")
        cliB.sink.yield(.approvalRequested(card("r1", "Allow git push?")))
        #expect(await settles { reports() == [line(b, .waitingOnCard, last: "Allow git push?")] }, "\(reports())")
        #expect(b.arsenalReportTo != nil)
        try await senderIdle("a1")
        cliB.sink.yield(.approvalWithdrawn("r1"))
        cliB.sink.yield(.text("b1", .answer, "Pushed to origin/next."))
        cliB.sink.yield(.turnFinished("t1", .completed, duration: nil))
        #expect(await settles { reports().count == 2 }, "\(reports())")
        #expect(reports().last == line(b, .endedTurn, last: "Pushed to origin/next."))
        #expect(b.arsenalReportTo == nil)
    }

    @Test(arguments: ["claude", "codex"])
    func aCardDeniedThenStoppedReportsStopped(other: String) async throws {
        let (rig, b) = try reportRig("claude", other, "Builder")
        defer { done(rig) }
        _ = Grace()
        _ = try await send(rig, "Builder", "push it")
        let cliB = try await backend(of: "push it")
        cliB.sink.yield(.turnStarted("t1", origin: .user, at: .now))
        cliB.sink.yield(.approvalRequested(card("r1", "Allow git push?")))
        #expect(await settles { reports().count == 1 }, "\(reports())")
        try await senderIdle("a1")
        cliB.sink.yield(.approvalWithdrawn("r1"))
        cliB.sink.yield(.turnFinished("t1", .interrupted, duration: nil))
        #expect(await settles { reports().count == 2 }, "\(reports())")
        #expect(reports().last == line(b, .stopped))
    }

    @Test(arguments: ["claude", "codex"])
    func cardsInARowAreEachToldOnce(other: String) async throws {
        let (rig, b) = try reportRig("claude", other, "Builder")
        defer { done(rig) }
        _ = Grace()
        _ = try await send(rig, "Builder", "push it")
        let cliB = try await backend(of: "push it")
        cliB.sink.yield(.turnStarted("t1", origin: .user, at: .now))
        cliB.sink.yield(.approvalRequested(card("r1", "Allow git push?")))
        #expect(await settles { reports().count == 1 }, "\(reports())")
        try await senderIdle("a1")
        cliB.sink.yield(.approvalRequested(card("r1", "Allow git push?")))
        cliB.sink.yield(.turnFinished("t1", .completed, duration: nil))
        await quiet()
        #expect(reports().count == 1, "no repeat for the same card: \(reports())")
        cliB.sink.yield(.approvalWithdrawn("r1"))
        cliB.sink.yield(.turnStarted("t2", origin: .user, at: .now))
        cliB.sink.yield(.approvalRequested(card("r2", "Allow git push --force?")))
        #expect(await settles { reports().count == 2 }, "\(reports())")
        #expect(reports().last == line(b, .waitingOnCard, last: "Allow git push --force?"))
    }

    @Test(arguments: ["claude", "codex"])
    func aTurnACompactionCutWaitsForKoresContinue(other: String) async throws {
        let (rig, b) = try reportRig("claude", other, "Builder")
        defer { done(rig) }
        _ = Grace()
        _ = try await send(rig, "Builder", "do it")
        let cliB = try await backend(of: "do it")
        cliB.sink.yield(.turnStarted("t1", origin: .user, at: .now))
        work(cliB, "t1")
        cliB.sink.yield(.compacted(at: .now, auto: true))
        cliB.sink.yield(.turnFinished("t1", .completed, duration: nil))
        #expect(await settles { cliB.sent.contains("Continue") }, "\(cliB.sent)")
        await quiet()
        #expect(reports().isEmpty && b.arsenalReportTo != nil, "\(reports())")
        cliB.sink.yield(.turnStarted("t2", origin: .user, at: .now))
        cliB.sink.yield(.text("c2", .answer, "All done."))
        cliB.sink.yield(.turnFinished("t2", .completed, duration: nil))
        #expect(await settles { reports() == [line(b, .endedTurn, last: "All done.")] }, "\(reports())")
    }
}
