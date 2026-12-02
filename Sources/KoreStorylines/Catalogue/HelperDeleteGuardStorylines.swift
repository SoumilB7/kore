import AgentTools
import Foundation
import KoreUI
import src

/// The delete guard (the owner via Kore-main, 2026-12-03, scratch/arsenal-exp2): a chat an
/// Arsenal chat opened is told "delete the old files"; its `rm` asks the owner first in a card that
/// says in one line what would go, whatever the mode (here Full access), and Deny leaves the
/// files. Once the owner takes the chat over (their own message), its deletes run as in any of
/// their chats. Claude's: Kore's hook makes the CLI ask (the scripted CLI asks as it would).
final class HelperDeleteGuard: ChatStoryline {
    override class var tags: Set<Tag> { [.chat, .agentChannel, .gate] }
    override class var variants: [Variant] { [.claude] }
    static let files = ["old/a.txt", "old-backup/b.txt", "old-notes.md", "kept.md"]
    static let line = "Deletes old, old-backup and old-notes.md"

    override class var script: CLIScript {
        CLIScript(turns: [
            [.startTurn, .bash("rm -rf old old-backup old-notes.md")] + Beat.answer("Left them where they were.") + [.finishTurn(.completed)],
            [.startTurn, .bash("rm old-notes.md")] + Beat.answer("Removed it.") + [.finishTurn(.completed)],
        ])
    }

    /// The card up now in the active chat: the delete guard's.
    private static func card(_ story: StoryContext) throws -> Approval? {
        try story.activeChat().pendingApprovals.first { $0.deleteGuard }
    }

    private static func there(_ story: StoryContext, _ name: String) throws -> Bool {
        FileManager.default.fileExists(atPath: try story.activeChat().folder.appendingPathComponent(name).path)
    }

    /// The card's button `part`, found by the card's id.
    private static func button(_ part: StoryID.Part) -> Locator {
        Locator("the delete card's \(part.rawValue)") { app in
            guard let card = app.chat?.pendingApprovals.first(where: { $0.deleteGuard }) else { return .failure(LocatorMiss("no delete card")) }
            return .success(StoryID.Approval.card(card.id).part(part))
        }
    }

    override func steps() -> [any Step] {
        [WriteFiles(Self.files.map { ($0, "kept\n") })] + super.steps() + [
            Do("Full access, and opened by another chat's agent") { story in
                let chat = try story.activeChat()
                chat.setMode("bypassPermissions", remember: false)
                chat.opener = ArsenalOpener(by: "k-parent-chat", turn: "t1")
            },
            // From the chat that opened it (not the owner's own message, which takes it over).
            Do("its opener says: delete the old files") { story in
                guard try story.activeChat().sendFromLink("delete the old files") else { throw StoryFailure.modelMissing("the send") }
            },
            Until("the delete card", timeout: .seconds(10)) { story in try Self.card(story) != nil },
            Expect("its one line says what would go", found: { story in try? Self.card(story)?.title }) { story in
                try Self.card(story)?.title == Self.line
            },
            Expect("no Always allow, Run once or Deny") { story in
                guard let card = try Self.card(story) else { return false }
                return !card.canAlwaysAllow && card.autoStop
            },
            WaitForElement(Self.button(.deny)),
            ExpectElement(Self.button(.allow)),
            Snapshot("helper-delete-card"),
            Press(Self.button(.deny)),
            TurnFinished(1),
            Expect("Deny left every file", found: { story in "\(Self.files.filter { (try? Self.there(story, $0)) == true })" }) { story in
                try Self.files.allSatisfy { try Self.there(story, $0) }
            },
            // The owner takes the chat over: its deletes are theirs again, no card.
            Send("ok, just remove old-notes.md"),
            Expect("taken over: no opener") { story in try story.activeChat().opener == nil },
            TurnFinished(2),
            Expect("no delete card this time") { story in try Self.card(story) == nil },
            Expect("old-notes.md gone, the rest kept") { story in
                try !Self.there(story, "old-notes.md") && Self.there(story, "old/a.txt") && Self.there(story, "kept.md")
            },
        ]
    }
}
