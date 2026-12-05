import Foundation
import KoreCore
@testable import src
import Testing

@testable import KoreUI

/// A sub-agent's kind (fork or fresh) as each CLI says it, kept with the agent and shown as its
/// hover line. Shapes from a gpt-6-luna probe (Codex 0.170, 2026-12-05): a `fork_turns: "all"`
/// child's thread has `forkedFromId` (its parent), a `"none"` child's is null; both have
/// `parentThreadId`. Live spawn items carry the resolved model either way.
@MainActor
@Suite("Sub-agent kind")
struct AgentKindTests {
    static func kinds(_ events: [ChatEvent]) -> [String: AgentKind?] {
        Dictionary(uniqueKeysWithValues: events.compactMap { if case .agentSpawned(let info) = $0 { (info.id, info.kind) } else { nil } })
    }

    @Test func claudeSaysForkOrFreshAtTheSpawn() throws {
        let t = ClaudeTranslator(folder: ActiveCommandsTests.folder, sessionId: "s1")
        let events = try ActiveCommandsTests.claude(
            t,
            [
                ActiveCommandsTests.claudeCall("fork-call", "Agent", #"{"description":"Audit it","prompt":"Go","subagent_type":"fork"}"#),
                #"{"type":"system","subtype":"task_started","task_id":"a1","tool_use_id":"fork-call","description":"Audit it","task_type":"local_agent"}"#,
                ActiveCommandsTests.claudeCall("explore-call", "Agent", #"{"description":"Find it","prompt":"Go","subagent_type":"Explore"}"#),
                #"{"type":"system","subtype":"task_started","task_id":"a2","tool_use_id":"explore-call","description":"Find it","task_type":"local_agent"}"#,
            ])
        let kinds = Self.kinds(events)
        #expect(kinds["fork-call"] == .fork)
        #expect(kinds["explore-call"] == .fresh)
    }

    @Test func codexIsFreshAtTheSpawnOnlyWhenAModelOrEffortWasAsked() {
        let t = CodexTranslator(folder: ActiveCommandsTests.folder)
        ActiveCommandsTests.codex(t, "turn/started", #"{"turn":{"id":"t1"}}"#)
        func spawn(_ id: String, _ thread: String, extra: String) {
            ActiveCommandsTests.codex(
                t, "item/started",
                #"{"item":{"type":"collabAgentToolCall","id":""# + id + #"","tool":"spawnAgent","status":"inProgress","senderThreadId":"root","receiverThreadIds":[""#
                    + thread + #""],"prompt":"Go","agentsStates":{}"# + extra + "}}")
        }
        spawn("s1", "child-model", extra: #","model":"gpt-6-luna""#)
        spawn("s2", "child-effort", extra: #","reasoningEffort":"low""#)
        spawn("s3", "child-unsaid", extra: "")
        // What luna sends: the resolved model, which a fork has too.
        ActiveCommandsTests.codex(
            t, "item/started",
            #"{"item":{"type":"subAgentActivity","id":"c1","kind":"started","agentThreadId":"child-activity","agentPath":"/root/reply_all","model":"gpt-6-luna","reasoningEffort":"high"}}"#)
        let kinds = Self.kinds(t.take().events)
        #expect(kinds["child-model"] == .fresh)
        #expect(kinds["child-effort"] == .fresh)
        #expect(kinds["child-unsaid"] == .some(nil))
        #expect(kinds["child-activity"] == .some(nil))
    }

    @Test func aCodexChildsThreadSaysWhetherItWasForked() throws {
        func thread(_ json: String) throws -> JSONValue { try JSONValue.parse(Data(json.utf8)) }
        #expect(CodexSession.forked(try thread(#"{"id":"c","parentThreadId":"p","forkedFromId":"p"}"#)) == true)
        #expect(CodexSession.forked(try thread(#"{"id":"c","parentThreadId":"p","forkedFromId":null}"#)) == false)
        // Not a sub-agent's thread (a chat forked by the user has forkedFromId too): no kind.
        #expect(CodexSession.forked(try thread(#"{"id":"c","parentThreadId":null,"forkedFromId":"p"}"#)) == nil)
    }

    @Test func aReplayedCodexChildTakesItsKindFromItsThread() {
        let t = CodexTranslator(folder: ActiveCommandsTests.folder)
        var forked = CodexAgentThread(nickname: "Linnaeus")
        forked.forked = true
        var fresh = CodexAgentThread(nickname: "Mendel")
        fresh.forked = false
        t.agentThreads = ["a": forked, "b": fresh]
        ActiveCommandsTests.codex(t, "turn/started", #"{"turn":{"id":"t1"}}"#)
        for id in ["a", "b"] {
            ActiveCommandsTests.codex(
                t, "item/started",
                #"{"item":{"type":"subAgentActivity","id":"x"# + id + #"","kind":"started","agentThreadId":""# + id + #"","agentPath":"/root/"# + id + #""}}"#)
        }
        let kinds = Self.kinds(t.take().events)
        #expect(kinds["a"] == .fork)
        #expect(kinds["b"] == .fresh)
    }

    @Test func aKindLearntLaterReachesTheAgentAndSurvivesCoding() throws {
        let store = TranscriptStore()
        store.apply(.agentSpawned(AgentInfo(id: "c", parent: .main, toolId: "c", name: "Hume", type: nil, model: nil, prompt: nil, background: false)))
        #expect(store.agent("c")?.kind == nil)
        store.apply(.agentKind(id: "c", .fork))
        #expect(store.agent("c")?.kind == .fork)
        let data = try JSONEncoder().encode(ChatEvent.agentKind(id: "c", .fresh))
        #expect({ if case .agentKind("c", .fresh) = try? JSONDecoder().decode(ChatEvent.self, from: data) { true } else { false } }())
    }

    @Test func eachKindHasOneLine() {
        #expect(AgentKind.fork.hoverLine == "Fork · knows this chat")
        #expect(AgentKind.fresh.hoverLine == "Fresh · starts from its brief")
    }
}
