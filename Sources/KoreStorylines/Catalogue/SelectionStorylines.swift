import AppKit
import KoreUI

final class SelectAcrossTurns: ChatStoryline {
    static let first = """
        ## Plan

        First we read the **config** file and check `port` values before anything else runs.

        - one item
        - and `another`
        """
    static let second = """
        Here is the code:

        ```swift
        let answer = 42
        let question = answer / 6
        ```

        That's all.
        """
    static func expected(_ agent: String) -> String {
        """
        \(agent):
        check `port` values before anything else runs.

        - one item
        - and `another`

        You:
        Tell me more

        \(agent):
        Here is the code:

        let answer = 42
        let question =\u{20}
        """
    }

    override class var tags: Set<Tag> { [.chat, .gate] }
    override class var script: CLIScript {
        CLIScript(turns: [CLIScript.reply(first), CLIScript.reply(second), CLIScript.reply("A third answer, streamed in while the selection stays.")])
    }

    override func steps() -> [any Step] {
        let from = Spot.answer(1, [1], at: "First we read the config file and check port values before anything else runs.", "check")
        let to = Spot.answer(2, [1], at: "let answer = 42\nlet question = answer / 6", "answer / 6")
        return super.steps() + [
            Send("Make a plan"), TurnFinished(1),
            Send("Tell me more"), TurnFinished(2),
            DragSelect(from: from, to: to),
            Snapshot("selected"),
            Expect("both answers draw their part of the selection") { story in
                let t = try story.activeChat().storyTranscript
                let (a, b) = (try Spot.answer(1).entry(story), try Spot.answer(2).entry(story))
                return t.highlightRects(a) > 0 && t.highlightRects(b) > 0
            },
            Expect("the transcript to hold focus") { try $0.activeChat().storyTranscript.selectionFocused },
            CopySelection(agent: Self.expected),
            Send("And a third"), TurnFinished(3), WaitIdle(),
            Expect("the selection unchanged by the third turn", found: { try? $0.activeChat().storyTranscript.selectionMarkdown }) {
                let t = try $0.activeChat().storyTranscript
                return t.selectionMarkdown == Self.expected(t.agentName)
            },
        ]
    }
}

final class SelectWordsAndParagraphs: ChatStoryline {
    static let reply = """
        Some **bold** words and `code` here.

        A second paragraph that follows the first one.
        """
    static let first = "Some bold words and code here."
    static let second = "A second paragraph that follows the first one."

    override class var tags: Set<Tag> { [.chat, .gate] }
    override class var script: CLIScript { CLIScript(turns: [CLIScript.reply(reply)]) }

    override func steps() -> [any Step] {
        super.steps() + [
            Send("Write two paragraphs"), TurnFinished(1),
            ClickText(.answer(1, [0], at: Self.first, "old"), count: 2),
            CopySelection("bold"),
            ClickText(.answer(1, [0], at: Self.first, "words"), count: 3),
            CopySelection("Some bold words and code here."),
            DragSelect(from: .answer(1, [0], at: Self.first, "ords"), to: .answer(1, [1], at: Self.second, "aragraph"), clicks: 2),
            CopySelection("words and `code` here.\n\nA second paragraph"),
            Key(.escape),
            Expect("Escape to let the selection go") { try !$0.activeChat().storyTranscript.hasSelection },
        ]
    }
}

final class TableCopy: ChatStoryline {
    static let reply = """
        Totals so far:

        | Name | Qty |
        |---|--:|
        | alpha | 3 |
        | [beta](https://example.com/beta) | 12 |

        Done counting.
        """
    static let markdown = "| Name | Qty |\n|---|--:|\n| alpha | 3 |\n| [beta](https://example.com/beta) | 12 |"
    static let button = "| Name | Qty |\n|---|---|\n| alpha | 3 |\n| [beta](https://example.com/beta) | 12 |"
    static let html = "<meta charset=\"utf-8\"><table><thead><tr><th>Name</th><th>Qty</th></tr></thead><tbody>"
        + "<tr><td>alpha</td><td>3</td></tr><tr><td><a href=\"https://example.com/beta\">beta</a></td><td>12</td></tr></tbody></table>"
    static let cells = "<meta charset=\"utf-8\"><table><thead><tr><th>Name</th><th>Qty</th></tr></thead><tbody>"
        + "<tr><td><a href=\"https://example.com/beta\">beta</a></td><td>12</td></tr></tbody></table>"
    @MainActor static var copiedHTML: String? { TranscriptSelection.pasteboard.string(forType: .html) }
    static let table = StoryID.Transcript.table([1])
    nonisolated(unsafe) static var resting: CGFloat = 0

    override class var tags: Set<Tag> { [.chat] }
    override class var script: CLIScript { CLIScript(turns: [CLIScript.reply(reply)]) }

    override func steps() -> [any Step] {
        super.steps() + [
            Send("Count them"), TurnFinished(1), WaitIdle(),
            DragSelect(from: .answer(1, [0], at: "Totals so far:", "so far"), to: .answer(1, [2], at: "Done counting.", " counting")),
            CopySelection("so far:\n\n" + Self.markdown + "\n\nDone"),
            Expect("no table HTML for a selection beyond the table", found: { _ in Self.copiedHTML }) { _ in Self.copiedHTML == nil },
            Key(.escape),
            WaitForElement(.id(Self.table)),
            Expect("the table at rest, Copy not shown") { _ in
                guard let table = StoryRegistry.entry(Self.table.raw)?.frame, StoryRegistry.entry(Self.table.part(.copy).raw) == nil else { return false }
                Self.resting = table.height
                return true
            },
            Press(.id(Self.table.part(.hover))),
            Expect("Copy beside the table's top-right corner, outside it, the table no taller") { _ in
                guard let table = StoryRegistry.entry(Self.table.raw)?.frame, let copy = StoryRegistry.entry(Self.table.part(.copy).raw)?.frame
                else { return false }
                return abs(table.height - Self.resting) < 0.5 && copy.minX >= table.maxX - 0.5 && copy.minX < table.maxX + 4
                    && abs(copy.maxY - table.maxY) < 0.5
            },
            Snapshot("table-copy"),
            Do("clear the pasteboard") { _ in StoryTranscript.clearCopied() },
            Click(.id(Self.table.part(.copy))),
            Expect("Copy to take the whole table as Markdown with its link, and as an HTML table", found: { _ in
                "\(StoryTranscript.copied.debugDescription) html \(Self.copiedHTML.debugDescription)"
            }) { _ in
                StoryTranscript.copied == Self.button && Self.copiedHTML == Self.html
            },
            DragSelect(from: .answer(1, [1, 2, 0], at: "beta", "beta"), to: .answer(1, [1, 2, 1], at: "12", "12").shifted(2)),
            CopySelection("| Name | Qty |\n|---|---|\n| [beta](https://example.com/beta) | 12 |"),
            Expect("the cells as an HTML table too", found: { _ in Self.copiedHTML }) { _ in Self.copiedHTML == Self.cells },
            ClickText(.answer(1, [1, 2, 0], at: "beta", "beta"), count: 2),
            CopySelection("beta"),
            Expect("one cell's text alone, no HTML", found: { _ in Self.copiedHTML }) { _ in Self.copiedHTML == nil },
        ]
    }
}

final class ShiftClickExtends: ChatStoryline {
    static let first = "The first answer has a sentence to start in."
    static let second = "The second answer has one to end in."

    override class var tags: Set<Tag> { [.chat, .gate] }
    override class var script: CLIScript { CLIScript(turns: [CLIScript.reply(first), CLIScript.reply(second)]) }

    override func steps() -> [any Step] {
        super.steps() + [
            Send("One"), TurnFinished(1), Send("Two"), TurnFinished(2),
            ClickText(.answer(1, [0], at: Self.first, "sentence")),
            Expect("a click to select nothing yet") { try !$0.activeChat().storyTranscript.hasSelection },
            ClickText(.answer(2, [0], at: Self.second, " to end"), shift: true),
            CopySelection(agent: { "\($0):\nsentence to start in.\n\nYou:\nTwo\n\n\($0):\nThe second answer has one" }),
        ]
    }
}

final class SelectAllLongChat: ChatStoryline {
    static let turns = 13
    static func answer(_ n: Int) -> String { "Answer \(n): a paragraph with **bold** and `code`.\n\n- point one of \(n)\n- point two of \(n)" }
    static func paragraph(_ n: Int) -> String { "Answer \(n): a paragraph with bold and code." }

    override class var tags: Set<Tag> { [.chat] }

    static func whole(_ range: ClosedRange<Int>, _ agent: String) -> String {
        range.map { "You:\nQuestion \($0)\n\n\(agent):\n" + answer($0) }
            .joined(separator: "\n\n")
    }

    override func steps() -> [any Step] {
        super.steps() + [
            ReplayTurns((1...Self.turns).map { ("Question \($0)", Self.answer($0)) }),
            Expect("only the last ten turns shown") { story in
                let t = try story.activeChat().storyTranscript
                return try !t.isBuilt(Spot.answer(1).entry(story)) && t.isBuilt(Spot.answer(Self.turns).entry(story))
            },
            ClickText(.answer(Self.turns, [0], at: Self.paragraph(Self.turns), "paragraph")),
            Remember("work before ⌘A") { try $0.activeChat().storyTranscript.selectionWork.laidOut },
            Key(KeyChord(.character("a"), .command)),
            Expect("the rows on screen to draw the selection") { story in
                let t = try story.activeChat().storyTranscript
                let (a, b) = (try Spot.answer(Self.turns).entry(story), try Spot.answer(Self.turns - 1).entry(story))
                return t.highlightRects(a) > 0 && t.highlightRects(b) > 0
            },
            Expect("⌘A to lay out no text again (each is selected whole)", found: { story in
                (try? story.activeChat().storyTranscript.selectionWork.laidOut).map { "\($0) laid out" }
            }) { story in
                try story.activeChat().storyTranscript.selectionWork.laidOut == Remember.value(story, "work before ⌘A")
            },
            CopySelection(agent: { Self.whole((Self.turns - 9)...Self.turns, $0) }),
            Scroll(.answer(turn: Self.turns), to: .top),
            Expect("the earlier turns loaded") { story in try story.activeChat().storyTranscript.isBuilt(try Spot.answer(1).entry(story)) },
            ClickText(.answer(1, [0], at: Self.paragraph(1), "paragraph")),
            Key(KeyChord(.character("a"), .command)),
            CopySelection(agent: { Self.whole(1...Self.turns, $0) }),
            DragSelect(from: .answer(1, [0], at: Self.paragraph(1), "with"), to: .answer(2, [0], at: Self.paragraph(2), "with")),
            Scroll(.answer(turn: 2), to: .bottom),
            Scroll(.answer(turn: Self.turns), to: .top),
            Expect("the selection kept while its rows scrolled away and back", found: { story in
                guard let t = try? story.activeChat().storyTranscript, let id = try? Spot.answer(1).entry(story) else { return nil }
                return "\(t.selectionMarkdown.prefix(60)) rects \(t.highlightRects(id))"
            }) { story in
                let t = try story.activeChat().storyTranscript
                let first = try Spot.answer(1).entry(story)
                return t.selectionMarkdown.hasPrefix("\(t.agentName):\nwith **bold**") && t.highlightRects(first) > 0
            },
            Scroll(.answer(turn: Self.turns), to: .bottom),
            DragPastTop(from: .answer(Self.turns, [0], at: Self.paragraph(Self.turns), "paragraph")),
        ]
    }
}

struct ReplayTurns: Step {
    let turns: [(message: String, answer: String)]
    init(_ turns: [(String, String)]) { self.turns = turns.map { (message: $0.0, answer: $0.1) } }
    var label: String { "Load \(turns.count) past turns" }

    func run(_ story: StoryContext) async throws {
        try story.activeChat().storyTranscript.replay(turns)
        try await story.until("the last turn's answer shown") {
            let t = try story.activeChat().storyTranscript
            return t.isBuilt(try Spot.answer(turns.count).entry(story))
        }
        try await WaitIdle().run(story)
    }
}

final class SelectAcrossTools: ChatStoryline {
    static let before = "Let me look at the folder."
    static let after = "There are two files."
    static let next = "Anything else is up to you."

    override class var tags: Set<Tag> { [.chat] }
    override class var script: CLIScript {
        CLIScript(turns: [
            [.startTurn, .stream(.answer, before), .tool(name: "Bash", detail: "ls", output: "a.txt\nb.txt"), .stream(.answer, after), .finishTurn(.completed)],
            CLIScript.reply(next),
        ])
    }

    override func steps() -> [any Step] {
        super.steps() + [
            Send("What's here?"), TurnFinished(1), Send("Thanks"), TurnFinished(2),
            DragSelect(from: .lastAnswer(1, [0], at: Self.after, "two"), to: .answer(2, [0], at: Self.next, " is up")),
            CopySelection(agent: { "\($0):\ntwo files.\n\nYou:\nThanks\n\n\($0):\nAnything else" }),
            DragSelect(from: .message(1, at: "What's here?", "here"), to: .lastAnswer(1, [0], at: Self.after, " files")),
            CopySelection(agent: { "You:\nhere?\n\n\($0):\n" + Self.before + "\n\nThere are two" }),
            Press(.fold(turn: 1)),
            Press(Locator.tool("Bash").action(.toggle)),
            WaitForElement(Locator.tool("Bash").action(.open)),
            DragSelect(from: .firstAnswer(1, [0], at: Self.before, "the folder"), to: .lastAnswer(1, [0], at: Self.after, " files")),
            ExpectElement(Locator.tool("Bash").action(.open), .absent),
            CopySelection("the folder.\n\nBash ls\n\nThere are two"),
        ]
    }
}

final class PressesOutsideText: ChatStoryline {
    static func long(_ n: Int, lines: Int = 25) -> String {
        (1...lines).map { "Line \($0) of answer \(n), long enough to wrap in a narrow column and fill the transcript." }.joined(separator: "\n\n")
    }
    static let link = "See [the guide](https://example.com/guide) for more."

    override class var tags: Set<Tag> { [.chat] }

    override func steps() -> [any Step] {
        super.steps() + [
            ReplayTurns([("Long one", Self.long(1) + "\n\n" + Self.link), ("Long two", Self.long(2))]),
            DragFromElement(.id(StoryID.Composer.field), up: 300),
            Expect("a drag from the composer to select nothing") { try !$0.activeChat().storyTranscript.hasSelection },
            ClickText(.answer(1, [25], at: "See the guide for more.", "guide")),
            Expect("the link's click to open it (noted, not opened, under storylines)") { _ in
                StoryTranscript.openedLinks.last?.absoluteString == "https://example.com/guide"
            },
            DragSelect(from: .answer(1, [25], at: "See the guide for more.", "See"), to: .answer(1, [25], at: "See the guide for more.", " for")),
            Expect("a selection") { try $0.activeChat().storyTranscript.hasSelection },
            ClickBeside(.answer(1, [25], at: "See the guide for more.", "See")),
            Expect("a click away from text to let it go") { try !$0.activeChat().storyTranscript.hasSelection },
        ]
    }
}

final class ChatFileLink: ChatStoryline {
    static let page = "site/index.html"
    static let shown = "Open the page or the docs."
    static let docs = "https://example.com/docs"

    @MainActor private static var notedBefore = 0
    override class var tags: Set<Tag> { [.chat] }

    override func steps() -> [any Step] {
        [
            WriteFiles([(Self.page, "<!doctype html><title>Page</title><p>Hello from the page.</p>")]),
            UseFolderScript { folder in
                let file = folder.appendingPathComponent(Self.page).absoluteString
                return CLIScript(turns: [CLIScript.reply("Open [the page](\(file)) or [the docs](\(Self.docs)).")])
            },
            OpenFolder(),
            StartChat(),
            Send("Where is the page?"),
            TurnFinished(1),
            Do("count the links noted so far") { _ in Self.notedBefore = StoryTranscript.openedLinks.count },
            ClickText(.answer(1, [0], at: Self.shown, "docs")),
            Expect("the web link noted for the system once, not opened in Kore") { _ in
                StoryTranscript.openedLinks.dropFirst(Self.notedBefore).map(\.absoluteString) == [Self.docs]
                    && !StoryTranscript.linksOpenedInKore.contains { $0.absoluteString == Self.docs }
            },
            Expect.fileTabs("no file tab for it") { $0.isEmpty },
            ClickText(.answer(1, [0], at: Self.shown, "page")),
            Expect.fileTabs("the page in a preview tab") { $0 == [StoryFileTab(path: Self.page, preview: true, active: true)] },
            Expect("the page in the web renderer", found: { $0.app.workspace?.storyActiveRenderer ?? "no renderer" }) {
                $0.app.workspace?.storyActiveRenderer == "html"
            },
            Expect("the click opened in Kore, with nothing for the system") { _ in
                guard let link = StoryTranscript.openedLinks.last, link.isFileURL else { return false }
                return StoryTranscript.linksOpenedInKore.last == link && link.path(percentEncoded: false).hasSuffix(Self.page)
            },
        ]
    }
}

final class SelectCodeLineInBullet: ChatStoryline {
    static let path = "file:///Users/soumil/Code/Projects/kore/z-docs/design/chat-handoff.html"
    static let reply = "- The design doc is here: [chat-handoff.html](\(path))  \n  `\(path)`"
    static let shown = "The design doc is here: chat-handoff.html\n" + path
    static let item = [0, 0, 0]

    override class var tags: Set<Tag> { [.chat] }
    override class var script: CLIScript { CLIScript(turns: [CLIScript.reply(reply)]) }

    override func steps() -> [any Step] {
        let code = Spot.answer(1, Self.item, at: Self.shown, "file:")
        let last = code.shifted(Self.path.utf16.count - 1)
        let line = { (name: String) -> [any Step] in
            [
                DragSelect(from: code, to: last, past: CGVector(dx: 60, dy: 0)),
                Snapshot(name),
                Self.onlyGlyphs("the code line's highlight on its glyphs only"),
                CopySelection(Self.path),
            ]
        }
        return super.steps() + [
            Send("Where is the design doc?"), TurnFinished(1),
            Key(KeyChord(.character("="), .command)), WaitIdle(),
        ] + line("code-line-wide") + [
            ClickText(.answer(1, Self.item, at: Self.shown, "soumil"), count: 2),
            Self.onlyGlyphs("a double-click's word highlighted on its glyphs only"),
            CopySelection("soumil"),
            ClickText(.answer(1, Self.item, at: Self.shown, "Projects"), count: 3),
            Self.onlyGlyphs("a triple-click's line highlighted on its glyphs only"),
            CopySelection(Self.path),
            DragSelect(from: .answer(1, Self.item, at: Self.shown, "design doc"), to: last, past: CGVector(dx: 60, dy: 0)),
            Snapshot("both-lines-wide"),
            Self.onlyGlyphs("both lines highlighted on their glyphs only"),
            CopySelection("design doc is here: chat-handoff.html\n\(Self.path)"),
            SizeWindow(width: 620), WaitIdle(),
        ] + line("code-line-narrow") + [
            Key(KeyChord(.character("0"), .command)), WaitIdle(),
        ]
    }

    static func onlyGlyphs(_ what: String) -> Expect {
        Expect(what, found: { story in
            guard let t = try? story.activeChat().storyTranscript, let id = try? Spot.answer(1).entry(story) else { return nil }
            return t.highlightDescription(id)
        }) { story in
            let t = try story.activeChat().storyTranscript
            let id = try Spot.answer(1).entry(story)
            return t.highlightRects(id) > 0 && t.strayHighlights(id).isEmpty
        }
    }
}

final class SelectCodeInNumberedPoint: ChatStoryline {
    static let command = "curl -fsSL https://example.com/install.sh | bash"
    static let reply = "1. **Install the CLI**: run `\(command)` once.\n2. Then sign in."
    static let point = "Install the CLI: run \(command) once."
    static let next = "Then sign in."

    override class var tags: Set<Tag> { [.chat, .gate] }
    override class var script: CLIScript { CLIScript(turns: [CLIScript.reply(reply)]) }

    override func steps() -> [any Step] {
        super.steps() + [
            Send("How do I install it?"), TurnFinished(1),
            DragSelect(from: .answer(1, [0, 0, 0], at: Self.point, "curl"), to: .answer(1, [0, 0, 0], at: Self.point, " once")),
            Snapshot("command-selected"),
            CopySelection(Self.command),
            ClickText(.answer(1, [0, 0, 0], at: Self.point, "CLI"), count: 3),
            CopySelection(Self.point),
            DragSelect(from: .answer(1, [0, 0, 0], at: Self.point, "the CLI"), to: .answer(1, [0, 1, 0], at: Self.next, " sign")),
            CopySelection("1. **the CLI**: run `\(Self.command)` once.\n2. Then"),
        ]
    }
}

struct SizeWindow: Step {
    let width: CGFloat
    var label: String { "Size the window \(Int(width)) pt wide" }

    func run(_ story: StoryContext) async throws {
        guard let window = story.window, let content = window.contentView else { throw StoryFailure.other("no window") }
        window.setContentSize(CGSize(width: width, height: content.bounds.height))
    }
}

struct UseFolderScript: Step {
    let make: @MainActor (URL) -> CLIScript
    var label: String { "Use a script for the folder" }

    func run(_ story: StoryContext) async throws {
        try await UseScript(make(story.folder)).run(story)
    }
}

struct Spot: CustomStringConvertible {
    enum Row { case answer(Int), firstAnswer(Int), message(Int), tool(String) }
    let row: Row
    let path: [Int]
    let offset: Int

    static func answer(_ turn: Int, _ path: [Int] = [0], at shown: String = "", _ word: String = "") -> Spot {
        Spot(row: .answer(turn), path: path, offset: utf16(shown, word))
    }
    static func lastAnswer(_ turn: Int, _ path: [Int], at shown: String, _ word: String) -> Spot { answer(turn, path, at: shown, word) }
    static func firstAnswer(_ turn: Int, _ path: [Int], at shown: String, _ word: String) -> Spot {
        Spot(row: .firstAnswer(turn), path: path, offset: utf16(shown, word))
    }
    static func message(_ n: Int, at shown: String, _ word: String) -> Spot { Spot(row: .message(n), path: [0], offset: utf16(shown, word)) }
    static func tool(_ name: String, _ path: [Int] = [0], at shown: String = "", _ word: String = "") -> Spot {
        Spot(row: .tool(name), path: path, offset: utf16(shown, word))
    }

    private static func utf16(_ s: String, _ word: String) -> Int {
        guard !word.isEmpty, let r = s.range(of: word) else { return 0 }
        return s.utf16.distance(from: s.utf16.startIndex, to: r.lowerBound)
    }

    var description: String { "\(row)\(path)@\(offset)" }

    func shifted(_ by: Int) -> Spot { Spot(row: row, path: path, offset: offset + by) }

    @MainActor func entry(_ story: StoryContext) throws -> UUID { try entry(story: story) }

    @MainActor func entry(story: StoryContext) throws -> UUID {
        let t = try story.activeChat().storyTranscript
        switch row {
        case .answer(let n), .firstAnswer(let n):
            let turns = t.turns
            guard turns.indices.contains(n - 1) else { throw StoryFailure.modelMissing("turn \(n)") }
            let answers = t.entries.filter { $0.turn == turns[n - 1] && $0.kind == .answer }
            guard let e = { if case .firstAnswer = row { answers.first } else { answers.last } }() else {
                throw StoryFailure.modelMissing("turn \(n)'s answer")
            }
            return e.id
        case .message(let n):
            let messages = t.entries.filter { $0.kind == .user }
            guard messages.indices.contains(n - 1) else { throw StoryFailure.modelMissing("message \(n)") }
            return messages[n - 1].id
        case .tool(let name):
            guard let e = t.entries.first(where: { $0.kind == .tool && $0.toolName == name }) else { throw StoryFailure.modelMissing("\(name) call") }
            return e.id
        }
    }

    @MainActor func point(_ story: StoryContext) async throws -> (NSWindow, CGPoint) {
        let id = try entry(story: story)
        let t = try story.activeChat().storyTranscript
        if !t.isBuilt(id) || t.textPoint(id, path, offset: offset) == nil { t.show(id) }
        try await Spot.holdStill(story)
        let first: CGPoint
        do {
            first = try await story.wait("\(self) laid out") { try story.activeChat().storyTranscript.textPoint(id, path, offset: offset) }
        } catch StoryFailure.timedOut {
            let t = try story.activeChat().storyTranscript
            throw StoryFailure.expectation("\(self) laid out: built \(t.isBuilt(id)), texts \(t.selectableTexts(id))")
        }
        if !Spot.visible(first, story), let content = story.window?.contentView {
            t.show(id)
            try await Spot.holdStill(story)
            if let now = t.textPoint(id, path, offset: offset), !Spot.visible(now, story) {
                t.scrollContent(by: content.bounds.height / 2 - now.y)
                try await Spot.holdStill(story)
            }
        }
        let p: CGPoint
        do {
            p = try await story.wait("\(self) on screen") {
                try story.activeChat().storyTranscript.textPoint(id, path, offset: offset).flatMap { Spot.visible($0, story) ? $0 : nil }
            }
        } catch StoryFailure.timedOut {
            let t = try story.activeChat().storyTranscript
            let clip = t.scrollView.map { "clip \(Int($0.contentView.bounds.minY)) of \(Int($0.documentView?.bounds.height ?? 0))" } ?? "no clip"
            throw StoryFailure.expectation(
                "\(self) on screen: built \(t.isBuilt(id)), at \(t.textPoint(id, path, offset: offset).map { "\(Int($0.x)),\(Int($0.y))" } ?? "none"), \(clip), \(t.reportedPlaces(id))")
        }
        guard let window = story.window else { throw StoryFailure.other("no window") }
        return (window, p)
    }

    @MainActor static func visible(_ p: CGPoint, _ story: StoryContext) -> Bool {
        guard let content = story.window?.contentView else { return false }
        let composerTop = StoryElement(StoryID.Composer.field)?.frame.map { $0.maxY + 24 } ?? content.bounds.height * 0.2
        return p.y > composerTop && p.y < content.bounds.height - 60 && p.x > 0 && p.x < content.bounds.width
    }

    @MainActor static func holdStill(_ story: StoryContext) async throws {
        var last: (CGFloat?, ContinuousClock.Instant) = (nil, .now)
        try await story.until("the transcript to hold still", timeout: .seconds(6)) {
            let y = story.app.chat?.storyTranscript.selectionAnchorY
            if y != last.0 { last = (y, .now) }
            return ContinuousClock.now - last.1 > .milliseconds(250)
        }
    }
}

struct DragSelect: Step {
    let from: Spot
    let to: Spot
    var clicks = 1
    var past = CGVector.zero
    var label: String { "Drag-select from \(from) to \(to)" + (past == .zero ? "" : " and \(Int(past.dx)), \(Int(past.dy)) pt on") }

    func run(_ story: StoryContext) async throws {
        let (window, a) = try await from.point(story)
        let (_, end) = try await to.point(story)
        let b = CGPoint(x: end.x + past.dx, y: end.y + past.dy)
        if clicks > 1 {
            await story.input.click(at: a, in: window, count: clicks - 1)
        }
        await story.input.drag(from: a, to: b, in: window, clicks: clicks)
    }
}

struct ClickText: Step {
    let spot: Spot
    var count = 1
    var shift = false
    init(_ spot: Spot, count: Int = 1, shift: Bool = false) {
        self.spot = spot
        self.count = count
        self.shift = shift
    }
    var label: String { "\(shift ? "⇧-" : "")\(count > 1 ? "\(count)× " : "")click \(spot)" }

    func run(_ story: StoryContext) async throws {
        let (window, p) = try await spot.point(story)
        await story.input.click(at: p, in: window, count: count, modifiers: shift ? .shift : [])
    }
}

struct ClickBeside: Step {
    let spot: Spot
    init(_ spot: Spot) { self.spot = spot }
    var label: String { "Click beside \(spot)" }

    func run(_ story: StoryContext) async throws {
        let (window, p) = try await spot.point(story)
        await story.input.click(at: CGPoint(x: p.x - 30, y: p.y), in: window)
    }
}

struct DragFromElement: Step {
    let element: Locator
    let up: CGFloat
    init(_ element: Locator, up: CGFloat) {
        self.element = element
        self.up = up
    }
    var label: String { "Drag from \(element) up \(Int(up)) pt" }

    func run(_ story: StoryContext) async throws {
        try await Spot.holdStill(story)
        guard let window = story.window, let frame = try await story.element(element).frame else { throw StoryFailure.other("\(element) has no frame") }
        let a = CGPoint(x: frame.midX, y: frame.midY)
        await story.input.drag(from: a, to: CGPoint(x: a.x, y: a.y + up), in: window)
    }
}

struct CopySelection: Step {
    let text: (String) -> String
    init(_ expected: String) { text = { _ in expected } }
    init(agent text: @escaping (String) -> String) { self.text = text }
    var label: String {
        let expected = text("Agent")
        return "⌘C copies “\(expected.count > 40 ? expected.prefix(40) + "…" : Substring(expected))”"
    }

    func run(_ story: StoryContext) async throws {
        let expected = text((try? story.activeChat().storyTranscript.agentName) ?? "Agent")
        StoryTranscript.clearCopied()
        try await Key(KeyChord(.character("c"), .command)).run(story)
        do {
            try await story.until("the copy") { StoryTranscript.copied == expected }
        } catch StoryFailure.timedOut {
            throw StoryFailure.expectation("⌘C to copy:\n\(expected)\n— it copied:\n\(StoryTranscript.copied ?? "nothing")")
        }
    }
}

struct Remember: Step {
    let name: String
    let value: @MainActor (StoryContext) throws -> Int
    init(_ name: String, _ value: @escaping @MainActor (StoryContext) throws -> Int) {
        self.name = name
        self.value = value
    }
    var label: String { "Note \(name)" }

    final class Values { var values: [String: Int] = [:] }

    func run(_ story: StoryContext) async throws { story.stash(Values.self) { Values() }.values[name] = try value(story) }

    @MainActor static func value(_ story: StoryContext, _ name: String) -> Int? { story.stash(Values.self) { Values() }.values[name] }
}

struct MeasureSelectedScroll: Step {
    var label: String { "Measure scrolling with the whole chat selected" }
    var timeout: Duration? { .seconds(120) }

    func run(_ story: StoryContext) async throws {
        guard let workspace = story.app.workspace else { throw StoryFailure.modelMissing("the workspace") }
        let t = try story.activeChat().storyTranscript
        t.selectAll()
        let before = t.selectionWork.laidOut
        var lines: [String] = []
        for round in 1...2 {
            let s = await DevNavProbe.scroll(workspace)
            lines.append(String(format: "scroll all-selected %d: %d px, frames %d, over 33 ms %d, frame p95 %.1f ms, worst %.1f ms", round, Int(s.px), s.frames, s.over33, s.p95, s.worst))
        }
        lines.append("texts laid out again while scrolling with everything selected: \(t.selectionWork.laidOut - before)")
        let text = lines.map { "\(story.name) \($0)" }.joined(separator: "\n") + "\n"
        let url = story.outputs.appendingPathComponent("nav.notes")
        if let handle = try? FileHandle(forWritingTo: url) {
            handle.seekToEndOfFile()
            handle.write(Data(text.utf8))
            try? handle.close()
        } else {
            try text.write(to: url, atomically: true, encoding: .utf8)
        }
    }
}

struct DragPastTop: Step {
    let from: Spot
    var label: String { "Drag from \(from) up past the top and hold" }

    func run(_ story: StoryContext) async throws {
        let (window, a) = try await from.point(story)
        let t = try story.activeChat().storyTranscript
        let before = t.selectionAnchorY
        guard let content = window.contentView else { return }
        await story.input.drag(from: a, to: CGPoint(x: a.x, y: content.bounds.height - 8), in: window, hold: .seconds(2), until: {
            guard let after = t.selectionAnchorY, let before else { return false }
            return abs(after - before) > 100 && t.hasSelection
                && !t.selectionMarkdown.hasPrefix("Answer \(SelectAllLongChat.turns)")
        })
        guard let after = t.selectionAnchorY, let before, abs(after - before) > 100 else {
            throw StoryFailure.expectation("the transcript to scroll under the drag (moved \((t.selectionAnchorY ?? 0) - (before ?? 0)) pt)")
        }
        guard t.hasSelection, !t.selectionMarkdown.hasPrefix("Answer \(SelectAllLongChat.turns)") else {
            throw StoryFailure.expectation("the selection to reach rows above (it copies “\(t.selectionMarkdown.prefix(40))…”)")
        }
    }
}

final class BareLinkOpens: ChatStoryline {
    static let reply = "Fix PR (needs approval and merge): https://example.com/pull/5768."

    override class var tags: Set<Tag> { [.chat, .gate] }

    override func steps() -> [any Step] {
        super.steps() + [
            ReplayTurns([("Where's the fix?", Self.reply)]),
            Snapshot("bare-link"),
            ClickText(.answer(1, [0], at: Self.reply, "5768")),
            Expect("the bare URL's click to open it, without the full stop") { _ in
                StoryTranscript.openedLinks.last?.absoluteString == "https://example.com/pull/5768"
            },
        ]
    }
}
