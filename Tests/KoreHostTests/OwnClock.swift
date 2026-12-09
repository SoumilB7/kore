import Testing

struct OwnClock: TestTrait, SuiteTrait, TestScoping {
    var isRecursive: Bool { true }

    func provideScope(for test: Test, testCase: Test.Case?, performing function: @Sendable () async throws -> Void) async throws {
        guard testCase != nil else { return try await function() }
        await ClockTurns.shared.take()
        do {
            try await function()
        } catch {
            await ClockTurns.shared.give()
            throw error
        }
        await ClockTurns.shared.give()
    }
}

actor ClockTurns {
    static let shared = ClockTurns()
    private var held = false
    private var waiting: [CheckedContinuation<Void, Never>] = []

    func take() async {
        guard held else {
            held = true
            return
        }
        await withCheckedContinuation { waiting.append($0) }
    }

    func give() {
        guard !waiting.isEmpty else {
            held = false
            return
        }
        waiting.removeFirst().resume()
    }
}

extension Trait where Self == OwnClock {
    static var ownClock: Self { Self() }
}
