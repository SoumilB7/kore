import Foundation
@testable import src
import Testing

@testable import KoreCore
@testable import KoreUI

extension HostOverrideTests {
@MainActor
@Suite("Mode picks during a Full access start", .serialized)
struct ModePickRaceTests {
    @MainActor final class Backend: ChatBackend {
        let events: AsyncStream<ChatEvent>
        let sink: AsyncStream<ChatEvent>.Continuation
        var sessionId: String? { "s" }
        var asked: [String] = []
        var held: [CheckedContinuation<Void, Error>] = []
        var mode: String
        var refuse: Set<String> = []

        init(_ mode: String) {
            self.mode = mode
            (events, sink) = AsyncStream.makeStream()
        }

        func setMode(_ id: String) async throws {
            asked.append(id)
            try await withCheckedThrowingContinuation { held.append($0) }
            if refuse.contains(id) { throw ClaudeBackend.FullAccessRefused(description: ClaudeBackend.fullAccessAsRoot) }
            mode = id
            sink.yield(.modeChanged(ModeChange(mode: id, previous: nil, source: .user, at: .now)))
        }

        func letGo() {
            guard !held.isEmpty else { return }
            held.removeFirst().resume()
        }

        func start() async throws {}
        func send(_ text: String, files: [Attachments.File], queued: String?, id: String?) async throws -> Bool { true }
        func interrupt() async {}
        func respond(to approvalID: String, _ decision: Decision) async {}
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

    func until(_ check: () -> Bool) async -> Bool {
        let bound = ContinuousClock.now + .seconds(10)
        while !check(), ContinuousClock.now < bound { await Task.yield() }
        return check()
    }

    func rig(_ provider: ProviderDescriptor) async -> (Chat, Backend, ModeMemory) {
        let defaults = UserDefaults(suiteName: "kore-mode-race-\(provider.id)")!
        defaults.removePersistentDomain(forName: "kore-mode-race-\(provider.id)")
        let memory = ModeMemory(defaults: defaults)
        let backend = Backend(provider.modes[0].id)
        StorylineSeams.backend = { _, _ in backend }
        let chat = Chat(provider: provider, folder: URL(fileURLWithPath: "/tmp/kore-mode-race"), modeMemory: memory)
        await chat.start()
        StorylineSeams.backend = nil
        return (chat, backend, memory)
    }

    static let cases: [(ProviderDescriptor, String, String)] = [(.claude, ClaudeModes.fullAccess, "auto"), (.codex, CodexModes.fullAccess, "approveForMe")]

    @Test(arguments: [0, 1])
    func aLowerPickDuringTheStartWaitsThenWins(_ index: Int) async throws {
        let (provider, full, auto) = Self.cases[index]
        let (chat, backend, memory) = await rig(provider)
        defer { chat.close() }
        chat.setMode(full)
        #expect(await until { backend.asked == [full] })
        chat.setMode(provider.modes[0].id)
        chat.setMode(auto)
        #expect(chat.controls.mode == auto)
        for _ in 0..<50 { await Task.yield() }
        #expect(backend.asked == [full], "nothing more reaches the CLI until that one is done")
        backend.letGo()
        #expect(await until { backend.asked == [full, auto] })
        backend.letGo()
        await chat.modeSettled()
        #expect(backend.mode == auto && chat.controls.mode == auto)
        #expect(memory.mode(for: provider) == auto)
    }

    @Test(arguments: [0, 1])
    func aRefusedFullAccessLeavesTheLaterPickStanding(_ index: Int) async throws {
        let (provider, full, auto) = Self.cases[index]
        let (chat, backend, memory) = await rig(provider)
        defer { chat.close() }
        backend.refuse = [full]
        chat.setMode(full)
        #expect(await until { backend.asked == [full] })
        chat.setMode(auto)
        backend.letGo()
        #expect(await until { backend.asked == [full, auto] })
        #expect(chat.controls.mode == auto)
        backend.letGo()
        await chat.modeSettled()
        #expect(backend.mode == auto && chat.controls.mode == auto && memory.mode(for: provider) == auto)
    }

    @Test func aRefusedLatestPickGoesBackToTheModeInEffect() async throws {
        let (chat, backend, memory) = await rig(.claude)
        defer { chat.close() }
        chat.setMode("acceptEdits")
        #expect(await until { backend.asked == ["acceptEdits"] })
        backend.letGo()
        await chat.modeSettled()
        backend.refuse = [ClaudeModes.fullAccess]
        chat.setMode(ClaudeModes.fullAccess)
        #expect(await until { backend.asked.count == 2 })
        backend.letGo()
        await chat.modeSettled()
        #expect(chat.controls.mode == "acceptEdits" && memory.mode(for: .claude) == "acceptEdits")
    }
}
}
