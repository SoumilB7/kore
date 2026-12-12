class ResumeStoryline: Storyline {
    override class var isFamily: Bool { self == ResumeStoryline.self }
    class var fixture: String { "" }
    override class var needs: Needs { Needs(folder: .replay(fixture), cli: .real) }

    override func steps() -> [any Step] {
        [
            OpenFolder(), Resume(Self.fixture), WaitForEvent.replay, WaitIdle(),
            Expect("the session's messages") { $0.app.chat?.dumpLines().contains { $0.hasPrefix("user |") } ?? false },
        ]
    }
}

final class ReplayDumpClaude: ResumeStoryline {
    override class var tags: Set<Tag> { [.resume, .claude, .gate] }
    override class var fixture: String { "claude" }
    override func steps() -> [any Step] { super.steps() + [DumpRows("claude")] }
}

final class ReplayDumpCodex: ResumeStoryline {
    override class var tags: Set<Tag> { [.resume, .codex, .gate] }
    override class var fixture: String { "codex1" }
    override func steps() -> [any Step] { super.steps() + [DumpRows("codex1")] }
}
