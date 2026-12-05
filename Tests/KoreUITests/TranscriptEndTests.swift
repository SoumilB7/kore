import AppKit
import Testing
@testable import KoreUI

/// The transcript's end: pinned up or down only on a magnified page, and left alone when the
/// composer grows or shrinks under it; a view past the rows' end found and brought back
/// natively, and what a turn's fold does to the view.
@MainActor @Suite("Transcript end", .serialized)
struct TranscriptEndTests {
    init() { _ = NSApplication.shared }

    private final class Flipped: NSView {
        override var isFlipped: Bool { true }
    }

    /// A 500×400 scroll view over a 2000 pt flipped document, as SwiftUI's is, at its bottom.
    private func page(magnified: CGFloat = 1) -> (NSWindow, NSScrollView, ScrollShift) {
        let window = NSWindow(contentRect: CGRect(x: 0, y: 0, width: 500, height: 400), styleMask: [.borderless], backing: .buffered, defer: false)
        let scroll = NSScrollView(frame: CGRect(x: 0, y: 0, width: 500, height: 400))
        scroll.documentView = Flipped(frame: CGRect(x: 0, y: 0, width: 500, height: 2000))
        scroll.allowsMagnification = true
        window.contentView = scroll
        window.contentView?.layoutSubtreeIfNeeded()
        scroll.magnification = magnified
        let clip = scroll.contentView
        clip.scroll(to: CGPoint(x: magnified > 1 ? 100 : 0, y: 2000 - clip.bounds.height))
        let shift = ScrollShift()
        shift.attach(scroll)
        return (window, scroll, shift)
    }

    /// The reader's move, as AppKit makes one: the clip moved, then the live scroll said.
    private func readerMoves(_ scroll: NSScrollView, by dy: CGFloat) {
        let clip = scroll.contentView
        clip.scroll(to: CGPoint(x: clip.bounds.minX, y: clip.bounds.minY + dy))
        NotificationCenter.default.post(name: NSScrollView.didLiveScrollNotification, object: scroll)
    }

    /// SwiftUI aiming at the target of a scroll of Kore's once more: the clip set back.
    private func swiftUIAims(_ scroll: NSScrollView, at y: CGFloat) {
        scroll.contentView.scroll(to: CGPoint(x: scroll.contentView.bounds.minX, y: y))
    }

    @Test func theReadersFirstMoveAfterAScrollOfKoresIsntTakenBack() {
        let (window, scroll, shift) = page()
        defer { window.contentView = nil }
        shift.readerKeeps = { _ in true }
        var moved: [CGFloat] = []
        shift.onReaderMoved = { moved.append($0) }
        let landed = scroll.contentView.bounds.minY
        shift.aim()
        readerMoves(scroll, by: -300)
        swiftUIAims(scroll, at: landed)
        #expect(scroll.contentView.bounds.minY == landed - 300)
        #expect(moved == [-300])
        // Once only: the target is SwiftUI's no longer, and the reader's next move is theirs.
        readerMoves(scroll, by: 100)
        swiftUIAims(scroll, at: landed - 500)
        #expect(scroll.contentView.bounds.minY == landed - 500)
    }

    @Test func withoutAScrollOfKoresOrWithinAFollowedEndNothingIsPutBack() {
        let (window, scroll, shift) = page()
        defer { window.contentView = nil }
        let end = scroll.contentView.bounds.minY
        // Nothing aimed: a move back is layout's own.
        shift.readerKeeps = { _ in true }
        readerMoves(scroll, by: -300)
        swiftUIAims(scroll, at: end)
        #expect(scroll.contentView.bounds.minY == end)
        // A followed end the reader moved off by less than it takes to leave it: pinned back.
        shift.readerKeeps = { $0 < -150 }
        shift.aim()
        readerMoves(scroll, by: -40)
        swiftUIAims(scroll, at: end)
        #expect(scroll.contentView.bounds.minY == end)
    }

    @Test func aViewPastTheRowsEndIsFoundOnlyWhenTheRowsFillIt() {
        let (window, scroll, shift) = page()
        defer { window.contentView = nil }
        #expect(scroll.contentView.bounds.maxY == 2000)
        // The rows end 500 pt above the view's bottom: blank under them.
        #expect(shift.past(end: 1500, slack: 50))
        // Within the slack of it: at the end.
        #expect(!shift.past(end: 1960, slack: 50))
        // Rows shorter than the view sit in it, whatever is under them.
        #expect(!shift.past(end: 300, slack: 50))
    }

    @Test func pinningTheEndMovesUpOrDownOnlyAndKeepsAMagnifiedSide() throws {
        let (window, scroll, shift) = page(magnified: 1.5)
        defer { window.contentView = nil }
        let clip = scroll.contentView
        #expect(shift.isMagnified)
        let side = clip.bounds.minX
        #expect(abs(side - 100) < 0.01)
        #expect(shift.pinEnd(at: 1500))
        #expect(abs(clip.bounds.maxY - 1500) < 0.01 && clip.bounds.minX == side && scroll.magnification == 1.5)
        // There already: no move.
        #expect(!shift.pinEnd(at: 1500))
        // Never past the document, however far the end is asked.
        #expect(shift.pinEnd(at: 5000))
        #expect(abs(clip.bounds.maxY - 2000) < 0.01 && clip.bounds.minX == side)
    }

    private final class Focusable: NSView {
        override var isFlipped: Bool { true }
        override var acceptsFirstResponder: Bool { true }
    }

    /// The reader's own moves of the view are counted: its live scrolls, and a scrolling key
    /// while it has the keyboard. Another view's live scroll, a key typed into a text, or any key
    /// that doesn't scroll, isn't.
    @Test func onlyTheReadersOwnMovesAreCounted() throws {
        let (window, scroll, shift) = page()
        defer { window.contentView = nil }
        let other = NSScrollView(frame: .zero)
        let center = NotificationCenter.default
        center.post(name: NSScrollView.willStartLiveScrollNotification, object: scroll)
        center.post(name: NSScrollView.didLiveScrollNotification, object: scroll)
        center.post(name: NSScrollView.didLiveScrollNotification, object: other)
        #expect(shift.readerInputs == 2)
        let focus = Focusable(frame: CGRect(x: 0, y: 0, width: 500, height: 2000))
        scroll.documentView = focus
        #expect(window.makeFirstResponder(focus))
        func key(_ code: UInt16) throws -> NSEvent {
            try #require(NSEvent.keyEvent(
                with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: window.windowNumber, context: nil,
                characters: " ", charactersIgnoringModifiers: " ", isARepeat: false, keyCode: code))
        }
        ScrollShift.route(try key(121))  // Page Down
        ScrollShift.route(try key(0))  // "a"
        #expect(shift.readerInputs == 3)
        let text = NSTextView(frame: CGRect(x: 0, y: 0, width: 100, height: 20))
        focus.addSubview(text)
        #expect(window.makeFirstResponder(text))
        ScrollShift.route(try key(121))
        #expect(shift.readerInputs == 3)
    }

    /// A wheel counts each turn with no phases, and a gesture once, as it begins; a click on the
    /// view's scroller counts, and a move made for the reader (the navigation bench's) does; a
    /// click anywhere else doesn't.
    @Test func wheelsScrollerClicksAndBenchMovesAreCounted() throws {
        #expect(ScrollShift.countsWheel([], momentum: []))
        #expect(ScrollShift.countsWheel(.began, momentum: []))
        #expect(!ScrollShift.countsWheel(.changed, momentum: []))
        #expect(!ScrollShift.countsWheel([], momentum: .changed))
        let (window, scroll, shift) = page()
        defer { window.contentView = nil }
        scroll.hasVerticalScroller = true
        scroll.scrollerStyle = .legacy
        window.contentView?.layoutSubtreeIfNeeded()
        func click(_ point: NSPoint) throws -> NSEvent {
            try #require(NSEvent.mouseEvent(
                with: .leftMouseDown, location: point, modifierFlags: [], timestamp: 0, windowNumber: window.windowNumber,
                context: nil, eventNumber: 0, clickCount: 1, pressure: 1))
        }
        let scroller = try #require(scroll.verticalScroller)
        ScrollShift.route(try click(scroller.convert(NSPoint(x: scroller.bounds.midX, y: scroller.bounds.midY), to: nil)))
        #expect(shift.readerInputs == 1)
        ScrollShift.route(try click(NSPoint(x: 50, y: 200)))
        #expect(shift.readerInputs == 1)
        ScrollShift.readerMoved(scroll)
        #expect(shift.readerInputs == 2)
    }

    /// Following is left only once the reader moved the view since the end was taken up.
    @Test func theEndIsLeftOnlyByTheReader() {
        #expect(!TranscriptTimeline.readerLeft(inputs: 4, taken: 4))
        #expect(TranscriptTimeline.readerLeft(inputs: 5, taken: 4))
    }

    /// A followed view moved up leaves the end only by the reader's move, well clear of the end,
    /// in a chat taller than a screen: the lazy stack or SwiftUI settling a pin never leaves it,
    /// and the reader's move does in a pass that measured rows too (whatever the height).
    @Test func onlyTheReadersMoveUpLeavesTheEnd() {
        // 10 000 pt of content, 600 shown, at the end (9400): up 1000.
        #expect(TranscriptTimeline.leavesEnd(readerLeft: true, height: 10_000, visible: 600, offset: 8400, was: 9400))
        #expect(!TranscriptTimeline.leavesEnd(readerLeft: false, height: 10_000, visible: 600, offset: 8400, was: 9400))
        // The pass grew the content as the reader moved: still theirs.
        #expect(TranscriptTimeline.leavesEnd(readerLeft: true, height: 12_000, visible: 600, offset: 8400, was: 9400))
        // Within the slack of the end, down, or a chat shorter than a screen: not left.
        #expect(!TranscriptTimeline.leavesEnd(readerLeft: true, height: 10_000, visible: 600, offset: 9300, was: 9400))
        #expect(!TranscriptTimeline.leavesEnd(readerLeft: true, height: 10_000, visible: 600, offset: 9400, was: 8400))
        #expect(!TranscriptTimeline.leavesEnd(readerLeft: true, height: 620, visible: 600, offset: -200, was: 20))
    }

    /// The reader's inputs so far are behind the end when it's taken up, and while the view stays
    /// at it with nothing moved up (a wheel turned down there); not while it moves up, nor when
    /// it isn't followed.
    @Test func inputsAtTheEndAreBehindIt() {
        #expect(TranscriptTimeline.takesEnd(following: true, was: false, atEnd: false, movedUp: true))
        #expect(TranscriptTimeline.takesEnd(following: true, was: true, atEnd: true, movedUp: false))
        #expect(!TranscriptTimeline.takesEnd(following: true, was: true, atEnd: true, movedUp: true))
        #expect(!TranscriptTimeline.takesEnd(following: true, was: true, atEnd: false, movedUp: false))
        #expect(!TranscriptTimeline.takesEnd(following: false, was: true, atEnd: true, movedUp: false))
    }

    /// A tab shown again is built anew at its end only when rows came while it was hidden, it was
    /// following, and it isn't magnified.
    @Test func aTabShownWithNewRowsAtItsEndIsBuiltAnew() {
        #expect(TranscriptTimeline.renewsOnShow(showing: true, grew: true, following: true, magnified: false))
        #expect(!TranscriptTimeline.renewsOnShow(showing: true, grew: false, following: true, magnified: false))
        #expect(!TranscriptTimeline.renewsOnShow(showing: true, grew: true, following: false, magnified: false))
        #expect(!TranscriptTimeline.renewsOnShow(showing: true, grew: true, following: true, magnified: true))
        #expect(!TranscriptTimeline.renewsOnShow(showing: false, grew: true, following: true, magnified: false))
    }

    /// A view not followed takes up the end when it moves down to it; a view built again for a
    /// tab coming back doesn't while it settles, though it lays out from the bottom first.
    @Test func aRestoredViewSettlingAtTheBottomDoesntTakeUpTheEnd() {
        // 2500 pt of content, 623 shown: down from 400 to the end (1877), then 1839.
        #expect(TranscriptTimeline.movesToEnd(settling: false, height: 2500, visible: 623, offset: 1877, was: 400))
        #expect(TranscriptTimeline.movesToEnd(settling: false, height: 2500, visible: 623, offset: 1839, was: 400))
        #expect(!TranscriptTimeline.movesToEnd(settling: true, height: 2500, visible: 623, offset: 1839, was: 400))
        // Short of the slack, or not a move down: not taken up.
        #expect(!TranscriptTimeline.movesToEnd(settling: false, height: 2500, visible: 623, offset: 1800, was: 400))
        #expect(!TranscriptTimeline.movesToEnd(settling: false, height: 2500, visible: 623, offset: 1877, was: 1877))
    }

    @Test func aPageAtItsNaturalSizeIsNotMagnified() {
        let (window, _, shift) = page()
        defer { window.contentView = nil }
        #expect(!shift.isMagnified)
        #expect(!ScrollShift().isMagnified)
    }

    @Test func holdingTheEndOfAMagnifiedPageKeepsItsSide() {
        let (window, scroll, shift) = page(magnified: 1.5)
        defer { window.contentView = nil }
        let clip = scroll.contentView
        clip.scroll(to: CGPoint(x: 100, y: 1000))
        shift.hold(.end, until: Date() + 1)
        defer { shift.release() }
        #expect(abs(clip.bounds.maxY - 2000) < 0.01 && clip.bounds.minX == 100 && scroll.magnification == 1.5)
    }

    @Test func aMagnifiedPagesNewVisibleHeightDoesntPinTheEnd() {
        // Unzoomed, the composer growing under a followed end keeps it there.
        #expect(TranscriptTimeline.pinsEnd(grew: false, insetSettling: false, visibleMoved: true, magnified: false))
        // Zoomed, nothing moves: the view only gets shorter or taller at the bottom.
        #expect(!TranscriptTimeline.pinsEnd(grew: false, insetSettling: false, visibleMoved: true, magnified: true))
        // New content still pins it, zoomed or not; an inset's move does too.
        #expect(TranscriptTimeline.pinsEnd(grew: true, insetSettling: false, visibleMoved: true, magnified: true))
        #expect(TranscriptTimeline.pinsEnd(grew: false, insetSettling: true, visibleMoved: false, magnified: true))
        #expect(!TranscriptTimeline.pinsEnd(grew: false, insetSettling: false, visibleMoved: false, magnified: false))
    }

    /// Pins to the end that undo each other (a height back and forth, pin after pin: the loop that
    /// stopped two 0.3.12 gates) are a flip after 12 falls to the same height, the other side
    /// creeping or not; a run that settles sooner, a tall reply streaming in (it falls back each
    /// delta, but lower each time than it has grown to), or pins spread out never are.
    @Test func pinsThatUndoEachOtherAreAFlip() {
        let start = Date()
        func run(_ heights: [CGFloat], every gap: TimeInterval = 0.02) -> Int? {
            var flips = PinFlips()
            for (i, h) in heights.enumerated() where flips.pinning(h, at: start + Double(i) * gap) { return i }
            return nil
        }
        // Two heights in turn (bin-15's): the 12th fall to 2980, at the 24th pin (index 23).
        let pair = (0..<40).map { CGFloat($0 % 2 == 0 ? 4117 : 2980) }
        #expect(run(pair) == 23)
        // The high side creeping as the estimate learns (a live run's 3943, 3960, …).
        let creeping = (0..<40).map { $0 % 2 == 0 ? 3943 + CGFloat($0) * 3 : 2980 }
        #expect(run(creeping) == 23)
        // Rising twice now and then (bin-6's) still falls back to 3108 each time.
        let uneven = (0..<60).map { $0 % 3 == 2 ? 3108 : 4400 + CGFloat($0) }
        #expect(run(uneven) != nil)
        // One that settles by itself after 10 falls.
        #expect(run(Array(pair.prefix(21)) + Array(repeating: 4117, count: 20)) == nil)
        // A tall reply streaming in: each delta overshoots and falls back, a little higher each
        // time (a live run's 7943, 8402, 7943, 7971, 8063, 9031, 8063, …).
        let streaming = (0..<80).map { i -> CGFloat in 7900 + CGFloat(i / 2) * 30 + (i % 2 == 1 ? 500 : 0) }
        #expect(run(streaming) == nil)
        // A reply streaming in: the height only grows.
        #expect(run((0..<60).map { 1000 + CGFloat($0) * 40 }) == nil)
        // Back and forth, but pins apart by more than `apart`: not one run.
        #expect(run(pair, every: 0.3) == nil)
    }

    @Test func aFoldFollowedLooksAtTheEndAndAboveKeepsTheRowAtTheTop() {
        // Following: the end is looked at, whatever rows are on screen.
        #expect(FoldMove(following: true, kept: ("a", 100)) == .checkEnd)
        // Above the end: the row at the top of the view (or the first below it) stays where it is,
        // one whose top went above the view included.
        #expect(FoldMove(following: false, kept: ("b", 120)) == .keep(id: "b", top: 120))
        #expect(FoldMove(following: false, kept: ("a", -300)) == .keep(id: "a", top: -300))
        // No row built there: nothing moves, the work folding never takes the view with it.
        #expect(FoldMove(following: false, kept: nil) == .stay)
    }
}
