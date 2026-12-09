import AppKit
import Foundation
import KoreUI
import src

final class ToolFileNameOpens: ChatStoryline {
    static let file = "notes.md"
    override class var tags: Set<Tag> { [.chat, .files, .gate] }
    override class var script: CLIScript {
        CLIScript(turns: [[
            .startTurn, .fileEdit(path: file, content: "# Notes\n\nWritten by the script.\n"), .finishTurn(.completed),
        ]])
    }

    override func steps() -> [any Step] {
        let name = Locator.id(StoryID.Transcript.fileName(Self.file))
        return super.steps() + [
            Send("Write the notes"), TurnFinished(1), WaitIdle(),
            Expect.fileTabs("no file tab yet") { $0.isEmpty },
            WaitForElement(name),
            NameOnly(name: name),
            Press(name),
            Expect.fileTabs("the file in a preview tab") { $0.contains { $0.path == Self.file && $0.active } },
        ]
    }

    struct NameOnly: Step {
        let name: Locator
        var label: String { "The file name's click area covers the name only" }
        func run(_ story: StoryContext) async throws {
            let area = try await story.element(name)
            let row = try await story.element(.tool("Edit"))
            guard let a = area.frame, let r = row.frame else { throw StoryFailure.modelMissing("the frames") }
            guard a.minX > r.minX + 20, a.width < r.width / 2 else {
                throw StoryFailure.modelMissing("a name-sized click area (area \(a), row \(r))")
            }
        }
    }
}
