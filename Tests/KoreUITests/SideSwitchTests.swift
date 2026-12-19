import Foundation
import KoreCore
import Testing

@testable import KoreUI
@testable import src

@MainActor
@Suite("Switch between the box and the local copy")
struct SideSwitchTests {
    private let mac = "/kore-side-switch-tests/app"

    @Test func fastFlipsAreDroppedUntilTheLastOneSettles() {
        let flips = SideFlips()
        var clock = ContinuousClock.now
        flips.now = { clock }
        flips.free = { _ in nil }
        #expect(flips.begin(mac))
        #expect(!flips.begin(mac))
        #expect(flips.flipping == [mac])
        flips.end(mac, switched: true)
        clock += .seconds(1)
        #expect(!flips.begin(mac))
        clock += SideFlips.gap
        #expect(flips.begin(mac))
        flips.end(mac, line: "Still syncing · not switched")
        #expect(flips.begin(mac), "a switch that didn't happen can be pressed again at once")
        #expect(flips.begin("/kore-side-switch-tests/other"))
    }

    @Test func lowDiskHereRefusesEitherFlipWithOneLine() {
        let flips = SideFlips()
        flips.free = { _ in SideFlips.minFree - 1 }
        #expect(!flips.begin(mac))
        #expect(flips.lines[mac]?.hasSuffix("free on this Mac · not switched") == true)
        #expect(flips.flipping.isEmpty)
        flips.free = { _ in SideFlips.minFree }
        #expect(flips.begin(mac))
        #expect(flips.lines[mac] == nil)
        flips.end(mac, line: "mybox is still syncing · not switched")
        #expect(flips.lines[mac] == "mybox is still syncing · not switched")
    }
}
