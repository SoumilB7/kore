import Foundation
import Testing

@testable import KoreUI

@Suite("link-down card timing") @MainActor
struct LinkDownCardTests {
    let start = ContinuousClock.now
    func at(_ seconds: Double) -> ContinuousClock.Instant { start + .milliseconds(Int(seconds * 1000)) }

    @discardableResult
    func run(_ card: LinkDownCard, to seconds: Double, shownChanges: inout [Bool]) -> Int {
        var wakes = 0
        while let wake = card.wake, wake <= at(seconds) {
            let was = card.shown
            card.tick(at: wake)
            wakes += 1
            if card.shown != was { shownChanges.append(card.shown) }
        }
        return wakes
    }

    @Test func aBlipShowsNothingAndAnUpLinkWakesNothing() {
        let card = LinkDownCard(stableAfter: .seconds(30))
        #expect(card.wake == nil)
        card.linked(false, at: at(0))
        card.linked(true, at: at(4.5))
        #expect(!card.shown && card.wake == nil)
    }

    @Test func aFlappingLinkShowsTheCardOnceAndItStaysUntilStable() {
        let card = LinkDownCard(stableAfter: .seconds(30))
        var changes: [Bool] = []
        card.linked(true, at: at(-120))
        card.linked(false, at: at(0), heard: Date(timeIntervalSince1970: 1000))
        run(card, to: 4.9, shownChanges: &changes)
        #expect(!card.shown)
        run(card, to: 5, shownChanges: &changes)
        #expect(card.shown && changes == [true])
        var t = 5.0
        for _ in 0..<6 {
            card.linked(true, at: at(t))
            run(card, to: t + 3, shownChanges: &changes)
            t += 3
            card.linked(false, at: at(t))
            run(card, to: t + 2, shownChanges: &changes)
            t += 2
            #expect(card.shown)
        }
        #expect(changes == [true])
        #expect(card.keepsDropping)
        #expect(card.lastHeard == Date(timeIntervalSince1970: 1000))
        card.linked(true, at: at(t))
        run(card, to: t + 5, shownChanges: &changes)
        #expect(card.shown)
        run(card, to: t + 29.9, shownChanges: &changes)
        #expect(card.shown)
        run(card, to: t + 30, shownChanges: &changes)
        #expect(!card.shown && changes == [true, false])
        #expect(card.wake == nil)
        card.linked(false, at: at(t + 120))
        card.tick(at: at(t + 120))
        #expect(!card.keepsDropping)
    }

    @Test func oneDropClosesFiveSecondsAfterTheLinkIsBack() {
        let card = LinkDownCard(stableAfter: .seconds(30))
        var changes: [Bool] = []
        card.linked(false, at: at(0))
        run(card, to: 10, shownChanges: &changes)
        #expect(card.shown && !card.keepsDropping)
        card.linked(true, at: at(10))
        run(card, to: 14.9, shownChanges: &changes)
        #expect(card.shown)
        run(card, to: 15, shownChanges: &changes)
        #expect(!card.shown && changes == [true, false] && card.wake == nil)
    }

    @Test func threeQuickDropsInAMinuteSaySo() {
        let card = LinkDownCard(stableAfter: .seconds(30))
        card.linked(true, at: at(0))
        card.linked(false, at: at(10))
        card.linked(true, at: at(11))
        card.linked(false, at: at(20))
        #expect(!card.keepsDropping)
        card.linked(true, at: at(21))
        card.linked(false, at: at(30))
        #expect(card.keepsDropping && card.shown == false)
        let slow = LinkDownCard(stableAfter: .seconds(30))
        for i in 0..<4 {
            slow.linked(true, at: at(Double(i) * 50))
            slow.linked(false, at: at(Double(i) * 50 + 10))
        }
        #expect(!slow.keepsDropping)
    }
}
