import AppKit
import KoreUI

final class LongMessageOpens: ChatStoryline {
    static let prompt = (1...40).map { "Line \($0) of a long prompt, short enough to stay on one line." }.joined(separator: "\n")
    static let reply = (1...80).map { "Paragraph \($0) of the answer, long enough to push the message up and out of view." }
        .joined(separator: "\n\n")
    static let first = "Paragraph 1 of the answer, long enough to push the message up and out of view."

    override class var tags: Set<Tag> { [.chat] }
    override class var script: CLIScript { CLIScript(turns: [CLIScript.reply(reply)]) }

    override func steps() -> [any Step] {
        let row = Locator.userMessage(1)
        let pinned = Self.pinned()
        return super.steps() + [
            Send(Self.prompt), TurnFinished(1), WaitIdle(),
            Scroll(row, to: .top),
            WaitForElement(row.action(.toggle)),
            Expect("the message closed: no text view of its own") { story in Self.opened(row, story) == nil },
            Note("closed", row),
            Click(row.action(.toggle)),
            WaitForElement(row.action(.open)),
            ExpectOpened(name: "closed", box: row, text: row.action(.open)),
            Wheel(row.action(.open), by: 120),
            Expect("the text to scroll inside the box", found: { story in Self.inner(row, story).map { "offset \($0)" } }) { story in
                (Self.inner(row, story) ?? 0) > 0
            },
            Key(.cmd("a")),
            CopySelection(Self.prompt),
            Snapshot("long-message-opened"),
            Key(.escape),
            ExpectElement(row.action(.open), .absent),
            ExpectPlace(name: "closed", box: row),
            ClickText(Spot.message(1, at: Self.prompt, "Line 3")),
            WaitForElement(row.action(.open)),
            ClickText(Spot.answer(1, [0], at: Self.first, "answer")),
            ExpectElement(row.action(.open), .absent),
            ExpectPlace(name: "closed", box: row),
            Scroll(.answer(turn: 1), to: .by(500)), WaitIdle(), Scroll(.answer(turn: 1), to: .by(500)), WaitIdle(),
            WaitForElement(pinned),
            Note("pinned", pinned),
            Press(pinned),
            WaitForElement(pinned.action(.open)),
            ExpectOpened(name: "pinned", box: pinned, text: pinned.action(.open)),
            Wheel(pinned.action(.open), by: 120),
            Expect("the pinned text to scroll inside the box") { story in (Self.inner(pinned, story) ?? 0) > 0 },
            Key(.cmd("a")),
            CopySelection(Self.prompt),
            Snapshot("long-message-pinned-opened"),
            Key(.escape),
            ExpectElement(pinned.action(.open), .absent),
            ExpectPlace(name: "pinned", box: pinned),
        ]
    }

    @MainActor static func pinned() -> Locator {
        Locator("message 1 pinned", key: { app in
            guard let message = app.chat?.storyTranscript.entries.first(where: { $0.kind == .user }) else {
                return .failure(LocatorMiss("message 1 pinned: no message yet", pending: true))
            }
            return .success(StoryID.Transcript.pinned(message.id))
        })
    }

    @MainActor static func opened(_ box: Locator, _ story: StoryContext) -> StoryElement? {
        guard case .found(let element) = box.action(.open).resolve(story.app) else { return nil }
        return element
    }

    @MainActor static func inner(_ box: Locator, _ story: StoryContext) -> CGFloat? {
        guard let scroll = opened(box, story).flatMap({ scrollView($0.view) }), let document = scroll.documentView else { return nil }
        return scroll.contentView.bounds.minY - document.frame.minY
    }

    @MainActor static var cap: CGFloat { NSLayoutManager().defaultLineHeight(for: .systemFont(ofSize: 13)) * 20 }

    @MainActor static func scrollView(_ view: NSView?) -> NSScrollView? {
        var view = view
        while let v = view {
            if let scroll = v as? NSScrollView { return scroll }
            view = v.superview
        }
        return nil
    }

    final class Places { var places: [String: (height: CGFloat, offset: CGFloat)] = [:] }

    @MainActor static func place(_ story: StoryContext, _ box: Locator) throws -> (height: CGFloat, offset: CGFloat) {
        guard case .found(let element) = box.resolve(story.app), let frame = element.frame,
            let offset = scrollView(element.registeredView)?.contentView.bounds.origin.y
        else { throw StoryFailure.other("\(box) isn't on screen") }
        return (frame.height, offset)
    }
}

private struct Note: Step {
    let name: String
    let box: Locator
    init(_ name: String, _ box: Locator) {
        self.name = name
        self.box = box
    }
    var label: String { "Note \(box)'s height and the transcript's place as “\(name)”" }

    func run(_ story: StoryContext) async throws {
        _ = try await story.element(box)
        try await WaitIdle().run(story)
        story.stash(LongMessageOpens.Places.self) { .init() }.places[name] = try LongMessageOpens.place(story, box)
    }
}

private struct ExpectOpened: Step {
    let name: String
    let box: Locator
    let text: Locator
    var label: String { "Expect \(box) taller, capped, with the transcript where it was" }

    func run(_ story: StoryContext) async throws {
        guard let closed = story.stash(LongMessageOpens.Places.self, make: { .init() }).places[name] else { throw StoryFailure.other("nothing noted as \(name)") }
        let cap = LongMessageOpens.cap
        var seen = (height: CGFloat(0), offset: CGFloat(0), text: CGFloat(0))
        do {
            try await story.until("the box opened") {
                let now = try LongMessageOpens.place(story, box)
                guard case .found(let element) = text.resolve(story.app), let frame = element.frame else { return false }
                seen = (now.height, now.offset, frame.height)
                return now.height > closed.height + 40 && frame.height <= cap + 1 && frame.height > cap - 1
                    && abs(now.offset - closed.offset) <= 1
            }
        } catch StoryFailure.timedOut {
            throw StoryFailure.expectation(
                "the box taller than \(Int(closed.height)) with its text capped at \(Int(cap)) and the transcript at \(closed.offset) "
                    + "(found box \(Int(seen.height)), text \(Int(seen.text)), offset \(seen.offset))")
        }
    }
}

private struct ExpectPlace: Step {
    let name: String
    let box: Locator
    var label: String { "Expect \(box) as it was noted “\(name)”" }

    func run(_ story: StoryContext) async throws {
        guard let closed = story.stash(LongMessageOpens.Places.self, make: { .init() }).places[name] else { throw StoryFailure.other("nothing noted as \(name)") }
        var seen = closed
        do {
            try await story.until("the box back as it was") {
                seen = try LongMessageOpens.place(story, box)
                return abs(seen.height - closed.height) <= 1 && abs(seen.offset - closed.offset) <= 1
            }
        } catch StoryFailure.timedOut {
            throw StoryFailure.expectation("height \(closed.height) at offset \(closed.offset) (found \(seen.height) at \(seen.offset))")
        }
    }
}


final class LongMessageJumpToEnd: ChatStoryline {
    override class var tags: Set<Tag> { [.chat] }
    override class var script: CLIScript { CLIScript(turns: [CLIScript.reply(LongMessageOpens.reply)]) }

    override func steps() -> [any Step] {
        let row = Locator.userMessage(1)
        return super.steps() + [
            Send(LongMessageOpens.prompt), TurnFinished(1), WaitIdle(),
            Scroll(row, to: .top),
            WaitForElement(row.action(.toggle)),
            Click(row.action(.toggle)),
            WaitForElement(row.action(.open)),
            Wheel(row.action(.open), by: 120),
            Key(.cmd("a")),
            CopySelection(LongMessageOpens.prompt),
            Key(.escape),
            ExpectElement(row.action(.open), .absent),
            ClickText(Spot.message(1, at: LongMessageOpens.prompt, "Line 3")),
            WaitForElement(row.action(.open)),
            ClickText(Spot.answer(1, [0], at: LongMessageOpens.first, "answer")),
            ExpectElement(row.action(.open), .absent),
            WaitIdle(),
            Scroll(.answer(turn: 1), to: .bottom), WaitIdle(),
            Snapshot("long-message-jumped"),
            ExpectDrawnAtEnd(),
        ]
    }
}

private struct ExpectDrawnAtEnd: Step {
    var label: String { "Expect the transcript's end drawn" }

    func run(_ story: StoryContext) async throws {
        var seen = "no scroll view"
        let transcript = try story.activeChat().storyTranscript
        do {
            try await story.until("the end drawn", timeout: .seconds(4)) {
                guard let scroll = transcript.scrollView, scroll.window != nil, let document = scroll.documentView else { return false }
                let visible = document.convert(scroll.contentView.bounds, from: scroll.contentView)
                let drawn = Self.drawn(document, in: visible)
                seen = "document \(Int(document.frame.height)), visible \(Int(visible.minY))–\(Int(visible.maxY)), \(drawn) layers drawn"
                return document.bounds.intersects(visible) && visible.maxY >= document.bounds.maxY - 60 && drawn > 0
            }
        } catch StoryFailure.timedOut {
            throw StoryFailure.expectation("rows drawn at the end (found \(seen))")
        }
    }

    @MainActor static func drawn(_ document: NSView, in visible: CGRect) -> Int {
        guard let root = document.layer else { return 0 }
        var count = 0
        func walk(_ layer: CALayer, depth: Int) {
            for sub in layer.sublayers ?? [] where !sub.isHidden && sub.opacity > 0 {
                let frame = sub.convert(sub.bounds, to: root)
                guard frame.intersects(visible) else { continue }
                if sub.contents != nil { count += 1 }
                if depth < 6 { walk(sub, depth: depth + 1) }
            }
        }
        walk(root, depth: 0)
        return count
    }
}


final class BlankTranscriptRebuilt: ChatStoryline {
    override class var tags: Set<Tag> { [.chat] }
    override class var script: CLIScript { CLIScript(turns: [CLIScript.reply(LongMessageOpens.reply)]) }

    override func steps() -> [any Step] {
        super.steps() + [
            Send("A long answer"), TurnFinished(1), WaitIdle(),
            RebuildAndExpect(atEnd: true),
            Scroll(.userMessage(1), to: .top), WaitIdle(),
            RebuildAndExpect(atEnd: false),
        ]
    }
}

private struct RebuildAndExpect: Step {
    let atEnd: Bool
    var label: String { "Build the scroll view again, \(atEnd ? "at the end" : "above it")" }

    func run(_ story: StoryContext) async throws {
        let transcript = try story.activeChat().storyTranscript
        guard let old = transcript.scrollView else { throw StoryFailure.other("no scroll view known before the rebuild") }
        let before = old.contentView.bounds.minY
        transcript.rebuildScrollView()
        var seen = "the old scroll view"
        do {
            try await story.until("the rebuilt view drawn", timeout: .seconds(3)) {
                guard let scroll = transcript.scrollView, scroll !== old, scroll.window != nil, let document = scroll.documentView else {
                    seen = transcript.scrollView == nil ? "no scroll view known" : "the old scroll view"
                    return false
                }
                let visible = document.convert(scroll.contentView.bounds, from: scroll.contentView)
                let drawn = ExpectDrawnAtEnd.drawn(document, in: visible)
                seen = "document \(Int(document.frame.height)), visible \(Int(visible.minY))–\(Int(visible.maxY)), \(drawn) layers, was \(Int(before))"
                guard drawn > 0 else { return false }
                guard let responder = transcript.selectionResponder, responder.window != nil, responder.isDescendant(of: scroll) else {
                    seen += transcript.selectionResponder == nil ? ", no selection view" : ", the selection's view not in it"
                    return false
                }
                let end = visible.maxY >= document.bounds.maxY - 60
                return atEnd ? end : !end && abs(visible.minY - before) < 200
            }
        } catch StoryFailure.timedOut {
            throw StoryFailure.expectation("the rebuilt scroll view drawn \(atEnd ? "at the end" : "where it was") (found \(seen))")
        }
    }
}

class FoldShrinks: ChatStoryline {
    override class var isFamily: Bool { self == FoldShrinks.self }
    override class var tags: Set<Tag> { [.chat] }
    static let answer = "The work is done:\n\n- the first part\n- the second part\n- the third part\n- the fourth part\n\nThat is all."
    override class var script: CLIScript {
        let work: [Beat] = (1...30).map { .tool(name: "Bash", detail: "step \($0)", output: "line one\nline two\nline three") }
        return CLIScript(turns: [[.startTurn] + work + [.stream(.answer, answer), .wait(.release), .finishTurn(.completed)]])
    }

    static func workShown() -> Expect {
        Expect("the work's rows shown, taller than the view", found: { story in
            guard let transcript = try? story.activeChat().storyTranscript else { return nil }
            let tools = transcript.entries.filter { $0.kind == .tool }
            let scroll = transcript.scrollView
            return "\(tools.filter { transcript.isBuilt($0.id) }.count) of \(tools.count) tool rows, document \(scroll?.documentView?.frame.height ?? 0), view \(scroll?.contentView.bounds.height ?? 0)"
        }) { story in
            let transcript = try story.activeChat().storyTranscript
            guard let scroll = transcript.scrollView, let document = scroll.documentView else { return false }
            return transcript.entries.filter { $0.kind == .tool }.allSatisfy { transcript.isBuilt($0.id) }
                && document.frame.height > scroll.contentView.bounds.height * 1.5
        }
    }

    static let earlier = 4

    var before: [any Step] { [] }
    var after: [any Step] { [ExpectRowsEnd()] }

    override func steps() -> [any Step] {
        super.steps() + [
            ReplayTurns((1...Self.earlier).map { ("Earlier \($0)", PressesOutsideText.long($0)) }),
            Send("Do the work"),
            Expect("the answer in, the work above it") { story in
                try story.activeChat().storyTranscript.entries.contains { $0.kind == .answer && $0.text == Self.answer }
            },
            WaitIdle(),
            Self.workShown(),
        ] + before + [Snapshot("before-release"), Release(), TurnFinished(1), Snapshot("after-finish")] + after
    }
}

final class FoldAtEndDrawn: FoldShrinks {
    override var before: [any Step] { [AfterGlide(after: true), Scroll(.answer(turn: Self.earlier + 1), to: .bottom), WaitIdle()] }
}

final class FoldInGlideDrawn: FoldShrinks {
    override var before: [any Step] { [AfterGlide(after: false)] }
}

final class FoldKeepsAnswer: FoldShrinks {
    override var before: [any Step] { [Scroll(.answer(turn: Self.earlier + 1), to: .bottom), Scroll(.answer(turn: Self.earlier + 1), to: .by(-120)), WaitIdle(), AnswerHeld(note: true)] }
    override var after: [any Step] { [AnswerHeld(note: false)] }
}

private struct ExpectRowsEnd: Step {
    var label: String { "Expect the view on the rows' end, nothing blank under them" }

    func run(_ story: StoryContext) async throws {
        let chat = try story.activeChat()
        guard let answer = chat.storyTranscript.entries.last(where: { $0.kind == .answer }) else { throw StoryFailure.modelMissing("the answer") }
        var seen = "no scroll view"
        let check = { @MainActor () -> Bool in
            guard let scroll = chat.storyTranscript.scrollView, let document = scroll.documentView else { return false }
            let visible = document.convert(scroll.contentView.bounds, from: scroll.contentView)
            seen = "document \(Int(document.frame.height)), visible \(Int(visible.minY))–\(Int(visible.maxY))"
            guard let row = StoryElement(StoryID.Transcript.answer(answer.id))?.registeredView, row.window != nil else {
                seen += ", the answer not built"
                return false
            }
            let bottom = row.convert(row.bounds, to: document).maxY
            let drawn = ExpectDrawnAtEnd.drawn(document, in: visible)
            seen += ", the answer ends at \(Int(bottom)), \(drawn) layers drawn"
            return bottom <= visible.maxY + 1 && visible.maxY - bottom <= 90 && drawn > 0
        }
        do {
            try await story.until("the view on the rows' end", timeout: .seconds(1)) { check() }
            try await story.idle()
            guard check() else { throw StoryFailure.timedOut("") }
        } catch StoryFailure.timedOut {
            throw StoryFailure.expectation("the view's bottom on the rows' end (found \(seen))")
        }
    }
}

private struct AfterGlide: Step {
    let after: Bool
    var label: String { after ? "Wait for the send's glide to end" : "Expect the send's glide still under way" }

    func run(_ story: StoryContext) async throws {
        let transcript = try story.activeChat().storyTranscript
        guard let sent = transcript.sentAt else { throw StoryFailure.modelMissing("the send") }
        if after {
            try await story.until("two seconds after the send", timeout: .seconds(3)) { Date() >= sent + 2.05 }
        } else if Date() >= sent + 1.5 {
            throw StoryFailure.other("the turn took \(Date().timeIntervalSince(sent)) s to reach its answer: no glide left")
        }
    }
}

private struct AnswerHeld: Step {
    let note: Bool
    var label: String { note ? "Note the answer's top" : "Expect the answer's top where it was" }

    final class Noted { var top: CGFloat? }

    func run(_ story: StoryContext) async throws {
        let chat = try story.activeChat()
        guard let answer = chat.storyTranscript.entries.last(where: { $0.kind == .answer }) else { throw StoryFailure.modelMissing("the answer") }
        let top = { @MainActor () -> CGFloat? in chat.storyTranscript.textPoint(answer.id, [0], offset: 0)?.y }
        let noted = story.stash(Noted.self) { .init() }
        if note {
            noted.top = try await story.wait("the answer on screen") { top() }
            return
        }
        guard let was = noted.top else { throw StoryFailure.other("no answer top noted") }
        try await story.idle()
        var seen: CGFloat?
        do {
            try await story.until("the answer back where it was", timeout: .seconds(1)) {
                seen = top()
                return seen.map { abs($0 - was) <= 2 } ?? false
            }
            try await story.idle()
            seen = top()
            guard let now = seen, abs(now - was) <= 2 else { throw StoryFailure.timedOut("") }
        } catch StoryFailure.timedOut {
            throw StoryFailure.expectation("the answer's top at \(was) (found \(seen.map { "\($0)" } ?? "none"))")
        }
    }
}
