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

    /// The offer's button, on the notice it was made with.
    static var button: Locator {
        Locator("the restore button") { app in
            guard let id = app.workspace?.activeTab.chat?.restoreOfferNotice else { return .failure(LocatorMiss("no offer")) }
            return .success(StoryID.Transcript.restoreFiles(id))
        }
    }

    /// No offer: no notice has the button.
    static var noButton: Expect {
        Expect("no restore button") { story in
            guard let chat = try? story.activeChat(), let id = chat.restoreOfferNotice else { return true }
            return chat.restoreOffer == nil || StoryElement(StoryID.Transcript.restoreFiles(id)) == nil
        }
    }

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
            // The turn's record (each file's hash as it left it) comes a moment after its end, as
            // the backends keep it: an edit or a rollback before it would be read as the turn's.
            Until("the last turn kept for a restore", timeout: .seconds(10)) { story in
                guard let session = try story.activeChat().listedId else { return false }
                return FileHistory.of(session).records.contains { $0.files.contains { $0.path.hasSuffix("/c.txt") } }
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

    /// The rollback's offer made and on its notice.
    static func pinned(within seconds: Int = 10) -> Step {
        Until("the offer on its notice", timeout: .seconds(seconds)) { story in try story.activeChat().restoreOfferNotice != nil }
    }

    static func offered(_ count: Int) -> [any Step] {
        [
            pinned(),
            WaitForElement(button),
            Expect.rows("the notice offers \(count) files") { rows in
                rows.contains { $0.text == Chat.rolledBackLine + " · " + Chat.restoreLabel(count) }
            },
            Expect("nothing restored on its own") { story in read(story, "a.txt") == "a2\n" && read(story, "c.txt") == "c1\n" },
        ]
    }

    /// The popup up, its list as `lines` say.
    static func popup(_ lines: [String]) -> [any Step] {
        [
            Press(button),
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
                RestoreStory.noButton,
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
                ExpectElement(RestoreStory.button),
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
            RestoreStory.noButton,
            Expect("the files as the turns left them") { story in RestoreStory.read(story, "a.txt") == "a2\n" && RestoreStory.read(story, "c.txt") == "c1\n" },
            RestoreStory.tearDown,
        ]
    }
}

/// Only the newest rollback's notice carries the button: another notice with the same words (an
/// older one) shows them plainly, so its click can't restore this offer.
final class RestoreOnlyNewestNotice: ChatStoryline {
    override class var tags: Set<Tag> { [.chat, .files, .gate] }
    override class var script: CLIScript { RestoreStory.script }

    private final class Copy { var id: UUID? }

    private static func copy(_ story: StoryContext) throws -> UUID {
        guard let id = story.stash(Copy.self, make: { Copy() }).id else { throw StoryFailure.modelMissing("the older notice") }
        return id
    }

    override func steps() -> [any Step] {
        super.steps() + RestoreStory.setUp + RestoreStory.rollBack + RestoreStory.offered(3) + [
            Do("another notice with the offer's words") { story in
                let chat = try story.activeChat()
                chat.note(Chat.rolledBack(chat.restoreOffer))
                story.stash(Copy.self, make: { Copy() }).id = chat.transcriptView.entries.last?.id
            },
            Expect.rows("two notices with the offer's words") { rows in rows.filter { Chat.offeredRollback($0.text) }.count == 2 },
            Expect("the other notice shown, its words only", found: { story in
                (try? Self.copy(story)).map { "words \(StoryElement(StoryID.Transcript.rolledBack($0)) != nil), button \(StoryElement(StoryID.Transcript.restoreFiles($0)) != nil)" }
            }) { story in
                let id = try Self.copy(story)
                return StoryElement(StoryID.Transcript.rolledBack(id)) != nil && StoryElement(StoryID.Transcript.restoreFiles(id)) == nil
            },
            Expect("the offer's own notice keeps its button") { story in
                let chat = try story.activeChat()
                return chat.restoreOfferNotice != (try Self.copy(story)) && StoryElement(StoryID.Transcript.restoreFiles(chat.restoreOfferNotice ?? UUID())) != nil
            },
            Snapshot("restore-newest-only"),
        ] + RestoreStory.popup(["Put back · a.txt"]) + [
            Press(.id(StoryID.Ask.choice("Restore"))),
            Until("the files restored", timeout: .seconds(10)) { story in RestoreStory.read(story, "c.txt") == nil },
            Expect("as before “edit a”") { story in RestoreStory.read(story, "a.txt") == "a0\n" && RestoreStory.read(story, "b.txt") == "b0\n" },
            RestoreStory.noButton,
            RestoreStory.tearDown,
        ]
    }
}

/// Live (`--live haiku --provider claude`, `--live gpt-6-luna --provider codex`): the real CLI
/// edits two files over two turns in the run's own folder; a rollback to before both, then Restore:
/// each file exactly as it was. What it saw is written to `restore-live-<provider>.txt`.
final class RestoreFilesLive: Storyline {
    override class var tags: Set<Tag> { [.live] }
    override class var variants: [Variant] { [.claude, .codex] }

    private static func turns(_ n: Int) -> Expect {
        Expect("\(n) finished turns", timeout: .seconds(180)) { story in
            let chat = try story.activeChat()
            return story.chatEvents(chat).filter { if case .turnFinished = $0 { true } else { false } }.count >= n
        }
    }

    private static func ask(_ name: String, _ line: String) -> String {
        "Use your file editing tool to replace the whole content of \(name) with exactly this one line: \(line). Change no other file and run no commands. Reply only OK."
    }

    final class Log { var lines: [String] = [] }

    private static func note(_ story: StoryContext, _ line: String) {
        let log = story.stash(Log.self, make: { Log() })
        log.lines.append(line)
        let name = "restore-live-\((try? story.activeChat().provider.id) ?? "cli").txt"
        try? Data((log.lines.joined(separator: "\n") + "\n").utf8).write(to: story.outputs.appendingPathComponent(name))
    }

    private static func files(_ story: StoryContext) -> String {
        ["a.txt", "b.txt"].map { "\($0)=\(String(reflecting: RestoreStory.read(story, $0) ?? "<none>"))" }.joined(separator: " ")
    }

    override func steps() -> [any Step] {
        let codex = variant == .codex
        return [
            OpenFolder(), StartChat(),
            Do("a.txt and b.txt; edits without asking") { story in
                try Data("alpha\n".utf8).write(to: story.folder.appendingPathComponent("a.txt"))
                try Data("bravo\n".utf8).write(to: story.folder.appendingPathComponent("b.txt"))
                try story.activeChat().storySetMode(codex ? "approveForMe" : "acceptEdits")
                Self.note(story, "folder \(story.folder.path)")
                Self.note(story, "before: \(Self.files(story))")
            },
            Send("Reply only OK."), Self.turns(1),
            Send(Self.ask("a.txt", "alpha one")), Self.turns(2),
            Send(Self.ask("b.txt", "bravo two")), Self.turns(3), WaitIdle(),
            Expect("the CLI edited both", timeout: .seconds(60), found: { Self.files($0) }) { story in
                RestoreStory.read(story, "a.txt")?.contains("alpha one") == true && RestoreStory.read(story, "b.txt")?.contains("bravo two") == true
            },
            Do("noted") { story in Self.note(story, "after the turns: \(Self.files(story))") },
            Press(Locator.userMessage(2).action(.rollback)),
            Press(Locator.userMessage(2).action(.rollback)),
            RestoreStory.pinned(within: 60),
            WaitForElement(RestoreStory.button, timeout: .seconds(60)),
            Do("the offer noted") { story in
                let offer = try story.activeChat().restoreOffer
                Self.note(story, "offer: \(offer?.items.map { "\($0.kind.rawValue) \(($0.path as NSString).lastPathComponent)" } ?? [])")
            },
            Press(RestoreStory.button),
            WaitForElement(.id(StoryID.Ask.card)),
            Press(.id(StoryID.Ask.choice("Restore"))),
            Until("both back as they were", timeout: .seconds(60)) { story in
                RestoreStory.read(story, "a.txt") == "alpha\n" && RestoreStory.read(story, "b.txt") == "bravo\n"
            },
            Expect.rows("it says so") { rows in rows.contains { $0.text == "Restored 2 files." } },
            Do("the result noted") { story in
                let said = (story.app.chat?.rows ?? []).last { $0.text.hasPrefix("Restored") }?.text ?? "-"
                Self.note(story, "after the restore: \(Self.files(story)) — exact pre-images")
                Self.note(story, "notice: \(said)")
            },
        ]
    }
}
