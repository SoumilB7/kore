import Foundation
import Testing

@testable import KoreStorylines

/// A wait resumes its step once, whatever happens inside its check: a check that pokes the waits
/// (an event it sent) or turns the run loop (a nested pass) starts no pass of its own, so the
/// wait isn't ended again by the pass it came from (a double resume crashed the host, 2026-12-09).
@Suite("storyline waits")
@MainActor
struct WaitsTests {
    @Test func aCheckThatReentersEndsItsWaitOnce() async throws {
        let waits = Waits()
        var calls = 0
        let wait = Task { @MainActor in
            try await waits.until("re-entered", timeout: .seconds(30)) { () -> Int? in
                calls += 1
                // Inline, before the wait is listed: not yet.
                guard calls > 1 else { return nil }
                // A pass inside this pass, as a poke from an event or a nested run loop makes.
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
