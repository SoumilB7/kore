import AppKit
import KoreUI
import src

/// ⌘F in a chat, as VS Code's find widget (the owner, 2026-12-04): the bar over the transcript's
/// top right takes the keys; typing finds as it goes over the whole conversation ("1 of 6"),
/// the folded turn's command output too; Enter and ⇧Enter go round the matches, each scrolled
/// onto the screen (a box opened for the one in a folded command); ⌥⌘C and ⌥⌘R toggle Match Case
/// and Regex; a bad expression says so; Escape gives the keys back to the composer; ⌘F again
/// finds the bar as it was left.
final class ChatFind: Storyline {
    override class var tags: Set<Tag> { [.chat, .gate] }
    override class var variants: [Variant] { [.claude, .codex] }

    /// A tall answer, the match in its middle: far off screen from its end.
    static let tall = (1...60).map { i in
        i == 30 ? "Paragraph \(i): the needle is in the middle." : "Paragraph \(i) of a long answer, wrapping across the column, nothing to find."
    }.joined(separator: "\n\n")

    override func steps() -> [any Step] {
        let script = CLIScript(turns: [
            [
                .startTurn, .tool(name: "Bash", detail: "grep -rn needle .", output: "notes.txt:3: a needle in the output"),
                .stream(.answer, "Found the needle once, and a NEEDLE in caps.", chunk: 200), .finishTurn(.completed),
            ],
            [.startTurn, .stream(.answer, Self.tall, chunk: 2000), .finishTurn(.completed)],
        ])
        return [
            OpenFolder(), UseScript(script), StartChat(),
            Send("find the needle"), TurnFinished(1), Send("and write a long answer"), TurnFinished(2), WaitIdle(),
            Do("note where the reader is") { story in ChatFindNote.before = try Self.transcript(story).findStartDescription },
            Key(.cmd("f")),
            Self.expect("the bar open, its field with the keys") { $0.findOpen && $0.findFieldFocused },
            TypeText("needle"),
            // From the reader's place at the end, past the last match: round to the first, as VS
            // Code goes from a cursor past the last.
            Self.expect("six matches (the message, the command, its output, the answers), the first on screen, the end no longer followed") {
                !$0.findSearching && $0.findCount == "1 of 6" && $0.findCurrentShown && !$0.findFollowsEnd
            },
            Snapshot("chat-find"),
            // Enter six times: round the six, each on screen, back where it began.
            Do("note where it starts") { story in ChatFindNote.start = try Self.transcript(story).findCount },
        ] + (1...6).flatMap { n -> [any Step] in
            [
                Key(.returnKey),
                Self.expect("match \(n) after it on screen") { t in
                    t.findCurrentShown && (n == 6 ? t.findCount == ChatFindNote.start : t.findCount != ChatFindNote.start)
                },
            ]
        } + [
            // ⇧Enter: back one.
            Key(KeyChord(.returnKey, .shift)),
            Self.expect("the one before, on screen") { $0.findCurrentShown && $0.findCount != ChatFindNote.start },
            Key(.cmdOption("c")),
            Self.expect("Match Case on: five (not NEEDLE)") { !$0.findSearching && $0.findToggles.matchCase && $0.findCount.hasSuffix(" of 5") },
            Key(.cmdOption("c")),
            Key(.cmdOption("r")),
            Key(.cmd("a")),
            TypeText("nee(dle"),
            Self.expect("a bad expression: No results, and why") { $0.findCount == "No results" && $0.findInvalid == "Invalid regular expression" },
            Snapshot("chat-find-invalid"),
            Key(.cmd("a")),
            TypeText("ne+dle"),
            Self.expect("the expression finds all six") { !$0.findSearching && $0.findCount.hasSuffix(" of 6") && $0.findToggles.regex },
            Key(.escape),
            Expect("closed, the composer with the keys") { story in
                try !Self.transcript(story).findOpen && story.window?.firstResponder is ComposerTextView
            },
            Key(.cmd("f")),
            Self.expect("open again as it was left") { $0.findOpen && $0.findQuery == "ne+dle" && $0.findToggles.regex && $0.findCount.hasSuffix(" of 6") },
            Key(.cmd("g")),
            Self.expect("⌘G goes on, on screen") { $0.findCurrentShown },
            Key(.escape),
        ]
    }

    @MainActor static func transcript(_ story: StoryContext) throws -> StoryTranscript { try story.activeChat().storyTranscript }

    static func expect(_ what: String, _ check: @escaping @MainActor (StoryTranscript) -> Bool) -> Expect {
        Expect(what, found: { story in
            guard let t = try? transcript(story) else { return "no chat" }
            return "open \(t.findOpen), field \(t.findFieldFocused), “\(t.findQuery)” \(t.findCount) at \(t.findCurrentIndex ?? -1), shown \(t.findCurrentShown), follows \(t.findFollowsEnd); before: \(ChatFindNote.before)"
        }) { story in check(try transcript(story)) }
    }
}

/// Where a storyline's round of the matches began.
@MainActor enum ChatFindNote {
    static var start = ""
    static var before = ""
}

/// Typing in the bar over a long chat never waits for the search (nav P0): 1500 turns of
/// twelve paragraphs (about 1.6 MB of text, most of it above the window and never built), "zebra"
/// typed a key at a time with the frames recorded; each key's time, the frames, and how long the
/// last search took to come back, in `ChatFindNav.nav.notes`.
final class ChatFindNav: Storyline {
    override class var tags: Set<Tag> { [.chat] }
    override class var variants: [Variant] { [.claude, .codex] }

    static let turns = (1...1500).map { i in
        (
            "question \(i)",
            (1...12).map { p in
                "Paragraph \(p) of answer \(i): a horse runs in the field, words to wrap across the column\(p == 6 && i % 150 == 0 ? ", and a zebra" : "")."
            }.joined(separator: "\n\n")
        )
    }

    override func steps() -> [any Step] {
        [OpenFolder(), StartChat(), ReplayTurns(Self.turns), Click(.id(StoryID.Composer.field)), MeasureFindTyping()]
    }
}

private struct MeasureFindTyping: Step {
    var label: String { "⌘F, then “zebra” a key at a time: keys, frames, the search's time" }

    func run(_ story: StoryContext) async throws {
        guard let workspace = story.app.workspace else { throw StoryFailure.other("no workspace") }
        let chat = try story.activeChat()
        let before = story.window?.firstResponder.map { String(describing: type(of: $0)) } ?? "none"
        try await story.input.key(.cmd("f"))
        do {
            try await story.until("the field with the keys") { chat.storyTranscript.findFieldFocused }
        } catch {
            let after = story.window?.firstResponder.map { String(describing: type(of: $0)) } ?? "none"
            throw StoryFailure.other("no field: keys were with \(before), now \(after), open \(chat.storyTranscript.findOpen)")
        }
        var keys: [Double] = []
        let frames = try await DevNavProbe.recording(workspace) {
            for c in "zebra" {
                let began = CACurrentMediaTime()
                try await story.input.type(String(c))
                keys.append((CACurrentMediaTime() - began) * 1000)
            }
        }
        let typed = CACurrentMediaTime()
        try await story.until("the search back") { !chat.storyTranscript.findSearching && chat.storyTranscript.findCount.hasSuffix(" of 10") }
        let search = (CACurrentMediaTime() - typed) * 1000
        func f(_ v: Double) -> String { String(format: "%.1f", v) }
        let lines = [
            "keys \(keys.map(f).joined(separator: ",")) ms (driver included), worst \(f(keys.max() ?? 0)) ms",
            "frames \(frames.frames), over 33 ms \(frames.over33), p95 \(f(frames.p95)) ms, worst \(f(frames.worst)) ms",
            "last search back after \(f(search)) ms: \(chat.storyTranscript.findCount)",
        ]
        let text = lines.map { "ChatFindNav \($0)" }.joined(separator: "\n") + "\n"
        print(text, terminator: "")
        try text.write(to: story.outputs.appendingPathComponent("\(story.name).nav.notes"), atomically: true, encoding: .utf8)
        try await story.input.key(.escape)
    }
}
