import AgentTools
import Foundation
import KoreCore
@testable import src
import Testing
@testable import KoreLink
@testable import KoreUI

/// The report goes when the work really ends (the owner via Kore-main, 0.3.12). A card: the
/// sender hears "waiting on a card" once per card, and again at the end (its turn's end, a stop,
/// its CLI ending). A turn Kore carries on with its own "Continue" isn't the end.
extension AgentChannelTests.SendWakeTests {
    func card(_ id: String, _ title: String) -> Approval {
        Approval(id: id, title: title, detail: nil, body: "git push", canAlwaysAllow: false, questions: [])
    }

    /// The sender's turn for the last wake ends: it's idle for the next one.
    func senderIdle(_ turn: String) async throws {
        let cliA = try #require(WakeBackend.made.last { $0.sent.contains { $0.hasPrefix(KoreReportWords.wakeHead) } })
        self.turn(cliA, turn)
        await quiet()
    }

    /// A card, answered, then the turn's end: two reports, the second with its last line.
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
        // Answered; the turn goes on and ends.
        cliB.sink.yield(.approvalWithdrawn("r1"))
        cliB.sink.yield(.text("b1", .answer, "Pushed to origin/next."))
        cliB.sink.yield(.turnFinished("t1", .completed, duration: nil))
        #expect(await settles { reports().count == 2 }, "\(reports())")
        #expect(reports().last == line(b, .endedTurn, last: "Pushed to origin/next."))
        #expect(b.arsenalReportTo == nil)
    }

    /// A card denied, then a stop: "stopped".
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

    /// The same card asked again, and still waiting as the turn ends: no more reports for it.
    /// Another card: one report of its own.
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

    /// The CLI's own compaction cut the turn (nothing after it): Kore sends "Continue", and that
    /// turn's end is the report.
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
