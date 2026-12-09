import Foundation
import Testing

@testable import KoreUI

@MainActor
struct StickyTrackerTests {
    @Test func pinsWhenTheRowCrossesTheHeader() {
        let tracker = StickyTracker()
        tracker.header("m", 0)
        tracker.row("m", 120)
        #expect(!tracker.stuck.contains("m"))
        tracker.row("m", -4)
        #expect(tracker.stuck.contains("m"))
        tracker.row("m", 40)
        #expect(!tracker.stuck.contains("m"))
    }

    @Test func pinsWhenTheRowLeavesInOneJump() {
        let tracker = StickyTracker()
        tracker.header("m", 0)
        tracker.row("m", 300)
        tracker.row("m", nil)
        #expect(tracker.stuck.contains("m"))
    }
}
