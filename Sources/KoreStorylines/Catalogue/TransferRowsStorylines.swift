import AppKit
import KoreUI

// The explorer's transfer rows (the owner, 2026-12-05: "Lost mybox·10% before it answered"): each
// lays out cleanly in every state (going, waiting, paused, failed with Retry and ✕ or Cancel,
// lost), none drawn over another, also as a row turns from one state to the next.

/// The ids made here, ended as the storyline ends.
private final class TransferIDs {
    var all: [String: UUID] = [:]
}

/// Six rows at once, shown (the bar under the pointer), none over another and each inside the bar.
private struct RowsApart: Step {
    let count: Int
    var label: String { "\(count) rows, none over another" }

    func run(_ story: StoryContext) async throws {
        try await Expect(label, found: { _ in Self.frames(count).map { "\($0.map { "\(Int($0.minY))–\(Int($0.maxY))" } ?? "none")" }.joined(separator: ", ") }) { _ in
            let frames = Self.frames(count).compactMap { $0 }
            guard frames.count == count, let bar = StoryElement(StoryID.Explorer.transferBar)?.frame else { return false }
            for (index, frame) in frames.enumerated() {
                guard bar.insetBy(dx: -1, dy: -1).contains(frame) else { return false }
                for other in frames[(index + 1)...] where frame.insetBy(dx: 0.5, dy: 0.5).intersects(other) { return false }
            }
            return true
        }.run(story)
    }

    @MainActor static func frames(_ count: Int) -> [CGRect?] {
        (0..<count).map { StoryElement(StoryID.Explorer.transferRow($0))?.frame }
    }
}

/// Two copies, then one done and the chat copy lost in the same fade: one row, its title, its
/// reason and its actions apart. Then six in mixed states, shown: apart, and still apart as one
/// fails.
final class TransferRowsStack: FilesStoryline {
    override class var tags: Set<Tag> { [.files] }
    override class var files: [(path: String, text: String)] { [("notes.txt", "n\n")] }

    override func steps() -> [any Step] {
        let ids: @MainActor @Sendable (StoryContext) -> TransferIDs = { $0.stash(TransferIDs.self) { TransferIDs() } }
        let lines: @MainActor @Sendable (StoryContext) -> String = { ($0.app.workspace?.storyTransferLines ?? []).joined(separator: " | ") }
        let make: @MainActor @Sendable (StoryContext, String, Int64, Int64, Bool) throws -> UUID = { story, title, bytes, total, pausable in
            guard let workspace = story.app.workspace else { throw StoryFailure.modelMissing("the window") }
            let id = workspace.storyTransfer(title, bytes: bytes, total: total, pausable: pausable)
            ids(story).all[title] = id
            story.atFinish { [weak workspace] in workspace?.storyForgetTransfer(id) }
            return id
        }
        let turn: @MainActor @Sendable (StoryContext, String, String, String, Bool) -> Void = { story, title, to, why, resumable in
            guard let id = ids(story).all[title] else { return }
            story.app.workspace?.storyTransferTurns(id, to: to, why: why, resumable: resumable)
        }
        return super.steps() + [
            ExplorerShown(),
            WaitForElement(.treeRow("notes.txt")),
            Do("Two copies going") { story in
                _ = try make(story, "Copying chat to mybox", 100, 1000, false)
                _ = try make(story, "Copying big.bin to mybox", 50, 1000, false)
            },
            WaitForElement(.id(StoryID.Explorer.transferBar)),
            Do("One done, the chat copy lost with its box, in one fade") { story in
                turn(story, "Copying big.bin to mybox", "gone", "", false)
                turn(story, "Copying chat to mybox", "failed", "Lost mybox before it answered", false)
            },
            Holds("never the folded line and the row at once, as one fades into the other") { _ in
                !(StoryElement(StoryID.Explorer.transferSummary) != nil && StoryElement(StoryID.Explorer.transferRow(0)) != nil)
            },
            Snapshot("transfer-switch"),
            Expect("one row: the lost copy, its reason", found: lines) { story in
                story.app.workspace?.storyTransferLines == ["Copying chat to mybox · Lost mybox before it answered"]
            },
            ExpectElement(.id(StoryID.Explorer.transfer("Retry")), .visible),
            ExpectElement(.id(StoryID.Explorer.transferDismiss), .visible),
            RowsApart(count: 1),
            Do("Five more, each in its own state") { story in
                _ = try make(story, "Copying NCDEX to mybox", 601_000_000, 2_120_000_000, true)
                let waiting = try make(story, "Copying data.csv to mybox", 300, 1000, false)
                story.app.workspace?.storyTransferTurns(waiting, to: "waiting")
                let paused = try make(story, "Copying photos to mybox", 700, 1000, true)
                story.app.workspace?.storyTransferTurns(paused, to: "paused")
                let stopped = try make(story, "Copying logs to mybox", 200, 1000, true)
                story.app.workspace?.storyTransferTurns(stopped, to: "failed", why: "It stopped.", resumable: true)
                _ = try make(story, "Copying notes to mybox", 0, 0, false)
            },
            Do("Every row shown, as under the pointer") { story in
                story.app.workspace?.storyExpandTransfers(true)
                story.atFinish { [weak workspace = story.app.workspace] in workspace?.storyExpandTransfers(false) }
            },
            WaitForElement(.id(StoryID.Explorer.transferRow(5))),
            RowsApart(count: 6),
            Snapshot("transfer-six"),
            Do("The big copy lost too, as the rows show") { story in
                turn(story, "Copying NCDEX to mybox", "failed", "Lost mybox before it answered", false)
            },
            Snapshot("transfer-six-switch"),
            RowsApart(count: 6),
        ]
    }
}
