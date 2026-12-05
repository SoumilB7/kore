import AppKit
import KoreCore
import KoreUI
import src

/// ⌘F over what isn't loaded (the owner, 2026-12-04): a long chat holds its newest 15 turns; find
/// counts the matches in the rest too, typing reads nothing in, and going to one there reads in
/// only its page as a section above a gap row, the chat's end as it was, never the whole chat.
/// Done while a reply streams in, then back at the end: the end is followed again and the scroll
/// log has no `pin-flips` (the 0.3.12 breaker never had to act).
final class ChatFindUnloaded: ChatStoryline {
    override class var tags: Set<Tag> { [.chat, .gate] }
    static let session = "scripted-find-unloaded"
    /// The turns with "zebra": three not held (two far up, one right above), one held.
    static let zebras: Set<Int> = [5, 25, 45, 62]
    static let long = (1...60).map { "Line \($0) of a long reply, streaming in while find goes up the chat." }.joined(separator: "\n\n")

    override class var script: CLIScript { CLIScript(turns: [[.startTurn, .stream(.answer, long, chunk: 40), .finishTurn(.completed)]]) }

    override func steps() -> [any Step] {
        let provider = variant.provider ?? "claude"
        let session = "\(Self.session)-\(provider)"
        return super.steps() + [
            Do("Open a long chat: 40 turns before a compaction, 30 after") { story in
                guard let workspace = story.app.workspace else { throw StoryFailure.modelMissing("the folder's workspace") }
                let world = ScriptedWorld.shared
                let turn = { (n: Int) in MessageRailMarks.turn(n, session, say: Self.zebras.contains(n) ? "Turn \(n) saw a zebra." : nil) }
                world.earlier[session] = (0..<40).flatMap(turn)
                world.sessions[session] = [.compacted(at: Date()), .compactionSummary("What the chat did so far.")] + (40..<70).flatMap(turn)
                workspace.open(SessionSummary(id: session, agent: SessionSummary.Agent(rawValue: provider) ?? .claude, title: "Long", updated: .now))
            },
            Self.expect("its newest 15 turns held, the rest not loaded") { $0.userTurns == 15 && $0.earlierAvailable },
            Click(.id(StoryID.Composer.field)),
            Key(.cmd("f")),
            Self.expect("the bar open, its field with the keys") { $0.findOpen && $0.findFieldFocused },
            TypeText("zebra"),
            Self.expect("four matches, three of them not loaded; the held one current; nothing read in") {
                !$0.findSearching && !$0.findHistorySearching && $0.findCount == "4 of 4" && $0.userTurns == 15 && !$0.findHasSection
            },
            Pace(40),
            Click(.id(StoryID.Composer.field)),
            TypeText("write a long one"),
            Key(.returnKey),
            Expect("the reply streaming") { try $0.activeChat().isRunning },
            // The one right above what's held: its page goes in on top, no gap.
            Key(.cmdShift("g")),
            Self.expect("match 3, read in above the end with its page only, on screen") {
                !$0.findHistorySearching && $0.findCount == "3 of 4" && $0.findCurrentShown && !$0.findHasSection && $0.userTurns == 26 && !$0.findFollowsEnd
            },
            // Further up: that page alone, as the section, the turns between it not loaded.
            Key(.cmdShift("g")),
            Self.expect("match 2: its page as the section over a gap of 10, on screen") {
                !$0.findHistorySearching && $0.findCount == "2 of 4" && $0.findCurrentShown && $0.findHasSection && $0.findGapTurns == 10 && $0.userTurns == 36
            },
            Self.expect("the gap's row under the section says so") { $0.findGapText == "10 turns not loaded" },
            Snapshot("chat-find-section"),
            Key(.cmdShift("g")),
            Self.expect("match 1: another page in its place, never the whole chat") {
                !$0.findHistorySearching && $0.findCount == "1 of 4" && $0.findCurrentShown && $0.findHasSection && $0.findGapTurns == 30 && $0.userTurns == 36
            },
            Key(.cmd("g")),
            Self.expect("match 2 again, read back in") { !$0.findHistorySearching && $0.findCount == "2 of 4" && $0.findCurrentShown && $0.findGapTurns == 10 },
            Key(.cmd("g")),
            Self.expect("match 3, held now") { $0.findCount == "3 of 4" && $0.findCurrentShown },
            Key(.cmd("g")),
            Self.expect("match 4, at the end") { $0.findCount == "4 of 4" && $0.findCurrentShown },
            Expect("the reply still streaming through all of it") { try $0.activeChat().isRunning },
            // Back to the end while it still streams, the bar open (Escape here, the composer
            // having the keys, would stop the reply): followed again.
            ScrollToEnd(),
            Self.expect("the end followed again while the reply streams") { $0.followingEnd },
            Expect("still streaming") { try $0.activeChat().isRunning },
            TurnFinished(1),
            WaitIdle(),
            Self.expect("still following the end") { $0.followingEnd },
            Expect("no pin-flips in the scroll log", found: { _ in Self.flips() }) { _ in Self.flips() == "none" },
        ]
    }

    /// The scroll log's `pin-flips` lines, when one is kept (KORE_SCROLL_LOG).
    @MainActor static func flips() -> String {
        guard let path = ProcessInfo.processInfo.environment["KORE_SCROLL_LOG"], !path.isEmpty else { return "none" }
        StoryTranscript.flushScrollLog()
        let lines = ((try? String(contentsOfFile: path, encoding: .utf8)) ?? "").split(separator: "\n").filter { $0.contains("pin-flips") }
        return lines.isEmpty ? "none" : lines.joined(separator: "; ")
    }

    @MainActor static func transcript(_ story: StoryContext) throws -> StoryTranscript { try story.activeChat().storyTranscript }

    static func expect(_ what: String, _ check: @escaping @MainActor (StoryTranscript) -> Bool) -> Expect {
        Expect(what, timeout: .seconds(10), found: { story in
            guard let t = try? transcript(story) else { return "no chat" }
            return "“\(t.findQuery)” \(t.findCount), history searching \(t.findHistorySearching), shown \(t.findCurrentShown), section \(t.findHasSection) gap \(t.findGapTurns), turns \(t.userTurns), follows \(t.findFollowsEnd)/\(t.followingEnd); \(t.findDebug)"
        }) { story in check(try transcript(story)) }
    }
}

/// Scrolls the transcript to its end as a reader does, from the current match's row.
private struct ScrollToEnd: Step {
    var label: String { "Scroll down to the transcript's end" }

    func run(_ story: StoryContext) async throws {
        // Down a screen and a half at a time, as a reader's scroll goes (`RailTracks`), until the
        // end is followed (it moves on as the reply streams in).
        let transcript = try ChatFindUnloaded.transcript(story)
        for _ in 0..<120 {
            transcript.readerScrolled()
            if let scroll = transcript.scrollView, let document = scroll.documentView {
                let clip = scroll.contentView
                let highest = max(0, document.bounds.height - clip.bounds.height + scroll.contentInsets.bottom)
                clip.scroll(to: NSPoint(x: clip.bounds.minX, y: min(clip.bounds.minY + 900, highest)))
                scroll.reflectScrolledClipView(clip)
            }
            try await Task.sleep(for: .milliseconds(60))
            if transcript.followingEnd { return }
        }
    }
}
