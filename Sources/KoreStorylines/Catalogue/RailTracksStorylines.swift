import AppKit
import KoreCore
import KoreUI
import src

final class MessageRailTracksReader: ChatStoryline {
    override class var tags: Set<Tag> { [.chat, .gate] }
    override class var script: CLIScript { MessageRailMaps.script }
    static let turns = 46

    override func steps() -> [any Step] {
        let provider = variant.provider ?? "claude"
        let session = "scripted-rail-tracks-\(provider)"
        return super.steps() + [
            Do("Open a long chat") { story in
                guard let workspace = story.app.workspace else { throw StoryFailure.modelMissing("the folder's workspace") }
                ScriptedWorld.shared.sessions[session] = (0..<Self.turns).flatMap { MessageRailMaps.turn($0, session) }
                workspace.open(SessionSummary(id: session, agent: SessionSummary.Agent(rawValue: provider) ?? .claude, title: "Tracks", updated: .now))
            },
            WaitForElement(.id(StoryID.Transcript.rail)),
            WaitIdle(), MessageRailMaps.reads("opened at the end", end: true),
            Streams(away: 0),
            Do("Jump to the middle message") { story in
                guard let transcript = story.app.chat?.storyTranscript else { throw StoryFailure.modelMissing("the chat") }
                transcript.railJump(transcript.railMarks.count / 2)
            },
            WaitIdle(), MessageRailMaps.reads("the middle"),
            Expect("the middle message lit", found: MessageRailMaps.describe) { story in
                guard let transcript = story.app.chat?.storyTranscript, let current = transcript.railCurrent else { return false }
                return abs(current - transcript.railMarks.count / 2) <= 1
            },
            JumpThenScroll(),
            Scrolls(up: true), MessageRailMaps.reads("scrolled to the top"),
            Scrolls(up: false), MessageRailMaps.reads("scrolled back to the end", end: true),
            Streams(away: 120),
        ]
    }

    private struct JumpThenScroll: Step {
        var label: String { "Click a mark and scroll up as it lands: the view stays where the reader put it" }
        var timeout: Duration? { .seconds(10) }

        func run(_ story: StoryContext) async throws {
            let transcript = try story.activeChat().storyTranscript
            guard let scroll = transcript.scrollView else { throw StoryFailure.modelMissing("the transcript's scroll view") }
            let y = { scroll.contentView.bounds.minY }
            let before = y()
            let marks = transcript.railMarks
            let current = transcript.railCurrent ?? marks.count - 1
            let inside = marks.indices.dropFirst().dropLast().filter { marks[$0] == "built" && abs($0 - current) >= 6 }
            guard let target = inside.min(by: { abs($0 - (current - 8)) < abs($1 - (current - 8)) }) else {
                throw StoryFailure.modelMissing("a built mark mid-chat, six messages away: \(marks)")
            }
            transcript.railJump(target)
            let asked = Date()
            while abs(y() - before) < 1, Date() < asked + 2 { try await Task.sleep(for: .milliseconds(4)) }
            let landed = y()
            guard abs(landed - before) >= 1 else { throw StoryFailure.expectation("the jump moved the view: \(MessageRailMaps.describe(story))") }
            transcript.readerScrolled()
            transcript.scrollContent(by: -900)
            let put = y()
            guard abs(landed - put) > 100 else { throw StoryFailure.modelMissing("room above the mark for the reader's scroll: \(MessageRailMaps.describe(story))") }
            try await Task.sleep(for: .milliseconds(1200))
            try await story.idle()
            guard abs(y() - put) < 40 else {
                throw StoryFailure.expectation(
                    "the view left where the reader put it: jump landed at \(Int(landed)), reader put it at \(Int(put)), now \(Int(y())): \(MessageRailMaps.describe(story))")
            }
        }
    }

    private struct Scrolls: Step {
        let up: Bool
        var label: String { up ? "Scroll up to the top" : "Scroll down to the end" }
        var timeout: Duration? { .seconds(60) }

        func run(_ story: StoryContext) async throws {
            let transcript = try story.activeChat().storyTranscript
            func done() -> Bool {
                guard let scroll = transcript.scrollView, let document = scroll.documentView else { return false }
                let y = scroll.contentView.bounds.minY + scroll.contentInsets.top
                return up ? y <= 1 && transcript.railCurrent == 0 : scroll.contentView.bounds.maxY >= document.bounds.height - 2
            }
            var still = 0
            var stuck = 0
            for _ in 0..<300 where still < 3 {
                let was = transcript.scrollView?.contentView.bounds.minY
                transcript.readerScrolled()
                if let scroll = transcript.scrollView, let document = scroll.documentView {
                    let clip = scroll.contentView
                    let lowest = -scroll.contentInsets.top
                    let highest = max(lowest, document.bounds.height - clip.bounds.height + scroll.contentInsets.bottom)
                    clip.scroll(to: NSPoint(x: clip.bounds.minX, y: min(max(clip.bounds.minY + (up ? -900 : 900), lowest), highest)))
                    scroll.reflectScrolledClipView(clip)
                }
                try await Task.sleep(for: .milliseconds(60))
                still = done() ? still + 1 : 0
                stuck = up && transcript.scrollView?.contentView.bounds.minY == was ? stuck + 1 : 0
                if stuck >= 3 {
                    guard StoryElement(StoryID.Transcript.earlier) != nil else {
                        throw StoryFailure.expectation("no way further up from the top of what's read in (no load row): \(MessageRailMaps.describe(story))")
                    }
                    try await Press(.id(StoryID.Transcript.earlier)).run(story)
                    stuck = 0
                    try await Task.sleep(for: .milliseconds(300))
                }
            }
            try await story.idle()
            guard done() else { throw StoryFailure.expectation("\(up ? "the top" : "the end") reached by scrolling: \(MessageRailMaps.describe(story))") }
        }
    }

    private struct Streams: Step {
        let away: CGFloat
        var label: String { away == 0 ? "An answer streams in at the end: the last lit all through" : "An answer streams in \(Int(away)) pt above the end: the last lit all through" }
        var timeout: Duration? { .seconds(90) }

        func run(_ story: StoryContext) async throws {
            let chat = try story.activeChat()
            let transcript = { chat.storyTranscript }
            let finished = { story.chatEvents(chat).count { if case .turnFinished = $0 { true } else { false } } }
            let before = finished()
            let count = transcript().railMarks.count
            ScriptedWorld.shared.rate = 60
            for backend in ScriptedWorld.shared.backends { backend.rate = 60 }
            defer {
                ScriptedWorld.shared.rate = nil
                for backend in ScriptedWorld.shared.backends { backend.rate = nil }
            }
            chat.storySend(MessageRailMarks.text(count))
            try await story.until("its mark in") { transcript().railMarks.count == count + 1 }
            if let sent = transcript().sentAt {
                try await story.until("the send's glide landed", timeout: .seconds(4)) { Date() >= sent + 2.4 }
            }
            guard finished() == before else { throw StoryFailure.other("the answer finished before the glide did") }
            if away > 0 {
                try await story.until("the answer under way", timeout: .seconds(30)) {
                    finished() != before || MessageRailMaps.rowTops(story).first { $0.index == count }.map { $0.top <= 40 + 8 - away } ?? true
                }
                guard finished() == before else { throw StoryFailure.other("the answer finished before it was under way") }
                transcript().readerScrolled()
                transcript().scrollContent(by: -away)
            }
            var looks = 0
            while finished() == before {
                try await Task.sleep(for: .milliseconds(16))
                let rows = MessageRailMaps.rowTops(story)
                let last = count
                if let row = rows.first(where: { $0.index == last }), row.top > 40 + 8 { continue }
                looks += 1
                guard transcript().railCurrent == last else {
                    throw StoryFailure.expectation("the last message lit while its answer streams \(away == 0 ? "at the end" : "\(Int(away)) pt above it"): \(MessageRailMaps.describe(story))")
                }
            }
            guard looks >= 5 else { throw StoryFailure.other("the answer finished before the rail was looked at (\(looks) looks)") }
            try await story.idle()
            guard transcript().railCurrent == count else { throw StoryFailure.expectation("the last message lit once the answer is in: \(MessageRailMaps.describe(story))") }
        }
    }
}
