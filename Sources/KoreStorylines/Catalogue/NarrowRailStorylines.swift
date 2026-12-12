import AppKit
import KoreUI

final class NarrowRailClear: ChatStoryline {
    override class var tags: Set<Tag> { [.chat, .gate] }
    override class var needs: Needs { Needs(window: CGSize(width: 560, height: 700)) }

    override func steps() -> [any Step] {
        let rail = MessageRailMarks()
        rail.variant = variant
        return Array(rail.steps().prefix(5)) + [
            NoOverlap(what: "the rail", over: StoryID.Transcript.rail.raw, under: ["transcript.tool", "transcript.answer", "transcript.user"]),
            Do("Click the first mark") { $0.app.chat?.storyTranscript.railJump(0) },
            WaitIdle(),
            NoOverlap(what: "the rail", over: StoryID.Transcript.rail.raw, under: ["transcript.tool", "transcript.answer", "transcript.user"]),
            Snapshot("narrow-rail"),
        ]
    }
}
