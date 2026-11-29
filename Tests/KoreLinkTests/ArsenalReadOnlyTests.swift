import Foundation
import Testing

@testable import KoreLink
@testable import KoreUI
@testable import src

/// A Codex chat an agent opens in Read only (a mode Codex has, off the menu) stays in it once its
/// CLI loads: a new chat's unoffered mode gives way to the first only for modes the CLI lacks,
/// never to one freer than what was asked.
extension AgentChannelTests.ArsenalParityTests {
    @Test func aReadOnlyCodexChatStaysReadOnlyOnceItsCLILoads() async throws {
        let rig = try remindRig("claude")
        defer { finishRemind(rig) }
        final class Made { var backends: [ParityStandIn] = [] }
        let made = Made()
        StorylineSeams.backend = { _, _ in
            let backend = ParityStandIn()
            made.backends.append(backend)
            return backend
        }
        let chat: Chat
        switch rig.mac.arsenalNewChat(provider: "codex", model: nil, mode: "read only", under: rig.macCaller, quiet: true) {
        case .success(let opened): chat = opened
        case .failure(let refusal): Issue.record("\(refusal.message)"); return
        }
        #expect(chat.controls.mode == CodexModes.readOnly)
        #expect(chat.arsenalSend("hi", from: "Lead").isSuccess)
        for _ in 0..<50 where made.backends.isEmpty { await Task.yield() }
        let backend = try #require(made.backends.last)
        let model = ModelOption(id: "gpt-6-luna", name: "GPT-6 Luna", resolved: "gpt-6-luna", efforts: [])
        backend.sink.yield(.controlsLoaded(ChatControls(models: [model], model: model.id, commands: [])))
        for _ in 0..<50 where chat.controls.models.isEmpty { await Task.yield() }
        for _ in 0..<20 { await Task.yield() }
        #expect(!chat.controls.models.isEmpty, "the controls loaded")
        #expect(chat.controls.mode == CodexModes.readOnly, "\(chat.controls.mode)")
    }
}

extension Result {
    fileprivate var isSuccess: Bool { if case .success = self { true } else { false } }
}
