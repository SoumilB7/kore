import AppKit
import Foundation
import Testing

@testable import KoreUI

/// Kore's own question and tip: which answer Esc and Return give, that a question with nowhere
/// to show never goes ahead unasked, and where a tip sits by the pointer.
@MainActor
@Suite("Kore's own questions and tips")
struct KoreAskTests {
    @Test func escPicksTheCancelAnswerWhereverItSits() {
        let first = AskQuestion(title: "Quit?", choices: [AskChoice("Cancel", .cancel), AskChoice("Quit", .danger)], preferred: 0, key: "quit")
        #expect(KoreAsk.cancelIndex(first) == 0)
        let last = AskQuestion(title: "Trash?", choices: [AskChoice("Move to Trash", .danger), AskChoice("Cancel", .cancel)], preferred: 0, key: "trash")
        #expect(KoreAsk.cancelIndex(last) == 1)
        // No cancel answer: the last one, as an alert's Esc would.
        let none = AskQuestion(title: "Saved", choices: [AskChoice("OK", .accent)], preferred: 0, key: "tell")
        #expect(KoreAsk.cancelIndex(none) == 0)
    }

    @Test func aStorylineHostAnswersInsteadOfTheCard() async {
        defer { StorylineSeams.confirm = nil }
        var asked: [String] = []
        StorylineSeams.confirm = { key in asked.append(key); return true }
        let yes = await KoreAsk.confirm("Move 2 items?", yes: "Move", key: "move")
        #expect(yes && asked == ["move"])
        StorylineSeams.confirm = { _ in false }
        let no = await KoreAsk.confirm("Quit?", yes: "Quit", danger: true, cancelFirst: true, key: "quit")
        #expect(!no)
        // Neither card was shown. The one card is shared, and another test may have its own up.
        #expect(KoreAsk.shared.question.map { ["move", "quit"].contains($0.key) } != true)
    }

    @Test func aLossLeansToCancelAndATrashToItsAction() async {
        defer { StorylineSeams.confirm = nil }
        // The host says "the preferred answer": a quit's is Cancel, a trash's is Move to Trash.
        StorylineSeams.confirm = { _ in true }
        #expect(await KoreAsk.confirm("Trash?", yes: "Move to Trash", danger: true, key: "trash"))
    }

    @Test func aListsTicksTitleItsChoicesAndAChoiceThatNeedsATickWaitsForOne() async throws {
        _ = NSApplication.shared
        let window = NSWindow(contentRect: CGRect(x: -10000, y: -10000, width: 600, height: 400), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.animationBehavior = .none
        let agents = [true, false]
        let question = AskQuestion(
            title: "Resume 2 chats that were working?", detail: "In ~/kore · Kore closed at 11:42 PM",
            choices: [AskChoice("Not now", .cancel), AskChoice("Resume", .accent)], preferred: 1, key: "resume-test",
            rows: [AskRow(title: "Fix the login bug", detail: "working · 2 sub-agents", short: "working"),
                   AskRow(title: "Release notes", detail: "waiting on you", short: "waiting")],
            width: 400, shortDetail: "In ~/kore · 11:42 PM",
            retitle: { choice, ticks, narrow in choice == 1 && !narrow && zip(ticks, agents).contains { $0 && $1 } ? "Resume with sub-agents" : nil },
            needsTick: [1])
        let ask = KoreAsk.shared
        let answer = Task { @MainActor in await ask.ask(question, in: window) }
        for _ in 0..<200 where !ask.isOpen { try await Task.sleep(for: .milliseconds(5)) }
        #expect(ask.isOpen && ask.ticks == [true, true])
        #expect(KoreAsk.storyRows == ["Fix the login bug", "Release notes"])
        #expect(KoreAsk.storyTitledChoices == ["Not now", "Resume with sub-agents"])
        #expect(ask.title(of: 1, narrow: true) == nil)
        // The one with sub-agents unticked: plain Resume.
        ask.toggleRow(0)
        #expect(KoreAsk.storyTitledChoices == ["Not now", "Resume"])
        // Nothing ticked: Resume can't be picked; the card stays.
        ask.tickAll(false)
        #expect(!ask.canPick(1) && ask.canPick(0))
        ask.answer(1)
        #expect(ask.isOpen)
        ask.toggleRow(1)
        ask.answer(1)
        let result = await answer.value
        #expect(result.choice == 1 && result.ticks == [false, true] && !ask.isOpen)
        window.close()
    }

    @Test func aTipSitsBelowAndRightOfThePointerInsideTheWindow() {
        let bounds = CGRect(x: 0, y: 0, width: 400, height: 300)
        let size = CGSize(width: 120, height: 24)
        // Flipped (y down): below the pointer by the gap.
        let below = KoreTip.place(size: size, below: CGPoint(x: 50, y: 50), in: bounds, flipped: true)
        #expect(below.minX == 50 && below.minY == 50 + Size.Tip.pointerGap)
        // At the right edge: pulled in, whole.
        let right = KoreTip.place(size: size, below: CGPoint(x: 390, y: 50), in: bounds, flipped: true)
        #expect(right.maxX <= bounds.maxX && right.width == 120)
        // At the bottom: above the pointer instead.
        let bottom = KoreTip.place(size: size, below: CGPoint(x: 50, y: 290), in: bounds, flipped: true)
        #expect(bottom.maxY <= 290 && bottom.minY >= 0)
    }

    @Test func aTipComesOnlyForTheViewStillUnderThePointer() {
        let tip = KoreTip.shared
        tip.enter("One", owner: 1)
        // A later view's leave doesn't take another's tip away.
        tip.leave(owner: 2)
        tip.set("Two", owner: 1)
        tip.set(nil, owner: 1)
        #expect(KoreTip.storyShown == nil)
        tip.enter("", owner: 3)
        #expect(KoreTip.storyShown == nil)
    }
}
