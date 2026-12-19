import Foundation
@testable import src
import Testing
import KoreCore

@testable import KoreUI

@MainActor
@Suite("Codex translator")
struct CodexTranslatorTests {
    @Test func aCommandTurn() throws {
        let events = try Drive.codex("codex-tool")
        #expect(
            shape(events) == [
                "session", "user", "mode askForApproval", "plan false", "turnStarted user", "text answer", "tool Run",
                "toolFinished", "final", "text answer", "turnFinished completed",
            ])
    }

    @Test func aSteeredMessage() throws {
        let events = try Drive.codex("codex-steer")
        let delivered = events.compactMap { if case .queuedMessage(let id, .inTurn(let after)) = $0 { (id, after) } else { nil } }
        let command = events.lazy.compactMap { if case .toolStarted(let call, _) = $0 { call.id } else { nil } }.first
        #expect(delivered.count == 1)
        #expect(delivered.first?.0 == "steer-1")
        #expect(delivered.first?.1 == command)
        let shape = shape(events)
        #expect(shape.filter { $0.hasPrefix("turnStarted") }.count == 1)
        #expect(shape.last == "turnFinished completed")
    }

    // After turn/interrupt, Codex unified exec keeps the command running and completes its item later.
    @Test func aStoppedTurn() throws {
        let shape = shape(try Drive.codex("codex-stop"))
        let stopped = try #require(shape.firstIndex(of: "turnFinished interrupted"))
        #expect(!shape.contains("final"))
        #expect(shape[stopped...].contains("toolFinished"))
    }

    // Codex reports a failure both as an error notification and on the failed turn; show it once.
    @Test func aFailedCompactionIsOneParsedLine() throws {
        let events = try Drive.codex("codex-compact-failed")
        let failures = events.compactMap { if case .compactionFailed(let reason) = $0 { reason } else { nil } }
        #expect(failures == ["The 'gpt-6.1-sol' model is not supported when using Codex with a ChatGPT account."])
        #expect(shape(events).suffix(3) == ["compactionStarted false", "compactionFailed", "turnFinished completed"])
    }

    @Test func aCompactionOnTheFallbackModel() throws {
        let events = try Drive.codex("codex-compact-fallback")
        #expect(shape(events).suffix(3) == ["compactionStarted false", "compacted", "turnFinished completed"])
        let used = events.compactMap { if case .contextUsage(let usage) = $0 { usage.used } else { nil } }
        #expect(used.last == 5482)
    }
    // turn/interrupt during a Codex compaction ends the turn "interrupted" with the item never completed.
    @Test(arguments: [true, false])
    func anInterruptedCompaction(requested: Bool) {
        let translator = CodexTranslator(folder: URL(fileURLWithPath: "/tmp/compact-stop"))
        translator.compactRequested = requested
        for (method, params) in [
            ("turn/started", ["turn": ["id": "t1", "status": "inProgress"]]),
            ("item/started", ["item": ["type": "contextCompaction", "id": "c1"]]),
            ("turn/completed", ["turn": ["id": "t1", "status": "interrupted"]]),
        ] as [(String, KoreCore.JSONValue)] {
            translator.translate(CodexEvent(notification: method, params: params))
        }
        let ending = shape(translator.take().events).suffix(3)
        #expect(ending == ["compactionStarted \(!requested)", "compactionFailed", requested ? "turnFinished completed" : "turnFinished interrupted"])
    }

    @Test(arguments: ["failed", "interrupted"])
    func aUserTurnEndingMidCompactionKeepsItsOutcome(status: String) {
        let translator = CodexTranslator(folder: URL(fileURLWithPath: "/tmp/compact-user"))
        for (method, params) in [
            ("turn/started", ["turn": ["id": "t1", "status": "inProgress"]]),
            ("item/started", ["item": ["type": "userMessage", "id": "u1", "content": []]]),
            ("item/started", ["item": ["type": "contextCompaction", "id": "c1"]]),
            ("turn/completed", ["turn": ["id": "t1", "status": .string(status), "error": ["message": "stream disconnected before completion"]]]),
        ] as [(String, KoreCore.JSONValue)] {
            translator.translate(CodexEvent(notification: method, params: params))
        }
        let ending = shape(translator.take().events).suffix(2)
        #expect(ending.first == "compactionFailed")
        #expect(ending.last?.hasPrefix(status == "failed" ? "turnFinished failed" : "turnFinished interrupted") == true, "\(ending)")
    }

    @Test func aRefusedCompactRequestLeavesTheNextOneAutomatic() {
        let translator = CodexTranslator(folder: URL(fileURLWithPath: "/tmp/compact-refused"))
        translator.compactRequested = true
        translator.compactRefused()
        translator.translate(CodexEvent(notification: "turn/started", params: ["turn": ["id": "t1", "status": "inProgress"]]))
        translator.translate(CodexEvent(notification: "item/started", params: ["item": ["type": "contextCompaction", "id": "c1"]]))
        #expect(shape(translator.take().events).last == "compactionStarted true")
    }

    @Test(arguments: [true, false])
    func completedUserMessageClearsQueuedOnce(usingClientId: Bool) {
        let translator = CodexTranslator(folder: URL(fileURLWithPath: "/tmp/steer-receipt"))
        translator.translate(.turnStarted(turnId: "turn"))
        _ = translator.take()
        translator.pendingSteer.insert("queued")
        let item: KoreCore.JSONValue = usingClientId
            ? ["type": "userMessage", "id": "server-id", "clientId": "queued", "content": []]
            : ["type": "userMessage", "id": "queued", "clientId": nil, "content": []]
        translator.translate(.itemCompleted(KoreCore.CodexItem(item)))
        translator.translate(.itemCompleted(KoreCore.CodexItem(item)))
        let deliveries = translator.take().events.filter { if case .queuedMessage("queued", .inTurn) = $0 { true } else { false } }
        #expect(deliveries.count == 1 && translator.pendingSteer.isEmpty)
    }

    @Test func unrelatedAndChildMessagesDoNotAcknowledgeQueuedInput() {
        let translator = CodexTranslator(folder: URL(fileURLWithPath: "/tmp/steer-receipt"))
        translator.translate(.turnStarted(turnId: "turn"))
        _ = translator.take()
        translator.pendingSteer.insert("queued")
        translator.translate(.itemCompleted(KoreCore.CodexItem(["type": "userMessage", "id": "other", "content": []])))
        translator.translate(.itemCompleted(KoreCore.CodexItem(["type": "userMessage", "id": "queued", "content": []])), agent: .sub("child"))
        #expect(translator.pendingSteer == ["queued"])
        #expect(!translator.take().events.contains { if case .queuedMessage = $0 { true } else { false } })
    }

}
