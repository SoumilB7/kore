import AppKit
import HostClient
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
                let waiting = try make(story, "Copying data.csv to mybox", 300, 1000, true)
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

/// Six chats pasted to mybox at once, then the ChangeManagement folder copied there (2026-12-05:
/// three of the six failed on the box's two-pipe cap, one was lost, and the folder sat on
/// "waiting for mybox" with nothing moving). Through this Mac's pipe slots two go at a time; the
/// rest say their turn ("Waiting · 2 copies ahead"), the folder what it waits on; each starts by
/// itself as one ends, and all seven land, none failed.
final class TransferRowsPasteSix: FilesStoryline {
    override class var tags: Set<Tag> { [.files] }
    override class var files: [(path: String, text: String)] { [("notes.txt", "n\n")] }

    /// The copies, their rows and their turn, as the engines run them (`PipeSlots`).
    @MainActor final class Copies {
        let slots = PipeSlots(perBox: 2)
        var rows: [(title: String, id: UUID)] = []
        var holding: [UUID] = []
        var landed: [String] = []
        var tasks: [Task<Void, Never>] = []
    }

    static let chats = ["Repos", "Deploy fix", "Arabic UI", "DB notes", "Slack", "Release"].map { "Copying “\($0)” to mybox" }
    static let folder = "Copying ChangeManagement to mybox"

    override func steps() -> [any Step] {
        let copies: @MainActor @Sendable (StoryContext) -> Copies = { $0.stash(Copies.self) { Copies() } }
        let lines: @MainActor @Sendable (StoryContext) -> String = { ($0.app.workspace?.storyTransferLines ?? []).joined(separator: " | ") }
        let line: @MainActor @Sendable (StoryContext, String) -> String? = { story, title in
            story.app.workspace?.storyTransferLines.first { $0.hasPrefix(title) }
        }
        return super.steps() + [
            ExplorerShown(),
            WaitForElement(.treeRow("notes.txt")),
            Do("Six chats pasted to mybox at once, then the folder copied there") { story in
                guard let workspace = story.app.workspace else { throw StoryFailure.modelMissing("the window") }
                let state = copies(story)
                for title in Self.chats + [Self.folder] {
                    let id = workspace.storyTransfer(title, bytes: 0, total: 1000)
                    story.atFinish { [weak workspace] in workspace?.storyForgetTransfer(id) }
                    state.rows.append((title, id))
                    // The folder counted first: its many files said until its turn and its bytes.
                    if title == Self.folder { workspace.storyTransferNote(id, "Reading 23,699 files…") }
                    state.tasks.append(Task { @MainActor [weak workspace] in
                        let got = await state.slots.take("mybox") { ahead in workspace?.storyTransferNote(id, PipeSlots.waitingLine(ahead)) }
                        guard got else { return }
                        workspace?.storyTransferNote(id, title == Self.folder ? "Reading 23,699 files…" : nil)
                        state.holding.append(id)
                    })
                }
                story.atFinish { for task in state.tasks { task.cancel() } }
            },
            Do("Every row shown, as under the pointer") { story in
                story.app.workspace?.storyExpandTransfers(true)
                story.atFinish { [weak workspace = story.app.workspace] in workspace?.storyExpandTransfers(false) }
            },
            WaitForElement(.id(StoryID.Explorer.transferRow(6))),
            Expect("two going, the rest each told its turn, the folder last", found: lines) { story in
                copies(story).holding.count == 2
                    && line(story, Self.chats[2])?.hasSuffix("Waiting · 2 copies ahead") == true
                    && line(story, Self.chats[5])?.hasSuffix("Waiting · 5 copies ahead") == true
                    && line(story, Self.folder)?.hasSuffix("Waiting · 6 copies ahead") == true
                    && !(story.app.workspace?.storyTransferLines ?? []).contains { $0.contains("can't be reached") || $0.contains("Lost") }
            },
            WaitIdle(), Snapshot("paste-six-waiting"),
            BoxStep("Each copy lands in turn, the next starting by itself") { story in
                let state = copies(story)
                let workspace = story.app.workspace
                while state.landed.count < 7 {
                    guard let id = state.holding.first, let row = state.rows.first(where: { $0.id == id }) else {
                        try await Task.sleep(for: .milliseconds(20))
                        continue
                    }
                    state.holding.removeFirst()
                    workspace?.storyTransferBytes(id, 500)
                    workspace?.storyTransferBytes(id, 1000)
                    workspace?.storyTransferDone(id)
                    state.landed.append(row.title)
                    state.slots.give("mybox")
                    try await Task.sleep(for: .milliseconds(30))
                }
            },
            Expect("all seven landed, in the order they were asked, none failed", found: lines) { story in
                copies(story).landed == Self.chats + [Self.folder]
                    && !(story.app.workspace?.storyTransferLines ?? []).contains { $0.contains("can't") || $0.contains("Lost") || $0.contains("stopped") }
            },
        ]
    }
}
