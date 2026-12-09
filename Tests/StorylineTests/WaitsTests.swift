import Foundation
import Testing

@testable import KoreStorylines

@Suite("storyline waits")
@MainActor
struct WaitsTests {
    @Test func aCheckThatReentersEndsItsWaitOnce() async throws {
        let waits = Waits()
        var calls = 0
        let wait = Task { @MainActor in
            try await waits.until("re-entered", timeout: .seconds(30)) { () -> Int? in
                calls += 1
                guard calls > 1 else { return nil }
                if calls == 2 { waits.evaluate() }
                return calls
            }
        }
        while waits.pending == 0, calls < 2 { await Task.yield() }
        if calls < 2 { waits.evaluate() }
        let value = try await wait.value
        #expect(value == 2, "the outer pass ended it, with its own check's value")
        #expect(calls == 2, "the nested pass ran no check")
        #expect(waits.pending == 0)
        waits.evaluate()
        #expect(calls == 2, "an ended wait isn't checked again")
    }

    @Test func aWaitPastItsDeadlineEndsOnceAndIsNotCheckedAgain() async {
        let waits = Waits()
        var calls = 0
        let wait = Task { @MainActor in
            try await waits.until("never", timeout: .zero) { () -> Int? in
                calls += 1
                return nil
            }
        }
        while waits.pending == 0, calls < 2 { await Task.yield() }
        if calls < 2 { waits.evaluate() }
        await #expect(throws: (any Error).self) { try await wait.value }
        let checked = calls
        waits.evaluate()
        #expect(calls == checked && waits.pending == 0)
    }
}
