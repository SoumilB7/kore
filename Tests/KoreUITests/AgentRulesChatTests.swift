@testable import AgentTools
import Foundation
import Testing

@testable import KoreCore
@testable import KoreUI
@testable import src

extension HostOverrideTests {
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
        AgentRules.lapse(byChat: caller.arsenalKey, tier: "own", home: target.services.agentRulesHome)
        #expect(AgentRules.claude(folder: place.folder.path).first?.lapsed == true)
    }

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
        backend.sink.yield(.approvalRequested(Self.card("c3", "rm -rf dist", codex: true, cwd: place.folder.path)))
        await until { target.approvals.pending.count == 1 }
        #expect(target.approvals.pending.map(\.id) == ["c3"] && backend.answered.count == 2)
        let home = ProcessInfo.processInfo.environment["HOME"] ?? NSHomeDirectory()
        backend.sink.yield(.approvalRequested(Self.card("c4", "rm -rf build", codex: true, cwd: home)))
        await until { target.approvals.pending.count == 2 }
        #expect(target.approvals.pending.map(\.id) == ["c3", "c4"] && backend.answered.count == 2)
        #expect(target.transcript.entries.contains { $0.text.contains("removes or overwrites") })
        AgentRules.lapse(byChat: caller.arsenalKey, tier: "watch", home: target.services.agentRulesHome)
        backend.sink.yield(.approvalRequested(Self.card("c5", "rm -rf build", codex: true, cwd: place.folder.path)))
        await until { target.approvals.pending.count == 3 }
        #expect(target.approvals.pending.last?.id == "c5" && backend.answered.count == 2)
        #expect(target.transcript.entries.contains { $0.text.contains("no longer has") })
    }

    @Test func thePopupListsThemAndRevokes() async throws {
        let place = try Place()
        let backend = Backend()
        let target = await chat(.claude, place, backend)
        defer { target.close() }
        let caller = Chat(provider: .claude, folder: place.folder)
        target.approvals.apply(.approvalRequested(Self.card("a1", "make test", codex: false)))
        _ = target.arsenalAnswer("a1", [], deny: false, always: true, by: caller, tier: .own)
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

    @Test func theHookLineCarriesTheFolder() {
        let kept = ClaudeBackend.askHook
        defer { ClaudeBackend.askHook = kept }
        ClaudeBackend.askHook = "'/x/kore' hook pretool"
        let line = ClaudeBackend.askHook(for: "default", pass: nil, agentRules: "/a b/proj")
        #expect(line == "'/x/kore' hook pretool \(AgentRules.flag) \(AgentRules.argument("/a b/proj"))")
        #expect(ClaudeBackend.askHook(for: "default", pass: nil, agentRules: nil) == nil)
    }
}
}

typealias AgentRulesChatTests = HostOverrideTests.AgentRulesChatTests
