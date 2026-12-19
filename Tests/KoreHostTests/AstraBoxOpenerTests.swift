import AgentTools
import Foundation
import KoreCore
import Testing

@testable import KoreHost
@testable import LinkProtocol
@testable import src

extension HostArsenalTests {
    @Test(arguments: ["claude", "codex"])
    func onTheBoxOnlyTheOpenerAnswersItsHelpersFileCardAndStopsIt(_ provider: String) async throws {
        let made = Made()
        let (rig, _, _) = try rig(made)
        defer { rig.finish() }
        let hc = try #require(rig.host.newChat(folder: rig.folder.path, provider: provider, modelId: nil))
        let target = try #require(rig.host.newChat(folder: rig.folder.path, provider: provider, modelId: nil))
        let me = try caller(rig, hc)
        let socket = rig.paths.agentSocket.path
        let short = AgentRefs.short(target.id)
        let theirs = try #require(rig.host.live(target))
        rig.host.arsenalSaid("own", hc)
        var card = autoAsk("g1", "rm -rf old/", folder: rig.folder.path)
        card.fileGuard = true
        card.tool = provider == "codex" ? "commandExecution" : "Bash"
        theirs.approvals.apply(.approvalRequested(card))
        func said(_ answer: (ok: Bool, text: String)) -> String { Self.data(answer.text)["message"] as? String ?? answer.text }
        let stranger = await ask("kore_answer", me, socket: socket, ["chat": short, "card": "g1", "deny": true])
        #expect(!stranger.ok && stranger.text.contains(Chat.helperCardLine), "\(stranger.text)")
        target.setOpener(ArsenalOpener(by: hc.id, turn: nil))
        let opener = await ask("kore_answer", me, socket: socket, ["chat": short, "card": "g1", "allow": true])
        #expect(opener.ok && said(opener) == "Ran once.", "\(opener.text)")
        #expect(theirs.approvals.pending.isEmpty && theirs.transcriptView.entries.contains { $0.kind == .notice && $0.text.hasPrefix("Allowed by \u{201C}") })
        var home = autoAsk("g2", "rm -rf ~", folder: rig.folder.path)
        home.fileGuard = true
        home.tool = card.tool
        theirs.approvals.apply(.approvalRequested(home))
        let rm = await ask("kore_answer", me, socket: socket, ["chat": short, "card": "g2", "allow": true])
        #expect(!rm.ok && rm.text.contains("a home folder or a system path"), "\(rm.text)")
        let stop = await ask("kore_stop", me, socket: socket, ["chat": short])
        #expect(stop.ok, "\(stop.text)")
    }
}
