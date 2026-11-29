import Foundation
import KoreCore
import KoreUI
import src

// "Restore files too" after a rollback: the notice offers it with the count; a click shows one
// Kore popup listing what it does, asked once; restored, the files are exactly as they were before
// the cut message, and what it replaced or removed is in the Trash (here, the run's own). A file
// the owner changed since is left as it is and listed. Never on its own; a message sent drops it.

@MainActor
enum RestoreStory {
    /// A first plain turn, then three files over two turns: a.txt in both, b.txt changed and c.txt
    /// made in the second.
    static var script: CLIScript {
        CLIScript(turns: [
            CLIScript.reply("Ready."),
            [.startTurn, .fileEdit(path: "a.txt", content: "a1\n"), .stream(.answer, "Edited a."), .finishTurn(.completed)],
            [
                .startTurn, .fileEdit(path: "b.txt", content: "b1\n"), .fileEdit(path: "c.txt", content: "c1\n"),
                .fileEdit(path: "a.txt", content: "a2\n"), .stream(.answer, "Edited three."), .finishTurn(.completed),
            ],
            CLIScript.reply("Next."),
        ])
    }

    final class Trash { var folder: URL?; var before: (@Sendable (URL) throws -> Void)? }

    static func read(_ story: StoryContext, _ name: String) -> String? {
        FileManager.default.contents(atPath: story.folder.appendingPathComponent(name).path).map { String(decoding: $0, as: UTF8.self) }
    }

    /// What's in the run's Trash, by content.
    static func trashed(_ story: StoryContext) -> Set<String> {
        guard let folder = story.stash(Trash.self, make: { Trash() }).folder else { return [] }
        let names = (try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []
        return Set(names.compactMap { FileManager.default.contents(atPath: folder.appendingPathComponent($0).path).map { String(decoding: $0, as: UTF8.self) } })
    }

    /// The folder's files before the turns, and a Trash of the story's own.
    static var setUp: [any Step] {
        [
            Do("a.txt and b.txt in the folder; the Trash the story's own") { story in
                try Data("a0\n".utf8).write(to: story.folder.appendingPathComponent("a.txt"))
                try Data("b0\n".utf8).write(to: story.folder.appendingPathComponent("b.txt"))
                let trash = story.outputs.appendingPathComponent("trash-\(UUID().uuidString.prefix(6))", isDirectory: true)
                try FileManager.default.createDirectory(at: trash, withIntermediateDirectories: true)
                let kept = story.stash(Trash.self, make: { Trash() })
                kept.folder = trash
                kept.before = FileRestore.trasher.value
                FileRestore.trasher.value = { url in
                    try FileManager.default.moveItem(at: url, to: trash.appendingPathComponent(UUID().uuidString + "-" + url.lastPathComponent))
                }
            },
            Send("hello"), TurnFinished(1), Send("edit a"), TurnFinished(2), Send("edit three"), TurnFinished(3), WaitIdle(),
            Expect("the turns' edits on disk") { story in
                read(story, "a.txt") == "a2\n" && read(story, "b.txt") == "b1\n" && read(story, "c.txt") == "c1\n"
            },
        ]
    }

    static var tearDown: Do {
        Do("the run's Trash back") { story in FileRestore.trasher.value = story.stash(Trash.self, make: { Trash() }).before }
    }

    /// Back to before "edit a": both edit turns cut.
    static var rollBack: [any Step] {
        [
            Press(Locator.userMessage(2).action(.rollback)),
            Press(Locator.userMessage(2).action(.rollback)),
            Expect.rows("only the first message left") { rows in rows.filter { $0.kind == "user" }.map(\.text) == ["hello"] },
        ]
    }

    static func offered(_ count: Int) -> [any Step] {
        [
            WaitForElement(.id(StoryID.Transcript.restoreFiles)),
            Expect.rows("the notice offers \(count) files") { rows in
                rows.contains { $0.text == Chat.rolledBackLine + " · " + Chat.restoreLabel(count) }
            },
            Expect("nothing restored on its own") { story in read(story, "a.txt") == "a2\n" && read(story, "c.txt") == "c1\n" },
        ]
    }

    /// The popup up, its list as `lines` say.
    static func popup(_ lines: [String]) -> [any Step] {
        [
            Press(.id(StoryID.Transcript.restoreFiles)),
            WaitForElement(.id(StoryID.Ask.card)),
            Expect("the restore popup, listing \(lines.joined(separator: " / "))", found: { _ in KoreAsk.storyDetail }) { _ in
                guard KoreAsk.storyOpen == "restore-files", KoreAsk.storyChoices == ["Cancel", "Restore"], let detail = KoreAsk.storyDetail else { return false }
                return lines.allSatisfy { detail.split(separator: "\n").map(String.init).contains($0) }
            },
        ]
    }
}

/// Three files edited over two turns, a rollback to before both, then Restore: each file exactly
/// as it was, the new one gone, what was replaced in the Trash.
final class RestoreFilesAfterRollback: ChatStoryline {
    override class var tags: Set<Tag> { [.chat, .files, .gate] }
    override class var script: CLIScript { RestoreStory.script }

    override func steps() -> [any Step] {
        super.steps() + RestoreStory.setUp + RestoreStory.rollBack + RestoreStory.offered(3)
            + RestoreStory.popup(["Put back · a.txt", "Put back · b.txt", "Removed · c.txt"]) + [
                Snapshot("restore-popup"),
                Press(.id(StoryID.Ask.choice("Restore"))),
                ExpectElement(.id(StoryID.Ask.card), .absent),
                Until("the files restored", timeout: .seconds(10)) { story in RestoreStory.read(story, "c.txt") == nil },
                Expect("exactly as before “edit a”", found: { story in
                    "\(String(describing: RestoreStory.read(story, "a.txt"))) \(String(describing: RestoreStory.read(story, "b.txt"))) \(String(describing: RestoreStory.read(story, "c.txt")))"
                }) { story in
                    RestoreStory.read(story, "a.txt") == "a0\n" && RestoreStory.read(story, "b.txt") == "b0\n" && RestoreStory.read(story, "c.txt") == nil
                },
                Expect("what it replaced or removed in the Trash", found: { story in "\(RestoreStory.trashed(story))" }) { story in
                    RestoreStory.trashed(story) == ["a2\n", "b1\n", "c1\n"]
                },
                Expect.rows("it says so") { rows in rows.contains { $0.text == "Restored 3 files." } },
                ExpectElement(.id(StoryID.Transcript.restoreFiles), .absent),
                Snapshot("restore-done"),
                RestoreStory.tearDown,
            ]
    }
}

/// The owner changed a file after the turns: the offer leaves it out, the popup says why, and the
/// restore leaves it as it is. Cancel first does nothing; a message sent drops the offer.
final class RestoreFilesEditedSince: ChatStoryline {
    override class var tags: Set<Tag> { [.chat, .files, .gate] }
    override class var script: CLIScript { RestoreStory.script }

    override func steps() -> [any Step] {
        super.steps() + RestoreStory.setUp + [
            Do("the owner edits b.txt after the turns") { story in
                try Data("the owner's\n".utf8).write(to: story.folder.appendingPathComponent("b.txt"))
            },
        ] + RestoreStory.rollBack + RestoreStory.offered(2)
            + RestoreStory.popup(["Put back · a.txt", "Removed · c.txt", "Left as it is · b.txt (changed since)"]) + [
                Snapshot("restore-edited-since"),
                Press(.id(StoryID.Ask.choice("Cancel"))),
                ExpectElement(.id(StoryID.Ask.card), .absent),
                Expect("Cancel touched nothing") { story in RestoreStory.read(story, "a.txt") == "a2\n" },
                ExpectElement(.id(StoryID.Transcript.restoreFiles)),
            ] + RestoreStory.popup(["Left as it is · b.txt (changed since)"]) + [
                Press(.id(StoryID.Ask.choice("Restore"))),
                Until("the files restored", timeout: .seconds(10)) { story in RestoreStory.read(story, "c.txt") == nil },
                Expect("a.txt back, b.txt the owner's") { story in
                    RestoreStory.read(story, "a.txt") == "a0\n" && RestoreStory.read(story, "b.txt") == "the owner's\n"
                },
                Expect.rows("it says what it left") { rows in
                    rows.contains { $0.text == "Restored 2 files. Not restored: b.txt (changed since)." }
                },
                RestoreStory.tearDown,
            ]
    }
}

/// A message sent after the rollback: the offer goes (a new turn may change the files).
final class RestoreFilesOfferGoesOnSend: ChatStoryline {
    override class var tags: Set<Tag> { [.chat, .files, .gate] }
    override class var script: CLIScript { RestoreStory.script }

    override func steps() -> [any Step] {
        super.steps() + RestoreStory.setUp + RestoreStory.rollBack + RestoreStory.offered(3) + [
            Send("go on"), TurnFinished(4),
            ExpectElement(.id(StoryID.Transcript.restoreFiles), .absent),
            Expect("the files as the turns left them") { story in RestoreStory.read(story, "a.txt") == "a2\n" && RestoreStory.read(story, "c.txt") == "c1\n" },
            RestoreStory.tearDown,
        ]
    }
}
