@testable import AgentTools
import Foundation
import Testing

@testable import KoreCore
@testable import KoreUI
@testable import src

/// The Always rules agents keep, at a chat on this Mac (Edge Cases FC1-3, 0.3.14): recorded with
/// who, at what tier and when; Codex's kept by Kore, its later cards allowed only after the checks;
/// listed in Arsenal's popup with Revoke; Claude's hook told the folder.
@MainActor
@Suite("Arsenal: agents' Always rules at a chat", .serialized)
struct AgentRulesChatTests {
    typealias Backend = ArsenalAutoAskTests.Backend

    final class Place {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("agent-rules-chat-\(UUID().uuidString.prefix(8))", isDirectory: true)
        var folder: URL { root.appendingPathComponent("proj", isDirectory: true) }
        init() throws { try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true) }
        deinit { try? FileManager.default.removeItem(at: root) }
    }

    func chat(_ provider: ProviderDescriptor, _ place: Place, _ backend: Backend) async -> Chat {
        StorylineSeams.backend = { _, _ in backend }
        let chat = Chat(provider: provider, folder: place.folder)
        await chat.start()
        StorylineSeams.backend = nil
        return chat
    }

    static func card(_ id: String, _ command: String, codex: Bool, cwd: String? = nil) -> Approval {
        var card = Approval(id: id, title: "Run \(command)", detail: nil, body: command, canAlwaysAllow: true, questions: [])
        card.tool = codex ? "commandExecution" : "Bash"
        card.command = command
        card.cwd = cwd
        if !codex { card.alwaysRule = command }
        return card
    }

    func until(_ check: () -> Bool) async {
        for _ in 0..<400 where !check() { await Task.yield() }
    }

    /// Claude: the CLI keeps the rule (Always allow as the person's); Kore's record beside its
    /// settings says who, at what tier, when; the folder is noted so a lower tier finds it.
    @Test func aClaudeAlwaysIsRecorded() async throws {
        let place = try Place()
        let backend = Backend()
        let target = await chat(.claude, place, backend)
        defer { target.close() }
        let caller = Chat(provider: .claude, folder: place.folder)
        target.approvals.apply(.approvalRequested(Self.card("a1", "make test", codex: false)))
        #expect((try? target.arsenalAnswer("a1", [], deny: false, always: true, by: caller, tier: .drive).get()) == "Always allowed.")
        await until { !backend.answered.isEmpty }
        #expect(backend.answered == ["a1 allowAlways"])
        let kept = try #require(AgentRules.claude(folder: place.folder.path).first)
        #expect(kept.rule == "make test" && kept.byChat == caller.arsenalKey && kept.tier == "drive" && kept.by.contains("(\(caller.shortID))"))
        #expect(kept.existed == false && kept.at > 0)
        // Its agent lowered: the rule lapses (the folder was noted in Kore's state).
        AgentRules.lapse(byChat: caller.arsenalKey, tier: "own", home: target.services.agentRulesHome)
        #expect(AgentRules.claude(folder: place.folder.path).first?.lapsed == true)
    }

    /// Codex: Kore answers the card once and keeps the rule for that chat; its later card for the
    /// line is allowed by Kore, saying by which rule. Run from the home folder (critical there),
    /// or after the agent's tier dropped, the card stays with why.
    @Test func aCodexAlwaysIsKoresAndEachLaterCardIsChecked() async throws {
        let place = try Place()
        let backend = Backend()
        let target = await chat(.codex, place, backend)
        defer { target.close() }
        let caller = Chat(provider: .claude, folder: place.folder)
        target.approvals.apply(.approvalRequested(Self.card("c1", "rm -rf build", codex: true)))
        #expect((try? target.arsenalAnswer("c1", [], deny: false, always: true, by: caller, tier: .drive).get()) == "Always allowed.")
        await until { !backend.answered.isEmpty }
        #expect(backend.answered == ["c1 allow"] && target.alwaysAllowed)
        let kept = try #require(AgentRules.codex(chat: target.arsenalKey, home: target.services.agentRulesHome).first)
        #expect(kept.rule == "rm -rf build" && kept.byChat == caller.arsenalKey && kept.provider == "codex")

        backend.sink.yield(.approvalRequested(Self.card("c2", "rm -rf build", codex: true, cwd: place.folder.path)))
        await until { backend.answered.count == 2 }
        #expect(backend.answered.last == "c2 allow" && target.approvals.pending.isEmpty)
        #expect(target.transcript.entries.contains { $0.text.hasPrefix("Allowed by the Always rule \u{201C}") })
        // Another line: the card, as ever.
        backend.sink.yield(.approvalRequested(Self.card("c3", "rm -rf dist", codex: true, cwd: place.folder.path)))
        await until { target.approvals.pending.count == 1 }
        #expect(target.approvals.pending.map(\.id) == ["c3"] && backend.answered.count == 2)
        // The same line from the home folder: a removal at its top.
        let home = ProcessInfo.processInfo.environment["HOME"] ?? NSHomeDirectory()
        backend.sink.yield(.approvalRequested(Self.card("c4", "rm -rf build", codex: true, cwd: home)))
        await until { target.approvals.pending.count == 2 }
        #expect(target.approvals.pending.map(\.id) == ["c3", "c4"] && backend.answered.count == 2)
        #expect(target.transcript.entries.contains { $0.text.contains("removes or overwrites") })
        // The agent's tier dropped: asked again.
        AgentRules.lapse(byChat: caller.arsenalKey, tier: "watch", home: target.services.agentRulesHome)
        backend.sink.yield(.approvalRequested(Self.card("c5", "rm -rf build", codex: true, cwd: place.folder.path)))
        await until { target.approvals.pending.count == 3 }
        #expect(target.approvals.pending.last?.id == "c5" && backend.answered.count == 2)
        #expect(target.transcript.entries.contains { $0.text.contains("no longer has") })
    }

    /// Arsenal's popup lists the chat's agents' rules with who and Revoke; Revoke takes it back
    /// and the settings lose the entry the Always put there.
    @Test func thePopupListsThemAndRevokes() async throws {
        let place = try Place()
        let backend = Backend()
        let target = await chat(.claude, place, backend)
        defer { target.close() }
        let caller = Chat(provider: .claude, folder: place.folder)
        target.approvals.apply(.approvalRequested(Self.card("a1", "make test", codex: false)))
        _ = target.arsenalAnswer("a1", [], deny: false, always: true, by: caller, tier: .own)
        // What the CLI writes for the Always.
        try KoreAlwaysRule.keep("make test", project: place.folder.path)
        try KoreAlwaysRule.keep("ls", project: place.folder.path)

        let items = ArsenalAgentRules.items(target).filter { !$0.separator }
        let row = try #require(items.first)
        #expect(row.title == "Agents' Always rules" && row.key == "1" && row.children.first?.title == "make test")
        let facts = row.children.first?.children.map { "\($0.title)=\($0.key ?? "")" } ?? []
        #expect(facts.contains("Kept by=\u{201C}\(Chat.senderName(caller.title))\u{201D} (\(caller.shortID))") && facts.contains("At=Window"))
        let revoke = try #require(row.children.first?.children.first { $0.title == "Revoke" }?.action)
        revoke()
        #expect(AgentRules.claude(folder: place.folder.path).first?.revoked == true && ArsenalAgentRules.items(target).isEmpty)
        #expect(KoreAlwaysRule.bashRules(in: place.folder.appendingPathComponent(".claude/settings.local.json").path) == ["ls"])
    }

    /// Claude's hook carries the folder whose agents' rules it checks; a folder with none adds nothing.
    @Test func theHookLineCarriesTheFolder() {
        let kept = ClaudeBackend.askHook
        defer { ClaudeBackend.askHook = kept }
        ClaudeBackend.askHook = "'/x/kore' hook pretool"
        let line = ClaudeBackend.askHook(for: "default", pass: nil, agentRules: "/a b/proj")
        #expect(line == "'/x/kore' hook pretool \(AgentRules.flag) \(AgentRules.argument("/a b/proj"))")
        #expect(ClaudeBackend.askHook(for: "default", pass: nil, agentRules: nil) == nil)
    }
}
