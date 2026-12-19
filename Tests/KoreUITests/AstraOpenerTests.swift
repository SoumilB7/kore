import AgentTools
import Foundation
import Testing

@testable import KoreCore
@testable import KoreUI
@testable import src

extension HostOverrideTests.HelperFileGuardChatTests {
    static func guardCard(_ id: String, _ command: String, codex: Bool) -> Approval {
        var card = Approval(id: id, title: HelperFileGuard.line([String(command.dropFirst(7))]), detail: nil, body: nil, canAlwaysAllow: false, questions: [])
        card.autoStop = true
        card.fileGuard = true
        card.tool = codex ? "commandExecution" : "Bash"
        card.command = command
        card.cwd = folder.path
        return card
    }

    @Test(arguments: [ProviderDescriptor.claude, .codex])
    func theOpenerAllowsOrDeniesItsHelpersFileCardAndAStrangerCant(_ provider: ProviderDescriptor) async {
        let codex = provider == .codex
        let backend = Backend()
        StorylineSeams.backend = { _, _ in backend }
        let helper = Chat(provider: provider, folder: Self.folder)
        await helper.start()
        StorylineSeams.backend = nil
        defer { helper.close() }
        let parent = Chat(provider: .claude, folder: Self.folder), stranger = Chat(provider: .codex, folder: Self.folder)
        helper.opener = ArsenalOpener(by: parent.arsenalKey, turn: nil)
        for id in ["g1", "g2", "g3"] { helper.approvals.apply(.approvalRequested(Self.guardCard(id, id == "g3" ? "rm -rf ~" : "rm -rf old/", codex: codex))) }
        for deny in [false, true] {
            let refused = helper.arsenalAnswer("g1", [], deny: deny, allow: !deny, by: stranger, opened: false, tier: .device)
            #expect(refused.failureLine == Chat.helperCardLine, "\(refused)")
        }
        #expect(helper.arsenalAnswer("g1", [], deny: false, always: true, by: parent, opened: true, tier: .own).failureLine == "This card has no Always allow: run it once.")
        #expect(helper.arsenalAnswer("g3", [], deny: false, allow: true, by: parent, opened: true, tier: .device).failureLine?.hasPrefix("Only you allow this") == true)
        #expect((try? helper.arsenalAnswer("g1", [], deny: false, allow: true, by: parent, opened: true, tier: .own).get()) == "Ran once.")
        #expect((try? helper.arsenalAnswer("g2", [], deny: true, by: parent, opened: true, tier: .own).get()) == "Denied.")
        for _ in 0..<200 where backend.answered.count < 2 { await Task.yield() }
        #expect(backend.answered == ["g1 allow", "g2 deny"] && helper.approvals.pending.map(\.id) == ["g3"], "\(backend.answered)")
        let lines = helper.transcript.entries.map(\.text)
        #expect(lines.contains { $0.hasPrefix("Allowed by \u{201C}") } && lines.contains { $0.hasPrefix("Denied by \u{201C}") }, "\(lines)")
    }
}

extension Result where Failure == ArsenalRefusal {
    var failureLine: String? { if case .failure(let refusal) = self { refusal.message } else { nil } }
}
