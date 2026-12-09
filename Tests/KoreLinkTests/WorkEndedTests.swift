import AgentTools
import Foundation
import KoreCore
@testable import src
import Testing
@testable import KoreLink
@testable import KoreUI

extension AgentChannelTests.SendWakeTests {
    @Test(arguments: ["claude", "codex"])
    func aCompactionRunningPastTheTurnHoldsTheReportAsItHoldsTheQueue(other: String) async throws {
        let (rig, b) = try reportRig("claude", other, "Builder")
        defer { done(rig) }
        let grace = Grace()
        _ = try await send(rig, "Builder", "tidy the notes")
        let cliB = try await backend(of: "tidy the notes")
        turn(cliB, "t1", during: [.compactionStarted(auto: true)])
        await quiet()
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
