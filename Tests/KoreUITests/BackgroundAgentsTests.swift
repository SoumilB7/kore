import Foundation
import KoreCore
@testable import src
import Testing

@testable import KoreUI

@MainActor
@Suite("Background agents")
struct BackgroundAgentsTests {
    private static let fixture = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent()
        .appendingPathComponent("Fixtures/transcripts/claude-background-agents.jsonl")

    private let lines: [JSONValue]
    private var spawned: [JSONValue] { Array(lines.prefix(6)) }

    init() throws {
        let text = try String(contentsOf: Self.fixture, encoding: .utf8)
        lines = try text.split(separator: "\n").map { try JSONValue.parse(Data($0.utf8)) }
    }

    private func translator() -> ClaudeTranslator {
        ClaudeTranslator(folder: URL(fileURLWithPath: "/tmp"), sessionId: "s")
    }

    private func notification(_ index: Int) -> String {
        ClaudeHistory.notificationText(lines[index]) ?? ""
    }

    @Test func bothCallsAreAgentsAndNeitherHasEnded() {
        let translator = translator()
        let events = translator.replay(spawned)
        let agents = events.compactMap { if case .agentSpawned(let info) = $0 { info } else { nil } }
        #expect(agents.map(\.id) == ["toolu_bgA", "toolu_bgB"])
        #expect(agents.allSatisfy { $0.background })
        let open = translator.unfinishedAgents().sorted { $0.id < $1.id }
        #expect(open.map(\.id) == ["toolu_bgA", "toolu_bgB"])
        #expect(open.allSatisfy { $0.background })
    }

    @Test func oneStillRunningIsFollowedToItsEnd() {
        let translator = translator()
        let script = Script()
        script.on(.replayed(translator.replay(spawned)))
        _ = script.sections
        #expect(script.store.agentSummary.stopped == 2)

        script.on(.agentResumed(id: "toolu_bgA"))
        _ = script.sections
        #expect(script.store.agentSummary.running.map(\.id) == ["toolu_bgA"])
        #expect(script.store.agentSummary.stopped == 1)

        translator.taskNotification(text: notification(6))
        translator.take().events.forEach(script.store.apply)
        _ = script.sections
        let agent = script.store.agent("toolu_bgA")
        #expect(agent?.status == .finished)
        #expect(agent?.result == "Uploads fail on a stale index.")
        #expect(agent?.tokens == 41200)
        #expect(script.store.agentSummary.running.isEmpty)
    }

    @Test func theirNotificationsEndThemOnReadBack() {
        let translator = translator()
        let script = Script()
        script.on(.replayed(translator.replay(lines)))
        _ = script.sections
        #expect(script.store.agent("toolu_bgA")?.status == .finished)
        #expect(script.store.agent("toolu_bgB")?.status == .failed)
        #expect(translator.unfinishedAgents().isEmpty)
        #expect(!script.lines.contains { $0.contains("task-notification") })
    }

    @Test func endedByItsFilesThenByItsNotification() {
        let translator = translator()
        _ = translator.replay(spawned)
        translator.agentEnded("toolu_bgB", .completed, source: .fileFinished)
        translator.agentEnded("toolu_bgB", .completed, source: .fileFinished)
        translator.taskNotification(text: notification(7))
        let ends = translator.take().events.compactMap { event -> String? in
            if case .agentFinished(let id, let status, let result) = event { "\(id) \(status) \(result ?? "-")" } else { nil }
        }
        #expect(ends == ["toolu_bgB completed -", "toolu_bgB failed The publish step timed out."])
    }

    @Test func aBackgroundAgentCarriesTheCue() {
        let script = Script()
        script.on(.replayed(translator().replay(lines)))
        for item in script.items { if case .fold(let fold) = item.row, !fold.open { script.store.toggle(turn: fold.turn) } }
        let cards = script.items.compactMap { item -> Bool? in
            if case .agent(_, _, _, _, let background)? = item.dot { background } else { nil }
        }
        #expect(cards == [true, true])
        #expect(script.store.agentSummary.first.allSatisfy { $0.background })
    }

    @Test func theMapGroupsAgentsByState() {
        let script = Script()
        script.send("Go")
        script.start("t1")
        script.on(
            spawn("done", background: true), spawn("note", under: .sub("done")), spawn("writer"),
            spawn("helper", under: .sub("writer"), background: true), spawn("scout", background: true),
            spawn("reader", under: .sub("scout")), spawn("gone", background: true), spawn("broke", background: true),
            spawn("left", under: .sub("broke")),
            .agentFinished(id: "note", .completed, result: "Noted"), .agentFinished(id: "done", .completed, result: "Done"),
            .agentFinished(id: "writer", .completed, result: "Written"), .agentFinished(id: "broke", .failed, result: nil),
            .agentFinished(id: "gone", .stopped, result: nil))
        _ = script.sections
        let map = script.store.agentTree()
        #expect(names(map.running) == ["helper", "scout", ".reader", "broke", ".left"])
        #expect(map.running.allSatisfy { $0.background })
        #expect(names(map.done) == ["writer", "done", ".note"])
        #expect(map.done.map(\.background) == [false, true, true])
        #expect(names(map.stopped) == ["gone"])
        #expect(AgentMapRows.label(.done, map.done) == "Done 3 · 1 foreground · 2 background")
        #expect(AgentMapRows.label(.stopped, map.stopped) == "Stopped 1 · 1 background")
        #expect(AgentMapRows.split(map.done.filter { !$0.background }) == "1 foreground")
        #expect(AgentMapRows.split([]) == "")
        #expect(script.store.agentSummary.count == 8)
        #expect(script.store.agentSummary.stopped == 1)

        script.on(.agentResumed(id: "done"))
        _ = script.sections
        let resumed = script.store.agentTree()
        #expect(names(resumed.running) == ["done", "helper", "scout", ".reader", "broke", ".left"])
        #expect(names(resumed.done) == ["writer", "note"])
        #expect(AgentMapRows.label(.done, resumed.done) == "Done 2 · 1 foreground · 1 background")
    }

    private func spawn(_ id: String, under parent: AgentID = .main, background: Bool = false) -> ChatEvent {
        .agentSpawned(AgentInfo(
            id: id, parent: parent, toolId: nil, name: id, type: nil, model: nil, prompt: nil, background: background))
    }

    private func names(_ nodes: [TranscriptStore.AgentNode]) -> [String] {
        nodes.map { String(repeating: ".", count: $0.depth) + $0.id }
    }

    @Test func oneEndedByItsFilesKeepsItsTime() {
        let translator = translator()
        let script = Script()
        script.on(.replayed(translator.replay(spawned)))
        translator.agentEnded("toolu_bgA", .completed, duration: .seconds(4175), source: .fileFinished)
        translator.agentEnded("toolu_bgB", .completed, source: .fileFinished)
        translator.take().events.forEach(script.store.apply)
        _ = script.sections
        #expect(script.store.agent("toolu_bgA")?.duration == 4175)
        #expect(script.store.agent("toolu_bgA")?.tokens == nil)
        #expect(names(script.store.agentTree().done) == ["toolu_bgB", "toolu_bgA"])
    }

    @Test func oneEndedByItsFilesHasApproximateTokens() {
        let translator = translator()
        let script = Script()
        script.on(.replayed(translator.replay(spawned)))
        translator.agentEnded("toolu_bgA", .completed, duration: .seconds(7660), tokens: 239_412, source: .fileFinished)
        translator.take().events.forEach(script.store.apply)
        _ = script.sections
        let agent = script.store.agent("toolu_bgA")
        #expect(agent?.tokens == 239_412)
        #expect(agent?.approximate == true)
        #expect(agent.flatMap(AgentMeter.tokens(of:)) == "~239k")
        script.on(.agentProgress(id: "toolu_bgA", AgentProgress(tokens: 241_000)))
        #expect(script.store.agent("toolu_bgA")?.approximate == false)
        #expect(script.store.agent("toolu_bgA").flatMap(AgentMeter.tokens(of:)) == "241k")
    }

    private func activity(_ kind: String, _ id: String, thread: String = "child") -> CodexItem {
        CodexItem(.object([
            "id": .string(id), "type": .string("subAgentActivity"), "kind": .string(kind),
            "agentThreadId": .string(thread), "agentPath": .string("/root/\(thread)"),
        ]))
    }

    private func turnParams(_ id: String, _ status: String = "completed") -> JSONValue {
        .object(["turn": .object(["id": .string(id), "status": .string(status)])])
    }

    private func turnCompleted(_ id: String, _ status: String = "completed") -> CodexEvent {
        CodexEvent(notification: "turn/completed", params: turnParams(id, status))
    }

    @Test func aCodexChildThatFinishedInItsTurnIsDoneInTheForeground() {
        let translator = CodexTranslator(folder: URL(fileURLWithPath: "/tmp"))
        let script = Script()
        script.send("Go")
        translator.translate(CodexEvent(notification: "turn/started", params: .object(["turn": .object(["id": .string("t1")])])))
        translator.translate(.itemCompleted(activity("started", "call_1")))
        var info = CodexAgentThread(nickname: "Scout")
        info.tokens = 900
        info.duration = .seconds(75)
        translator.agentThreads["child"] = info
        translator.translate(.itemCompleted(activity("completed", "subagent-completed-1")))
        translator.translate(turnCompleted("t1"))
        let events = translator.take().events
        #expect(!events.contains { if case .agentBackgrounded = $0 { true } else { false } })
        events.forEach(script.store.apply)
        _ = script.sections
        let map = script.store.agentTree()
        #expect(map.running.isEmpty && map.stopped.isEmpty)
        #expect(names(map.done) == ["child"])
        #expect(AgentMapRows.label(.done, map.done) == "Done 1 · 1 foreground")
        #expect(script.store.agent("child")?.background == false)
        #expect(script.store.agent("child")?.tokens == 900)
    }

    @Test func aCodexChildNamingItsParentAddsNoAgent() {
        let translator = CodexTranslator(folder: URL(fileURLWithPath: "/tmp"))
        translator.translate(.threadStarted(threadId: "main", model: nil, raw: .null))
        translator.translate(CodexEvent(notification: "turn/started", params: .object(["turn": .object(["id": .string("t1")])])))
        translator.translate(.itemCompleted(activity("started", "call_1")))
        translator.translate(.itemCompleted(activity("started", "call_2", thread: "main")), agent: .sub("child"))
        translator.translate(.itemCompleted(activity("started", "call_3", thread: "child")), agent: .sub("child"))
        let spawned = translator.take().events.compactMap { if case .agentSpawned(let info) = $0 { info.id } else { nil } }
        #expect(spawned == ["child"])
        #expect(translator.unfinishedAgents() == ["child"])
    }

    @Test func aCodexChildRunningAtItsTurnsEndRunsInTheBackground() {
        let translator = CodexTranslator(folder: URL(fileURLWithPath: "/tmp"))
        let script = Script()
        func on(_ event: CodexEvent) {
            translator.translate(event)
            translator.take().events.forEach(script.store.apply)
        }
        script.send("Go")
        on(CodexEvent(notification: "turn/started", params: .object(["turn": .object(["id": .string("t1")])])))
        on(.itemCompleted(activity("started", "call_1")))
        on(.itemCompleted(activity("started", "call_2", thread: "quick")))
        on(.itemCompleted(activity("completed", "subagent-completed-2", thread: "quick")))
        on(turnCompleted("t1"))
        _ = script.sections
        var map = script.store.agentTree()
        #expect(names(map.done) == ["quick"])
        #expect(names(map.running) == ["child"])
        #expect(map.running.map(\.background) == [true])
        #expect(script.store.agent("child")?.background == true)
        #expect(script.store.agent("child")?.status == .running)

        let said: JSONValue = .object([
            "item": .object(["id": .string("m1"), "type": .string("agentMessage"), "text": .string("Found it.")]),
        ])
        on(.subThread(threadId: "child", method: "item/completed", params: said))
        on(.subThread(threadId: "child", method: "turn/completed", params: turnParams("c1")))
        _ = script.sections
        map = script.store.agentTree()
        #expect(map.running.isEmpty)
        #expect(names(map.done) == ["quick", "child"])
        #expect(AgentMapRows.label(.done, map.done) == "Done 2 · 1 foreground · 1 background")
        #expect(script.store.agent("child")?.status == .finished)
        #expect(script.store.agent("child")?.result == "Found it.")
    }

    @Test func aFailedCodexChildSaysWhyAndAResumedOneForgetsItsOldAnswer() {
        let translator = CodexTranslator(folder: URL(fileURLWithPath: "/tmp"))
        let script = Script()
        func on(_ event: CodexEvent) {
            translator.translate(event)
            translator.take().events.forEach(script.store.apply)
        }
        func failed(_ thread: String, _ message: String) {
            let params: JSONValue = .object([
                "turn": .object(["id": .string("c-\(thread)"), "status": .string("failed"), "error": .object(["message": .string(message)])]),
            ])
            on(.subThread(threadId: thread, method: "turn/completed", params: params))
        }
        func said(_ thread: String, _ text: String) {
            let item: JSONValue = .object(["item": .object(["id": .string("m-\(text)"), "type": .string("agentMessage"), "text": .string(text)])])
            on(.subThread(threadId: thread, method: "item/completed", params: item))
        }
        script.send("Go")
        on(CodexEvent(notification: "turn/started", params: .object(["turn": .object(["id": .string("t1")])])))
        on(.itemCompleted(activity("started", "call_1", thread: "bg")))
        on(.itemCompleted(activity("started", "call_2", thread: "fg")))
        on(.itemCompleted(activity("started", "call_3", thread: "again")))
        said("again", "Found it.")
        on(.itemCompleted(activity("completed", "done_3", thread: "again")))
        on(.itemCompleted(activity("errored", "err_2", thread: "fg")))
        #expect(script.store.agent("fg")?.status == .failed)
        failed("fg", #"stream error: {"error":{"message":"Rate limit reached"}}"#)
        on(turnCompleted("t1"))
        said("bg", "Halfway through.")
        failed("bg", #"{"detail":"Server busy"}"#)
        #expect(script.store.agent("fg")?.result == "Rate limit reached")
        #expect(script.store.agent("bg")?.status == .failed)
        #expect(script.store.agent("bg")?.result == "Server busy")
        #expect(script.store.agent("again")?.result == "Found it.")

        on(CodexEvent(notification: "turn/started", params: .object(["turn": .object(["id": .string("t2")])])))
        let resume = CodexItem(.object([
            "id": .string("r1"), "type": .string("collabAgentToolCall"), "tool": .string("resumeAgent"),
            "receiverThreadIds": .array([.string("again")]), "agentsStates": .object([:]),
        ]))
        on(.itemStarted(resume))
        #expect(script.store.agent("again")?.status == .running && script.store.agent("again")?.result == nil)
        on(.itemCompleted(activity("errored", "err_r", thread: "again")))
        #expect(script.store.agent("again")?.status == .failed)
        #expect(script.store.agent("again")?.result == nil)
    }

    @Test func aCodexReadBackMarksTheSameChildrenBackground() {
        func turn(_ id: String, _ status: String, _ items: [CodexItem]) -> JSONValue {
            .object(["id": .string(id), "status": .string(status), "items": .array(items.map(\.raw))])
        }
        let translator = CodexTranslator(folder: URL(fileURLWithPath: "/tmp"))
        let events = translator.replay([
            turn("t1", "completed", [
                activity("started", "call_1", thread: "quick"), activity("started", "call_2", thread: "long"),
                activity("completed", "subagent-completed-1", thread: "quick"),
            ]),
            turn("t2", "completed", [activity("completed", "subagent-completed-2", thread: "long")]),
            turn("t3", "interrupted", [activity("started", "call_3", thread: "cut")]),
            turn("t4", "inProgress", [activity("started", "call_4", thread: "live")]),
        ])
        let backgrounded = events.compactMap { if case .agentBackgrounded(let id) = $0 { id } else { nil } }
        #expect(backgrounded == ["long"])
        let script = Script()
        script.on(.replayed(events))
        _ = script.sections
        let map = script.store.agentTree()
        #expect(map.done.filter(\.background).map(\.id) == ["long"])
        #expect(map.done.map(\.id).contains("quick"))
    }

    @Test func aCodexChildIsReadFromItsRollout() throws {
        let translator = CodexTranslator(folder: URL(fileURLWithPath: "/tmp"))
        let item = CodexItem(.object([
            "id": .string("call_1"), "type": .string("subAgentActivity"), "kind": .string("started"),
            "agentThreadId": .string("child"), "agentPath": .string("/root/scout"),
        ]))
        translator.translate(.itemStarted(item))
        translator.translate(.itemCompleted(item))
        _ = translator.take()
        #expect(translator.unfinishedAgents() == ["child"])

        let rollout = FileManager.default.temporaryDirectory.appendingPathComponent("kore-rollout-\(UUID().uuidString).jsonl")
        defer { try? FileManager.default.removeItem(at: rollout) }
        func write(_ events: [String]) throws {
            let lines = events.map { #"{"timestamp":"2026-10-23T06:30:00Z","type":"event_msg","payload":"# + $0 + "}" }
            try (lines.joined(separator: "\n") + "\n").write(to: rollout, atomically: true, encoding: .utf8)
        }
        let started = #"{"type":"task_started","turn_id":"t1"}"#
        try write([started, #"{"type":"token_count","info":{"total_token_usage":{"total_tokens":900}}}"#])
        var info = CodexAgentThread(nickname: "Scout")
        info.readOutcome(rollout: rollout.path)
        #expect(info.outcome() == .running)
        #expect(info.outcome(at: Date().addingTimeInterval(AgentOutcome.quietLimit + 60)) == .stopped)

        try write([started, #"{"type":"task_complete","turn_id":"t1","last_agent_message":"Found it."}"#])
        info = CodexAgentThread(nickname: "Scout")
        info.readOutcome(rollout: rollout.path)
        #expect(info.outcome() == .finished)
        translator.agentEnded("child", .completed, info, source: .fileFinished)
        let ends = translator.take().events.compactMap { event -> String? in
            if case .agentFinished(let id, let status, let result) = event { "\(id) \(status) \(result ?? "-")" } else { nil }
        }
        #expect(ends == ["child completed Found it."])
        #expect(translator.unfinishedAgents().isEmpty)

        try write([started, #"{"type":"turn_aborted","turn_id":"t1"}"#])
        info.readOutcome(rollout: rollout.path)
        #expect(info.outcome() == .stopped)
    }
}
