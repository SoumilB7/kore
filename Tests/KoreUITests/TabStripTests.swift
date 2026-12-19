import Foundation
import Testing

@testable import KoreUI

@MainActor
struct TabStripTests {
    @Test func aGroupsChipKeepsItsPlaceWhenItFolds() {
        let id = UUID()
        let folded = TabStrip(count: 28, width: 800, chips: [TabStrip.Chip(id: id, before: 10, named: 60, folded: true)])
        let kept = folded.offset(keeping: id, at: 50, from: 300)
        #expect(kept.map { $0 > 0 && abs(folded.chipMinX(0) - $0 - 50) < 0.001 } == true)
        #expect(folded.offset(keeping: id, at: 5000, from: 300) == 0)
        #expect(folded.offset(keeping: id, at: -5000, from: 300) == max(0, folded.content - folded.visible))
        #expect(folded.offset(keeping: id, at: 50, from: 0) == 0)
        #expect(folded.offset(keeping: UUID(), at: 50, from: 300) == nil)
    }

    @Test func fewTabsShowTheirNamesAtFullWidth() {
        let strip = TabStrip(count: 3, width: 3 * (Size.tabMaxWidth + Size.tabGap))
        #expect(strip.named && strip.name == 0 && !strip.overflows)
        #expect(strip.tab == Size.tabMaxWidth)
        #expect(strip.content <= strip.visible)
    }

    @Test func narrowTabsKeepTheirFirstLettersAndTheActiveNameShowsBefore() {
        let strip = TabStrip(count: 10, width: 1040)
        #expect(strip.label == .letters && !strip.overflows)
        #expect(strip.name == Size.tabNameMax)
        #expect(strip.tab >= Size.tabLetters && strip.tab < Size.tabNamed)
        #expect(abs(strip.name + Size.tabGap + strip.content - 1040) < 0.01)
        #expect(strip.visible > strip.content - 0.01)
    }

    @Test func pastTheirNarrowestTheStripScrollsWithRoomForN() {
        let strip = TabStrip(count: 30, width: 600)
        #expect(strip.overflows && strip.label == .letters)
        #expect(strip.tab >= Size.tabLetters && strip.tab < Size.tabNamed)
        #expect(abs(strip.visible - (600 - strip.name - Size.tabOverflow - 2 * Size.tabGap)) < 0.01)
        #expect(strip.content > strip.visible)
        let slots = (strip.visible + Size.tabGap) / strip.slot
        #expect(abs(slots - slots.rounded()) < 0.01)
    }

    @Test func marksAloneOnlyWhereOneTabWithLettersWontFit() {
        let strip = TabStrip(count: 30, width: 100)
        #expect(strip.overflows && strip.label == .mark && strip.tab == Size.tabMinWidth)
        #expect(strip.visible < Size.tabLetters)
    }

    @Test func theThresholdsLeaveTheLeastTitleRoom() {
        #expect(TabTitle.room(Size.tabNamed, .name, keepsClose: true) == Size.tabTitleMin)
        #expect(TabTitle.room(Size.tabLetters, .letters, keepsClose: false) == Size.tabTitleMin)
        #expect(TabTitle.room(Size.tabMinWidth, .mark, keepsClose: true) == 0)
    }

    @Test func anInactiveNamedTabKeepsNoRoomForItsHiddenClose() {
        let width: CGFloat = 120
        #expect(TabTitle.room(width, .name, keepsClose: false) == width - Space.xl - Size.logoTab - Space.md - Space.md)
        #expect(TabTitle.room(width, .name, keepsClose: false) - TabTitle.room(width, .name, keepsClose: true) == Size.closeGlyph + Space.sm + Space.xs - Space.md)
        #expect(TabTitle.room(width, .letters, keepsClose: true) == TabTitle.room(width, .letters, keepsClose: false))
    }

    @Test func everyStripLeavesItsTitlesTheLeastRoom() {
        for count in 1...40 {
            for width in stride(from: CGFloat(60), through: 3000, by: 3) {
                let strip = TabStrip(count: count, width: width)
                switch strip.label {
                case .name:
                    #expect(TabTitle.room(strip.tab, .name, keepsClose: true) >= Size.tabTitleMin - 0.01, "\(count) tabs in \(width)")
                case .letters:
                    #expect(TabTitle.room(strip.tab, .letters, keepsClose: false) >= Size.tabTitleMin - 0.01, "\(count) tabs in \(width)")
                case .mark:
                    #expect(strip.overflows && strip.visible < Size.tabLetters, "\(count) tabs in \(width)")
                }
            }
        }
    }

    @Test func aWiderStripNeverCutsTheTitlesItShowsAll() {
        for count in 2...20 {
            var last: CGFloat?
            for width in stride(from: CGFloat(200), through: 4000, by: 1) {
                let strip = TabStrip(count: count, width: width)
                guard !strip.overflows else {
                    last = nil
                    continue
                }
                let room = TabTitle.room(strip.tab, strip.label, keepsClose: false)
                if let last { #expect(room >= last - 0.01, "\(count) tabs, \(width - 1) to \(width): \(last) to \(room)") }
                last = room
            }
        }
    }

    @Test func oneTabNeverOverflows() {
        let strip = TabStrip(count: 1, width: 400)
        #expect(strip.named && !strip.overflows && strip.tab == Size.tabMaxWidth)
    }

    @Test func shownCountsWholeTabsAndEdges() {
        let strip = TabStrip(count: 30, width: 600)
        let start = strip.shown(TabStrip.Scroll(offset: 0, visible: strip.visible))
        #expect(start.first == 0 && !start.leading && start.trailing)
        #expect(strip.maxX(start.last) <= strip.visible && strip.maxX(start.last + 1) > strip.visible)
        #expect(strip.hidden(start) == 30 - (start.last + 1))

        let middle = strip.shown(TabStrip.Scroll(offset: strip.slot * 5 + 10, visible: strip.visible))
        #expect(middle.first == 6 && middle.leading && middle.trailing)
        #expect(middle.hides(5) && !middle.hides(6))

        let end = strip.shown(TabStrip.Scroll(offset: strip.content - strip.visible, visible: strip.visible))
        #expect(end.last == 29 && end.leading && !end.trailing)
    }

    @Test func revealBringsATabWhollyIntoViewClearOfTheFade() throws {
        let strip = TabStrip(count: 30, width: 600)
        #expect(strip.reveal(1, from: 0) == nil)
        let target = try #require(strip.reveal(29, from: 0))
        #expect(abs(target - (strip.content - strip.visible)) < 0.01)
        let back = try #require(strip.reveal(10, from: target))
        #expect(abs(back - (strip.minX(10) - Size.tabFade)) < 0.01)
    }

    @Test func revealRejectsMissingTabs() {
        let strip = TabStrip(count: 30, width: 600)
        #expect(strip.reveal(-1, from: 0) == nil)
        #expect(strip.reveal(30, from: 0) == nil)
    }

    @Test func aCloseQuestionReservesItsWidthBeforeDecidingOverflow() {
        let strip = TabStrip(count: 4, width: 400, asking: 0)
        #expect(strip.overflows)
        #expect(strip.content > strip.visible)
        #expect(strip.width(0) == Size.tabAsking)
        #expect(strip.hidden(strip.shown(TabStrip.Scroll(offset: 0, visible: strip.visible))) > 0)
        let wider = TabStrip(count: 4, width: 600, asking: 0)
        #expect(wider.named && !wider.overflows)
        #expect(wider.content <= wider.visible + 0.01)
    }

    @Test func theAskingTabIsWiderAndPushesTheRest() {
        let strip = TabStrip(count: 30, width: 600, asking: 3)
        #expect(strip.width(3) == Size.tabAsking)
        #expect(strip.minX(4) == strip.maxX(3) + Size.tabGap)
        #expect(strip.minX(2) == 2 * strip.slot)
    }

    private var four: TabStrip { TabStrip(count: 4, width: 4 * (Size.tabMaxWidth + Size.tabGap)) }

    private func lead(_ strip: TabStrip, _ k: Int) -> CGFloat { strip.minX(k) + strip.width(k) / 6 }
    private func middle(_ strip: TabStrip, _ k: Int) -> CGFloat { (strip.minX(k) + strip.maxX(k)) / 2 }
    private func trail(_ strip: TabStrip, _ k: Int) -> CGFloat { strip.maxX(k) - strip.width(k) / 6 }

    @Test func theFirstTabsLeadingThirdAndBeforeTheStripAreFirst() {
        let strip = four
        for from in 1..<4 {
            #expect(strip.drop(at: lead(strip, 0), from: from) == .init(place: 0, onto: nil))
            #expect(strip.drop(at: 0, from: from) == .init(place: 0, onto: nil))
            #expect(strip.drop(at: -80, from: from) == .init(place: 0, onto: nil))
        }
    }

    @Test func theLastTabsTrailingThirdAndPastItUpToPlusAreLast() {
        let strip = four
        for from in 0..<3 {
            #expect(strip.drop(at: trail(strip, 3), from: from) == .init(place: 3, onto: nil))
            #expect(strip.drop(at: strip.content + Size.tabGap, from: from) == .init(place: 3, onto: nil))
            #expect(strip.drop(at: strip.content + 400, from: from) == .init(place: 3, onto: nil))
        }
    }

    @Test func aTabsMiddleThirdIsTheTabItselfAndLandsBesideIt() {
        let strip = four
        #expect(strip.drop(at: middle(strip, 3), from: 0) == .init(place: 2, onto: 3))
        #expect(strip.drop(at: middle(strip, 0), from: 3) == .init(place: 1, onto: 0))
        #expect(strip.drop(at: middle(strip, 2), from: 1) == .init(place: 1, onto: 2))
        #expect(strip.drop(at: middle(strip, 2), from: 2) == .init(place: 2, onto: nil))
        let third = strip.width(1) / 3
        #expect(strip.drop(at: strip.minX(1) + third + 0.5, from: 3).onto == 1)
        #expect(strip.drop(at: strip.maxX(1) - third - 0.5, from: 3).onto == 1)
        #expect(strip.drop(at: strip.minX(1) + third - 0.5, from: 3).onto == nil)
    }

    @Test func aTabsEdgesAreThePlacesBeforeAndAfterIt() {
        let strip = four
        #expect(strip.drop(at: lead(strip, 2), from: 0) == .init(place: 1, onto: nil))
        #expect(strip.drop(at: trail(strip, 2), from: 0) == .init(place: 2, onto: nil))
        #expect(strip.drop(at: lead(strip, 1), from: 3) == .init(place: 1, onto: nil))
        #expect(strip.drop(at: trail(strip, 1), from: 3) == .init(place: 2, onto: nil))
        #expect(strip.drop(at: strip.maxX(1) + Size.tabGap / 2, from: 3) == .init(place: 2, onto: nil))
        for x in [lead(strip, 2), trail(strip, 2), trail(strip, 1), lead(strip, 3)] {
            #expect(strip.drop(at: x, from: 2) == .init(place: 2, onto: nil))
        }
    }

    @Test func dropsHoldWithAWiderTabAndAChipBeforeTheFirst() {
        let chip = TabStrip.Chip(id: UUID(), before: 0, named: 60, folded: false)
        let strip = TabStrip(count: 4, width: 900, asking: 3, chips: [chip])
        #expect(strip.minX(0) > 0)
        #expect(strip.drop(at: strip.chipMinX(0) + 1, from: 2).place == 0)
        #expect(strip.drop(at: strip.maxX(3) - strip.width(3) / 4, from: 0) == .init(place: 3, onto: nil))
        #expect(strip.drop(at: middle(strip, 3), from: 0) == .init(place: 2, onto: 3))
        #expect(TabStrip(count: 1, width: 600).drop(at: -50, from: 0) == .init(place: 0, onto: nil))
        #expect(TabStrip(count: 0, width: 600).drop(at: 10, from: 0) == .init(place: 0, onto: nil))
    }
}
