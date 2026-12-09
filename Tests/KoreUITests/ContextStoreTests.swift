import Foundation
@testable import src
import Testing

@testable import KoreUI

@MainActor
@Suite("Context store")
struct ContextStoreTests {
    private func usage(_ used: Int, _ window: Int?) -> ChatEvent {
        .contextUsage(ContextUsage(used: used, window: window, autoCompacts: true, at: Date()))
    }

    @Test func usageFillsTheWheel() {
        let store = ContextStore()
        #expect(store.fraction == nil)
        store.apply(usage(500, nil))
        #expect(store.fraction == nil)
        store.apply(usage(50_000, 200_000))
        #expect(store.fraction == 0.25)
        store.apply(usage(300_000, 200_000))
        #expect(store.fraction == 1)
    }

    @Test func aHistorysFillKeepsTheWindowAlreadyKnown() {
        let store = ContextStore()
        store.apply(usage(120_000, 200_000))
        store.apply(.replayed([.contextUsage(ContextUsage(used: 30_000, window: nil, autoCompacts: nil, at: Date()))]))
        #expect(store.fraction == 0.15)
        #expect(store.usage?.autoCompacts == true)
        store.apply(usage(40_000, 100_000))
        #expect(store.fraction == 0.4)
    }

    @Test func aCompactionRunsFromStartToEnd() {
        for end: ChatEvent in [.compacted(at: Date()), .compactionFailed("no"), .exited(status: 1)] {
            let store = ContextStore()
            store.apply(.compactionStarted(auto: false))
            #expect(store.compacting)
            store.apply(end)
            #expect(!store.compacting)
        }
    }

    @Test func aReplayLeavesNothingRunning() {
        let store = ContextStore()
        store.apply(.replayed([usage(10, 100), .compactionStarted(auto: true)]))
        #expect(!store.compacting)
        #expect(store.usage?.used == 10)
    }

    @Test func theRecordedCompaction() throws {
        let store = ContextStore()
        var seen = false
        for event in try Drive.claude("claude-compact") {
            store.apply(event)
            if store.compacting { seen = true }
        }
        #expect(seen)
        #expect(!store.compacting)
        #expect(store.fraction != nil)
    }

    @Test func labels() {
        #expect([999, 1_234, 18_400, 1_100_000].map(ContextStore.tokens) == ["999", "1.2k", "18k", "1.1M"])
    }

    @Test func tokenCountsKeepThreeFigures() {
        #expect([6_240, 9_960, 64_000, 402_900, 999_600, 9_960_000, 12_340_000].map(ContextStore.tokens)
            == ["6.2k", "10k", "64k", "403k", "1M", "10M", "12M"])
        #expect([0.004, 0.62, 0].map(ContextStore.percent) == ["<1%", "62%", "0%"])
    }

    @Test func theWheelDrawsARingWithoutUsage() {
        let store = ContextStore()
        #expect(ContextWheel.face(store) == .ring)
        store.begin()
        #expect(ContextWheel.face(store) == .spinning)
        store.apply(.compactionFailed("The model is not supported"))
        #expect(store.usage == nil)
        #expect(ContextWheel.face(store) == .ring)
    }
    @Test func aForkOpensFilledAsItsOriginalUntilItsOwnReadings() throws {
        let original = ContextUsage(used: 170_000, window: 200_000, autoCompacts: true, at: Date())
        let store = ContextStore()
        store.seedFork(original, filled: true)
        let seeded = try #require(store.usage)
        #expect(seeded.approximate && store.fraction == 0.85 && store.usedText == "~170k")
        store.apply(usage(120_000, nil))
        #expect(store.usage?.approximate == false && store.usage?.window == 200_000 && store.fraction == 0.6)
        store.apply(usage(90_000, 180_000))
        #expect(store.usage?.window == 180_000 && store.fraction == 0.5)
    }

    @Test func aForksHistoryFirstKeepsItsFillAndNothingBeforeItsFirstMessageShowsNone() {
        let original = ContextUsage(used: 170_000, window: 200_000, autoCompacts: true, at: Date())
        let store = ContextStore()
        store.apply(usage(60_000, nil))
        store.seedFork(original, filled: true)
        #expect(store.usage?.used == 60_000 && store.usage?.approximate == false && store.fraction == 0.3)
        let fresh = ContextStore()
        fresh.seedFork(original, filled: false)
        #expect(fresh.usage == nil)
    }
}
