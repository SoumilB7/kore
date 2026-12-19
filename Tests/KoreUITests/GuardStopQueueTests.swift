import Foundation
import KoreCore
@testable import src
import Testing

@testable import KoreUI

extension HostOverrideTests.ArsenalMessagesTests {
    @Test(arguments: clis)
    func aSendHeldWhenTheGuardStopsTheTurnGoesOnceThatTurnEnds(cli: String) async throws {
        let rig = Rig()
        defer { rig.finish() }
        let backend = Backend(session: "g-\(cli)")
        let a = try await chat(cli, backend)
        backend.sink.yield(.sessionIdentified("g-\(cli)"))
        a.draft = "install it"
        a.send()
        #expect(await until { backend.sent == ["install it"] })
        backend.sink.yield(.turnStarted("t1", origin: .user, at: .now))
        #expect(await until { a.transcriptView.log.turnIsOpen })
        a.queueSend("next step", sender: Self.lead, reportTo: Self.lead.key)
        #expect(a.heldCount == 1)
        a.stopForResources(line: "Kore stopped `node pnpm` (it used 9 GB)", modelNote: "Kore stopped `node pnpm`.")
        #expect(!a.heldPaused, "the guard's stop is not the owner's")
        backend.sink.yield(.turnFinished("t1", .interrupted, duration: nil))
        #expect(await until { backend.sent.count == 2 })
        #expect(backend.sent.last?.contains("next step") == true && a.heldCount == 0)
        #expect(a.arsenalRecordKept.sender(for: backend.ids.last.flatMap { $0 } ?? "") == Self.lead)
    }

    @Test(arguments: clis)
    func aHeldSendTheGuardCutsMidSendGoesAgainOnceTheCLIIsIdle(cli: String) async throws {
        let rig = Rig()
        defer { rig.finish() }
        let backend = GatedBackend()
        StorylineSeams.backend = { _, _ in backend }
        let a = Chat(provider: try provider(cli), folder: Self.folder)
        a.takesReports = nil
        await a.start()
        backend.gated = true
        a.queueSend("next step", sender: Self.lead, reportTo: Self.lead.key)
        #expect(await until { backend.waiting != nil })
        a.stopForResources(line: "Kore stopped `node pnpm` (it used 9 GB)", modelNote: "Kore stopped `node pnpm`.")
        backend.open()
        #expect(await until { backend.sent.count == 1 })
        #expect(backend.sent.first?.contains("next step") == true && a.heldCount == 0 && !a.heldPaused)
    }

    @Test(arguments: clis)
    func theOwnersStopHoldsTheQueueUntilATurnTheCLIStartedUnseenEnds(cli: String) async throws {
        let rig = Rig()
        defer { rig.finish() }
        let backend = Backend(session: "o-\(cli)")
        let a = try await chat(cli, backend)
        backend.sink.yield(.sessionIdentified("o-\(cli)"))
        a.draft = "install it"
        a.send()
        #expect(await until { backend.sent == ["install it"] })
        backend.sink.yield(.turnStarted("t1", origin: .user, at: .now))
        #expect(await until { a.transcriptView.log.turnIsOpen })
        a.queueSend("next step", sender: Self.lead, reportTo: Self.lead.key)
        a.stop()
        backend.sink.yield(.turnFinished("t1", .interrupted, duration: nil))
        await settle()
        #expect(a.heldPaused && a.heldCount == 1 && backend.sent == ["install it"])
        backend.sink.yield(.turnFinished(nil, .completed, duration: nil))
        #expect(await until { backend.sent.count == 2 })
        #expect(backend.sent.last?.contains("next step") == true && a.heldCount == 0)
    }

    @Test(arguments: clis)
    func theStopFallbackLeavesASendThatWentOutAfterTheStop(cli: String) async throws {
        let rig = Rig()
        defer { rig.finish() }
        let waits = Waits()
        let kept = Chat.stopWait
        Chat.stopWait = { _ in await withCheckedContinuation { waits.due.append($0) } }
        defer { Chat.stopWait = kept }
        let backend = GatedBackend()
        StorylineSeams.backend = { _, _ in backend }
        let a = Chat(provider: try provider(cli), folder: Self.folder)
        a.takesReports = nil
        await a.start()
        backend.gated = true
        a.queueSend("next step", sender: Self.lead, reportTo: Self.lead.key)
        #expect(await until { backend.waiting != nil })
        a.stopForResources(line: "Kore stopped `node pnpm` (it used 9 GB)", modelNote: "Kore stopped `node pnpm`.")
        #expect(await until { waits.due.count == 1 })
        backend.open()
        #expect(await until { backend.sent.count == 1 })
        #expect(a.status.isRunning)
        waits.fire()
        await settle()
        #expect(a.status.isRunning, "the stop's fallback restart spares the send that went out after it")
        #expect(backend.sent.count == 1 && a.heldCount == 0)
    }

    @Test(arguments: clis)
    func anOwnersStopBeforeTheTurnStartsStillHoldsTheQueueWhenThatTurnStartsLate(cli: String) async throws {
        let rig = Rig()
        defer { rig.finish() }
        let backend = Backend(session: "l-\(cli)")
        let a = try await chat(cli, backend)
        backend.sink.yield(.sessionIdentified("l-\(cli)"))
        a.draft = "install it"
        a.send()
        #expect(await until { backend.sent == ["install it"] })
        a.queueSend("next step", sender: Self.lead, reportTo: Self.lead.key)
        a.stop()
        backend.sink.yield(.turnStarted("t1", origin: .user, at: .now))
        #expect(await until { a.transcriptView.log.turnIsOpen })
        #expect(a.heldPaused, "the late start is the turn the owner stopped")
        backend.sink.yield(.turnFinished("t1", .interrupted, duration: nil))
        await settle()
        #expect(a.heldPaused && a.heldCount == 1 && backend.sent == ["install it"])
        a.draft = "go on"
        a.send()
        #expect(await until { backend.sent.count == 2 })
        backend.sink.yield(.turnStarted("t2", origin: .user, at: .now))
        #expect(await until { !a.heldPaused }, "the owner's next turn lifts the pause as before")
        backend.sink.yield(.turnFinished("t2", .completed, duration: nil))
        #expect(await until { backend.sent.count == 3 })
        #expect(backend.sent.last?.contains("next step") == true && a.heldCount == 0)
    }

    @MainActor final class Waits {
        var due: [CheckedContinuation<Void, Never>] = []
        func fire() {
            let now = due
            due = []
            now.forEach { $0.resume() }
        }
    }

    @MainActor final class GatedBackend: ChatBackend {
        let events: AsyncStream<ChatEvent>
        let sink: AsyncStream<ChatEvent>.Continuation
        var sessionId: String? { nil }
        var sent: [String] = []
        var gated = false
        var waiting: CheckedContinuation<Void, Never>?
        init() { (events, sink) = AsyncStream.makeStream() }
        func start() async throws {
            guard gated else { return }
            await withCheckedContinuation { waiting = $0 }
        }
        func open() {
            gated = false
            waiting?.resume()
            waiting = nil
        }
        func send(_ text: String, files: [Attachments.File], queued: String?, id: String?) async throws -> Bool {
            sent.append(text)
            return true
        }
        func interrupt() async {}
        func respond(to approvalID: String, _ decision: Decision) async {}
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
}
