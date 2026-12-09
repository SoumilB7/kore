import Foundation
import QuartzCore
import Testing

@testable import KoreUI

@inline(never) func stallStacksHoldTheMainThread(_ seconds: Double) -> Int {
    let end = CACurrentMediaTime() + seconds
    var spins = 0
    while CACurrentMediaTime() < end { spins &+= 1 }
    return spins
}

@MainActor
@Suite("Stall stacks", .serialized)
struct StallStacksTests {
    @Test func aHeldMainThreadIsNamedInItsStack() {
        let stacks = StallStacks(after: 2.0, period: 0.25)
        stacks.start()
        defer { stacks.stop() }
        stacks.step(CACurrentMediaTime())
        _ = stallStacksHoldTheMainThread(2.5)
        stacks.idle()
        let frames = stacks.take() ?? []
        #expect(frames.contains { $0.contains("stallStacksHoldTheMainThread") }, "\(frames)")
        #expect(stacks.samples == 1)
        #expect(stacks.take() == nil)
    }

    @Test func theWholeStackIsKeptSystemFramesToo() {
        let stacks = StallStacks(after: 0.3, period: 0.1)
        stacks.start()
        defer { stacks.stop() }
        stacks.step(CACurrentMediaTime())
        _ = stallStacksHoldTheMainThread(0.6)
        stacks.idle()
        let frames = stacks.take() ?? []
        #expect(frames.prefix(3).contains { $0.contains("stallStacksHoldTheMainThread") }, "\(frames)")
        #expect(frames.count >= 4 && frames.count <= StallStacks.kept, "\(frames)")
        #expect(frames.first?.contains("stallStacksHoldTheMainThread") == false, "\(frames)")
        #expect(frames.contains { $0.contains(".dylib+") || $0.contains(" dyld+") }, "\(frames)")
    }

    @Test func aShortStallJustAfterComingForwardIsTaken() {
        let stacks = StallStacks(after: 0.3, period: 30, quickPeriod: 0.05)
        stacks.start()
        defer { stacks.stop() }
        stacks.step(CACurrentMediaTime())
        _ = stallStacksHoldTheMainThread(0.6)
        stacks.idle()
        #expect(stacks.take() == nil)
        stacks.quicken(for: 3)
        stacks.step(CACurrentMediaTime())
        _ = stallStacksHoldTheMainThread(0.6)
        stacks.idle()
        #expect((stacks.take() ?? []).contains { $0.contains("stallStacksHoldTheMainThread") })
    }

    @Test func comingForwardWakesASleepingTimerThenItSlowsAgain() async throws {
        let stacks = StallStacks(after: 0.3, period: 0.2, quickPeriod: 0.02)
        stacks.start()
        defer { stacks.stop() }
        try await Task.sleep(for: .milliseconds(600))
        #expect(stacks.sleeps >= 1)
        let slept = stacks.sleeps
        stacks.quicken(for: 0.3)
        #expect(stacks.isQuick)
        try await Task.sleep(for: .milliseconds(150))
        #expect(stacks.sleeps == slept + 1)
        stacks.step(CACurrentMediaTime())
        _ = stallStacksHoldTheMainThread(0.8)
        stacks.idle()
        #expect((stacks.take() ?? []).contains { $0.contains("stallStacksHoldTheMainThread") })
        #expect(!stacks.isQuick)
    }

    @Test func nothingIsTakenWhileNothingHoldsTheMainThread() {
        let stacks = StallStacks(after: 2.0, period: 0.25)
        stacks.start()
        defer { stacks.stop() }
        for _ in 0..<20 {
            stacks.step(CACurrentMediaTime())
            _ = stallStacksHoldTheMainThread(0.05)
            stacks.idle()
        }
        _ = stallStacksHoldTheMainThread(0.0)
        #expect(stacks.take() == nil)
        #expect(stacks.samples == 0)
    }

    @Test func atMostAFewStacksAMinute() {
        let stacks = StallStacks(after: 0.3, period: 0.1, perMinute: 2)
        stacks.start()
        defer { stacks.stop() }
        for _ in 0..<3 {
            stacks.step(CACurrentMediaTime())
            _ = stallStacksHoldTheMainThread(0.6)
            stacks.idle()
            _ = stacks.take()
        }
        #expect(stacks.samples == 2)
    }

    @Test func anIdleRunLoopPutsTheTimerToSleepAndAStepWakesIt() async throws {
        let stacks = StallStacks(after: 0.3, period: 0.05)
        stacks.start()
        defer { stacks.stop() }
        stacks.step(CACurrentMediaTime())
        stacks.idle()
        try await Task.sleep(for: .milliseconds(400))
        #expect(stacks.sleeps >= 1)
        let slept = stacks.sleeps
        try await Task.sleep(for: .milliseconds(300))
        #expect(stacks.sleeps == slept)
        stacks.step(CACurrentMediaTime())
        _ = stallStacksHoldTheMainThread(0.6)
        stacks.idle()
        let frames = stacks.take() ?? []
        #expect(frames.contains { $0.contains("stallStacksHoldTheMainThread") }, "\(frames)")
    }

    @Test func aBusyRunLoopKeepsTheTimerAwake() {
        let stacks = StallStacks(after: 2.0, period: 0.05)
        stacks.start()
        defer { stacks.stop() }
        for _ in 0..<20 {
            stacks.step(CACurrentMediaTime())
            _ = stallStacksHoldTheMainThread(0.02)
            stacks.idle()
            _ = stallStacksHoldTheMainThread(0.005)
        }
        #expect(stacks.sleeps <= 1)
    }

    @Test func stopWhileAsleepIsSafe() async throws {
        let stacks = StallStacks(after: 2.0, period: 0.05)
        stacks.start()
        try await Task.sleep(for: .milliseconds(300))
        #expect(stacks.sleeps >= 1)
        stacks.stop()
        stacks.start()
        stacks.stop()
    }
}
