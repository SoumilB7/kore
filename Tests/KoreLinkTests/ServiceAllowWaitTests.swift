import Foundation
import KoreTrust
import Testing

@testable import KoreLink

extension AgentChannelTests.ServiceSendTests {
    @Test func anAllowOutlivesTheHelloDeadline() async throws {
        let (rig, cards) = try await rig()
        defer { finish(rig) }
        let deadlines = DeadlineBox()
        let before = AgentChannel.afterHello
        AgentChannel.afterHello = { _, run in deadlines.runs.append(run) }
        defer { AgentChannel.afterHello = before }
        cards.hold = true
        let asked = Task { await say(rig, ["type": "hello", "proto": 1, "client": "kore", "allow": ["name": "watcher"]])[0] }
        await until { cards.answer != nil && !deadlines.runs.isEmpty }
        for run in deadlines.runs { run() }
        cards.answer?(true)
        let allowed = await asked.value
        #expect(allowed?["type"] as? String == "allowed", "\(String(describing: allowed?.object))")
        #expect(AgentChannel.serviceGrants.load("watcher") != nil)
    }

    @MainActor final class DeadlineBox {
        var runs: [@MainActor () -> Void] = []
    }
}
