import AgentTools
import Foundation
import KoreCore
@testable import src
import Testing
@testable import KoreLink
@testable import LinkProtocol
@testable import KoreUI

/// A chat's two ways to send another (the owner, 2026-12-03): `kore_send` queues by default,
/// Kore holding the message until that chat's work ends; `when: now` sends it to its CLI at once,
/// into the running turn. `kore_ask` the same.
extension AgentChannelTests.SendWakeTests {
    func send(_ rig: Rig, _ chat: String, _ text: String, when: String?) async throws -> (ok: Bool, code: String?, message: String, short: String?) {
        var args: [String: Any] = ["chat": chat, "text": text]
        if let when { args["when"] = when }
        let channel = try #require(AgentChannel.current)
        return Rig.said(await channel.boxCall(chat: rig.caller.id.uuidString, "chat.send", args))
    }

    @Test(arguments: ["claude", "codex"])
    func aChatsSendQueuesByDefaultAndNowGoesAtOnce(other: String) async throws {
        let (rig, b) = try reportRig("claude", other, "Builder")
        defer { done(rig) }
        _ = Grace()
        // Idle: a queued message goes at once, as ever.
        let first = try await send(rig, "Builder", "start", when: nil)
        #expect(first.ok && first.message == "Sent.", "\(first)")
        let cliB = try await backend(of: "start")
        cliB.sink.yield(.turnStarted("t1", origin: .user, at: .now))
        await quiet()
        let held = try await send(rig, "Builder", "queued one", when: nil)
        #expect(held.ok && held.message == Chat.heldLine && !cliB.sent.contains("queued one") && b.heldCount == 1, "\(held)")
        let now = try await send(rig, "Builder", "now one", when: "now")
        #expect(now.ok && now.message.hasPrefix("Sent into its running turn") && cliB.sent.last == "now one" && cliB.queuedIDs.count == 1, "\(now)")
        // Its CLI takes "now one" into the turn; the turn ends: the held one goes, then.
        cliB.sink.yield(.queuedMessage(id: try #require(cliB.queuedIDs.last), .inTurn(after: nil)))
        work(cliB, "t1")
        cliB.sink.yield(.turnFinished("t1", .completed, duration: nil))
        #expect(await settles { cliB.sent.last == "queued one" }, "\(cliB.sent)")
        #expect(b.heldCount == 0 && b.arsenalReportTo == rig.caller.id)
    }

    /// `kore send --now` / `--queue`, and the tools' `when`, reach the channel as they say.
    @Test func theToolsAndTheCommandSayWhen() throws {
        let send = try #require(AgentTools.tool("kore_send"))
        let ask = try #require(AgentTools.tool("kore_ask"))
        #expect(send.args.contains { $0.0 == "when" } && ask.args.contains { $0.0 == "when" })
        #expect(AgentChannel.when(AgentArgs()) == .queue)
        var args = AgentArgs()
        args.when = "now"
        #expect(AgentChannel.when(args) == .now)
        args.when = "later"
        #expect(AgentChannel.when(args) == .queue)
    }
}
