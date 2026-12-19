import AppKit
import Testing
@testable import KoreUI

@MainActor @Suite("Transcript end", .serialized)
struct TranscriptEndTests {
    init() { _ = NSApplication.shared }

    private final class Flipped: NSView {
        override var isFlipped: Bool { true }
    }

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

    private func readerMoves(_ scroll: NSScrollView, by dy: CGFloat) {
        let clip = scroll.contentView
        clip.scroll(to: CGPoint(x: clip.bounds.minX, y: clip.bounds.minY + dy))
        NotificationCenter.default.post(name: NSScrollView.didLiveScrollNotification, object: scroll)
    }

    private func swiftUIAims(_ scroll: NSScrollView, at y: CGFloat) {
        scroll.contentView.scroll(to: CGPoint(x: scroll.contentView.bounds.minX, y: y))
    }

    @Test func onlyTheFirstMoveAfterTheReadersInputIsTheReaders() {
        let (window, scroll, shift) = page()
        defer { window.contentView = nil }
        let clip = scroll.contentView
        let end = clip.bounds.minY
        ScrollShift.readerMoved(scroll)
        clip.scroll(to: CGPoint(x: clip.bounds.minX, y: end - 400))
        #expect(shift.lastMoveReaders && shift.readerMoves == 1)
        clip.scroll(to: CGPoint(x: clip.bounds.minX, y: end))
        #expect(!shift.lastMoveReaders && shift.readerMoves == 1)
        ScrollShift.readerMoved(scroll)
        clip.scroll(to: CGPoint(x: clip.bounds.minX, y: end - 200))
        #expect(shift.lastMoveReaders && shift.readerMoves == 2)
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
        readerMoves(scroll, by: 100)
        swiftUIAims(scroll, at: landed - 500)
        #expect(scroll.contentView.bounds.minY == landed - 500)
    }

    @Test func withoutAScrollOfKoresOrWithinAFollowedEndNothingIsPutBack() {
        let (window, scroll, shift) = page()
        defer { window.contentView = nil }
        let end = scroll.contentView.bounds.minY
        shift.readerKeeps = { _ in true }
        readerMoves(scroll, by: -300)
        swiftUIAims(scroll, at: end)
        #expect(scroll.contentView.bounds.minY == end)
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
        #expect(shift.past(end: 1500, slack: 50))
        #expect(!shift.past(end: 1960, slack: 50))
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
        #expect(!shift.pinEnd(at: 1500))
        #expect(shift.pinEnd(at: 5000))
        #expect(abs(clip.bounds.maxY - 2000) < 0.01 && clip.bounds.minX == side)
    }

    private final class Focusable: NSView {
        override var isFlipped: Bool { true }
        override var acceptsFirstResponder: Bool { true }
    }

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
        ScrollShift.route(try key(121))
        ScrollShift.route(try key(0))
        #expect(shift.readerInputs == 3)
        let text = NSTextView(frame: CGRect(x: 0, y: 0, width: 100, height: 20))
        focus.addSubview(text)
        #expect(window.makeFirstResponder(text))
        ScrollShift.route(try key(121))
        #expect(shift.readerInputs == 3)
    }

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

    @Test func theEndIsLeftOnlyByTheReader() {
        #expect(!TranscriptTimeline.readerLeft(inputs: 4, taken: 4))
        #expect(TranscriptTimeline.readerLeft(inputs: 5, taken: 4))
    }

    @Test func onlyTheReadersMoveUpLeavesTheEnd() {
        #expect(TranscriptTimeline.leavesEnd(readerLeft: true, height: 10_000, visible: 600, offset: 8400, was: 9400))
        #expect(!TranscriptTimeline.leavesEnd(readerLeft: false, height: 10_000, visible: 600, offset: 8400, was: 9400))
        #expect(TranscriptTimeline.leavesEnd(readerLeft: true, height: 12_000, visible: 600, offset: 8400, was: 9400))
        #expect(!TranscriptTimeline.leavesEnd(readerLeft: true, height: 10_000, visible: 600, offset: 9300, was: 9400))
        #expect(!TranscriptTimeline.leavesEnd(readerLeft: true, height: 10_000, visible: 600, offset: 9400, was: 8400))
        #expect(!TranscriptTimeline.leavesEnd(readerLeft: true, height: 620, visible: 600, offset: -200, was: 20))
    }

    @Test func aTabHiddenAtTheEndComesBackToItUnlessTheReaderMoved() {
        #expect(TranscriptTimeline.backAtEndOnShow(hiddenAtEnd: 7, inputs: 7, following: false))
        #expect(!TranscriptTimeline.backAtEndOnShow(hiddenAtEnd: 7, inputs: 8, following: false))
        #expect(!TranscriptTimeline.backAtEndOnShow(hiddenAtEnd: nil, inputs: 7, following: false))
        #expect(!TranscriptTimeline.backAtEndOnShow(hiddenAtEnd: 7, inputs: 7, following: true))
    }

    @Test func inputsAtTheEndAreBehindIt() {
        #expect(TranscriptTimeline.takesEnd(following: true, was: false, atEnd: false, movedUp: true))
        #expect(TranscriptTimeline.takesEnd(following: true, was: true, atEnd: true, movedUp: false))
        #expect(!TranscriptTimeline.takesEnd(following: true, was: true, atEnd: true, movedUp: true))
        #expect(!TranscriptTimeline.takesEnd(following: true, was: true, atEnd: false, movedUp: false))
        #expect(!TranscriptTimeline.takesEnd(following: false, was: true, atEnd: true, movedUp: false))
    }

    @Test func aTabShownWithNewRowsAtItsEndIsBuiltAnew() {
        #expect(TranscriptTimeline.renewsOnShow(showing: true, grew: true, following: true, magnified: false))
        #expect(!TranscriptTimeline.renewsOnShow(showing: true, grew: false, following: true, magnified: false))
        #expect(!TranscriptTimeline.renewsOnShow(showing: true, grew: true, following: false, magnified: false))
        #expect(!TranscriptTimeline.renewsOnShow(showing: true, grew: true, following: true, magnified: true))
        #expect(!TranscriptTimeline.renewsOnShow(showing: false, grew: true, following: true, magnified: false))
    }

    @Test func aRestoredViewSettlingAtTheBottomDoesntTakeUpTheEnd() {
        #expect(TranscriptTimeline.movesToEnd(settling: false, height: 2500, visible: 623, offset: 1877, was: 400))
        #expect(TranscriptTimeline.movesToEnd(settling: false, height: 2500, visible: 623, offset: 1839, was: 400))
        #expect(!TranscriptTimeline.movesToEnd(settling: true, height: 2500, visible: 623, offset: 1839, was: 400))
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
        #expect(TranscriptTimeline.pinsEnd(grew: false, insetSettling: false, visibleMoved: true, magnified: false))
        #expect(!TranscriptTimeline.pinsEnd(grew: false, insetSettling: false, visibleMoved: true, magnified: true))
        #expect(TranscriptTimeline.pinsEnd(grew: true, insetSettling: false, visibleMoved: true, magnified: true))
        #expect(TranscriptTimeline.pinsEnd(grew: false, insetSettling: true, visibleMoved: false, magnified: true))
        #expect(!TranscriptTimeline.pinsEnd(grew: false, insetSettling: false, visibleMoved: false, magnified: false))
    }

    @Test func pinsThatUndoEachOtherAreAFlip() {
        let start = Date()
        func run(_ heights: [CGFloat], every gap: TimeInterval = 0.02) -> Int? {
            var flips = PinFlips()
            for (i, h) in heights.enumerated() where flips.pinning(h, at: start + Double(i) * gap) { return i }
            return nil
        }
        let pair = (0..<40).map { CGFloat($0 % 2 == 0 ? 4117 : 2980) }
        #expect(run(pair) == 23)
        let creeping = (0..<40).map { $0 % 2 == 0 ? 3943 + CGFloat($0) * 3 : 2980 }
        #expect(run(creeping) == 23)
        let uneven = (0..<60).map { $0 % 3 == 2 ? 3108 : 4400 + CGFloat($0) }
        #expect(run(uneven) != nil)
        #expect(run(Array(pair.prefix(21)) + Array(repeating: 4117, count: 20)) == nil)
        let streaming = (0..<80).map { i -> CGFloat in 7900 + CGFloat(i / 2) * 30 + (i % 2 == 1 ? 500 : 0) }
        #expect(run(streaming) == nil)
        #expect(run((0..<60).map { 1000 + CGFloat($0) * 40 }) == nil)
        #expect(run(pair, every: 0.3) == nil)
    }

    @Test func aFoldFollowedLooksAtTheEndAndAboveKeepsTheRowAtTheTop() {
        #expect(FoldMove(following: true, kept: ("a", 100)) == .checkEnd)
        #expect(FoldMove(following: false, kept: ("b", 120)) == .keep(id: "b", top: 120))
        #expect(FoldMove(following: false, kept: ("a", -300)) == .keep(id: "a", top: -300))
        #expect(FoldMove(following: false, kept: nil) == .stay)
    }
}
