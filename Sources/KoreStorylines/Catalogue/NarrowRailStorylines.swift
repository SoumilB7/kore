import AppKit
import KoreUI

/// A long chat in a window under 850 pt wide (560): the message rail stays clear of every row,
/// as it does in a wide one. The transcript's side room used to be 36 pt there, 2 short of the rail.
final class NarrowRailClear: ChatStoryline {
    override class var tags: Set<Tag> { [.chat, .gate] }
    override class var needs: Needs { Needs(window: CGSize(width: 560, height: 700)) }

    override func steps() -> [any Step] {
        let rail = MessageRailMarks()
        rail.variant = variant
        // Its opening: the chat, the long session opened, the rail drawn.
        return Array(rail.steps().prefix(5)) + [
            NoOverlap(what: "the rail", over: StoryID.Transcript.rail.raw, under: ["transcript.tool", "transcript.answer", "transcript.user"]),
            Do("Click the first mark") { $0.app.chat?.storyTranscript.railJump(0) },
            WaitIdle(),
            NoOverlap(what: "the rail", over: StoryID.Transcript.rail.raw, under: ["transcript.tool", "transcript.answer", "transcript.user"]),
            Snapshot("narrow-rail"),
        ]
    }
}
