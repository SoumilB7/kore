import AgentTools
import Foundation
import Testing

@testable import KoreCore
@testable import KoreUI
@testable import src

/// The delete guard in a chat an Arsenal chat opened: Kore's hook rides its CLI in any mode while
/// it's a helper (and goes once the owner takes it over); the hook's ask is a card that says in
/// one line what goes; only the owner allows it, never an agent, the one that opened it included.
@MainActor
@Suite("Helper delete guard: the card and who allows it", .serialized)
struct HelperDeleteGuardTests {
    static let folder = URL(fileURLWithPath: "/tmp/kore-helper-delete-guard")

    @MainActor final class Backend: ChatBackend {
        let events: AsyncStream<ChatEvent>
        let sink: AsyncStream<ChatEvent>.Continuation
        var sessionId: String? { "test" }
        var answered: [String] = []
        var guards: [Bool] = []

        init() { (events, sink) = AsyncStream.makeStream() }
        func start() async throws {}
        func send(_ text: String, files: [Attachments.File], queued: String?, id: String?) async throws -> Bool { true }
        func interrupt() async {}
        func respond(to approvalID: String, _ decision: Decision) async { answered.append("\(approvalID) \(decision)") }
        func setDeleteGuard(_ on: Bool) async { guards.append(on) }
        func setMode(_ id: String) async throws {}
        func setPlanMode(_ on: Bool) async {}
        func setModel(_ id: String) async throws {}
        func setEffort(_ level: String) async {}
        func rename(_ title: String) async throws {}
        func stopAgent(_ id: String) async {}
        func agentHistory(_ id: String) async -> [ChatEvent] { [] }
        func fork(message id: String?, text: String) async throws -> ForkStart { .fresh }
        func forkAtEnd() async throws -> ForkStart { .fresh }
        func rollback(message id: String?, text: String) async throws -> (events: [ChatEvent], more: Bool) { ([], false) }
        func earlier() async -> (events: [ChatEvent], more: Bool)? { nil }
        func close() async { sink.finish() }
    }

    /// Kore's hook asking about `command` with `reason`, as claude sends it, and its card.
    static func card(_ command: String, reason: String) throws -> Approval {
        let request: JSONValue = .object([
            "subtype": "can_use_tool", "tool_name": "Bash", "input": .object(["command": .string(command)]), "tool_use_id": "toolu_d",
            "decision_reason_type": "hook", "decision_reason": .string(reason), "decision_reason_hook_event": "PreToolUse",
        ])
        let translator = ClaudeTranslator(folder: folder, sessionId: nil)
        translator.translate(.permissionRequest(PermissionRequest(id: "r-del", request)))
        return try #require(translator.take().events.compactMap { if case .approvalRequested(let a) = $0 { a } else { nil } }.first)
    }

    @Test func theCardSaysWhatGoesInOneLineWithNoAlwaysAllow() throws {
        let card = try Self.card("rm -rf old/ old-backup/ old-notes.md", reason: KoreDeleteGuard.reason(["old/", "old-backup/", "old-notes.md"]))
        #expect(card.title == "Deletes old/, old-backup/ and old-notes.md")
        #expect(card.deleteGuard && card.autoStop && !card.canAlwaysAllow && card.alwaysRule == nil)
        // Another hook's ask stays as it was.
        let other = try Self.card("sudo reboot", reason: "Kore asks you first.")
        #expect(!other.deleteGuard && other.title.hasPrefix("Auto asks: sudo reboot"))
        // On the wire (a phone, a box) it keeps saying so.
        let again = try JSONDecoder().decode(Approval.self, from: JSONEncoder().encode(card))
        #expect(again.deleteGuard && again.title == card.title)
    }

    @Test func onlyTheOwnerAllowsItNoAgentNotEvenTheOneThatOpenedIt() async throws {
        let card = try Self.card("rm -rf old/", reason: KoreDeleteGuard.reason(["old/"]))
        let backend = Backend()
        StorylineSeams.backend = { _, _ in backend }
        let helper = Chat(provider: .claude, folder: Self.folder)
        await helper.start()
        StorylineSeams.backend = nil
        defer { helper.close() }
        let parent = Chat(provider: .claude, folder: Self.folder)
        parent.setMode("auto", remember: false)
        helper.opener = ArsenalOpener(by: parent.arsenalKey, turn: nil)
        helper.approvals.apply(.approvalRequested(card))
        for (caller, tier) in [(parent, ArsenalTier.device), (Chat(provider: .claude, folder: Self.folder), ArsenalTier.device)] {
            for always in [false, true] {
                let said = helper.arsenalAnswer("r-del", [], deny: false, allow: !always, always: always, by: caller, tier: tier)
                guard case .failure(let refusal) = said else { Issue.record("allowed by an agent"); continue }
                #expect(refusal.message == Chat.deleteGuardLine)
            }
        }
        #expect(helper.approvals.pending.map(\.id) == ["r-del"] && backend.answered.isEmpty)
        // An agent may still deny it; the owner's Run once is what the CLI gets as allow.
        helper.answer(card, .allow)
        for _ in 0..<200 where backend.answered.isEmpty { await Task.yield() }
        #expect(backend.answered == ["r-del allow"])
    }

    @Test func theGuardFollowsTheOpenerUntilTheOwnerTakesItOver() async {
        let backend = Backend()
        StorylineSeams.backend = { _, _ in backend }
        let chat = Chat(provider: .claude, folder: Self.folder)
        await chat.start()
        StorylineSeams.backend = nil
        defer { chat.close() }
        chat.opener = ArsenalOpener(by: "k-parent", turn: "t1")
        chat.opener = ArsenalOpener(by: "k-parent", turn: "t2")
        chat.opener = nil
        for _ in 0..<200 where backend.guards.count < 2 { await Task.yield() }
        #expect(backend.guards == [true, false], "on once, off once: a new turn of the same opener changes nothing")
    }

    @Test func claudesHookRidesAHelperInAnyModeWithAPassBesideIt() {
        let was = ClaudeBackend.askHook
        ClaudeBackend.askHook = "'k' hook pretool"
        defer { ClaudeBackend.askHook = was }
        let pass = KoreAskList.Pass(command: "sudo reboot", cwd: "/tmp", until: Date().addingTimeInterval(60))
        #expect(ClaudeBackend.askHook(for: "default", pass: nil) == nil)
        #expect(ClaudeBackend.askHook(for: "default", pass: pass) == nil, "a pass rides only Auto")
        #expect(ClaudeBackend.askHook(for: "bypassPermissions", pass: nil, guardDeletes: true) == "'k' hook pretool --guard-deletes")
        #expect(ClaudeBackend.askHook(for: "auto", pass: pass, guardDeletes: true) == "'k' hook pretool --guard-deletes --once " + pass.argument)
    }
}
