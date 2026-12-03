import AgentTools
import Foundation
import KoreCore
@testable import src
import Testing
@testable import KoreLink
@testable import KoreUI

/// One rule for when a chat's work has ended (`Chat.workEnded`), for the report to the chat that
/// gave it and for Kore's queue (Verifier, 2026-12-03): before, the report had its own, and the two
/// disagreed when a turn ended with the CLI's own compaction still running past it.
extension AgentChannelTests.SendWakeTests {
    /// A turn ends while its CLI's compaction still runs: the work hasn't ended, for the queue
    /// and the report alike; once the compaction is done it has, and the report goes, once.
    @Test(arguments: ["claude", "codex"])
    func aCompactionRunningPastTheTurnHoldsTheReportAsItHoldsTheQueue(other: String) async throws {
        let (rig, b) = try reportRig("claude", other, "Builder")
        defer { done(rig) }
        let grace = Grace()
        _ = try await send(rig, "Builder", "tidy the notes")
        let cliB = try await backend(of: "tidy the notes")
        turn(cliB, "t1", during: [.compactionStarted(auto: true)])
        await quiet()
        // Before: the report said "ended" here while the queue held its messages.
        #expect(!b.workEnded && !b.queueGoesNow)
        #expect(reports().isEmpty && b.arsenalReportHeld, "\(reports())")
        cliB.sink.yield(.compacted(at: .now, auto: true))
        await quiet()
        #expect(b.workEnded && reports().isEmpty)
        grace.run()
        #expect(await settles { reports() == [line(b, .endedTurn)] }, "\(reports())")
        #expect(!b.arsenalReportHeld)
    }
}
