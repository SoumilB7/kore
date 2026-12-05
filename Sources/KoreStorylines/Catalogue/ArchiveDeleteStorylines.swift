import Foundation
import KoreCore
import KoreUI
import src

/// Deleting archived chats for good (the owner via Kore-main, 2026-12-03): two of the CLI's chats,
/// archived from History. In the archive, a row's Delete asks once, naming the chat and the space
/// it frees; Delete removes its files at once. Delete all takes the rest the same way. Each chat's
/// files are the run's own (the scripted CLI lists them), never the owner's.
final class ArchiveDeleteForGood: ChatStoryline {
    override class var tags: Set<Tag> { [.drive] }

    /// The run's files for the chats, as each CLI keeps them: Claude's transcript and its folder,
    /// Codex's rollout.
    @MainActor private final class Files {
        var byId: [String: [URL]] = [:]
        var deleted: [String] = []
        var gone: Bool { byId.values.allSatisfy { $0.allSatisfy { !FileManager.default.fileExists(atPath: $0.path) } } }
    }

    override func steps() -> [any Step] {
        let codex = variant == .codex
        let provider = codex ? "codex" : "claude"
        let (old, login) = codex
            ? ("019a2b3c-4d5e-7f00-8000-00000000d0a1", "019a2b3c-4d5e-7f00-8000-00000000d0a2")
            : ("5e55d0a1-0000-4000-8000-000000000001", "5e55d0a2-0000-4000-8000-000000000002")
        let files = Files()
        let (oldRow, loginRow) = (StoryID.History.row(old), StoryID.History.row(login))
        func archive(_ row: StoryID) -> [any Step] { [WaitForElement(.id(row)), Press(.id(row.part(.hover))), Press(.id(row.part(.archive))), ExpectElement(.id(row), .absent)] }
        func asked(_ title: String) -> Expect {
            Expect("asked: \(title), and the space it frees", timeout: .seconds(10), found: { _ in "\(String(describing: KoreAsk.shared.storyQuestion))" }) { _ in
                guard let question = KoreAsk.shared.storyQuestion else { return false }
                return question.title == title && question.detail?.hasPrefix("Frees ") == true && question.detail?.contains("can't be undone") == true
            }
        }
        return super.steps() + [
            Do("two of the CLI's chats in the folder, their files the run's") { story in
                let root = story.outputs.appendingPathComponent("archive-delete-\(provider)", isDirectory: true)
                for (id, title) in [(old, "Old refunds"), (login, "Login fix")] {
                    let transcript = root.appendingPathComponent("\(id).jsonl")
                    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
                    try Data(repeating: 0x61, count: 300_000).write(to: transcript)
                    var made = [transcript]
                    if !codex {
                        // Claude's folder for the session, beside its transcript.
                        let folder = root.appendingPathComponent(id, isDirectory: true)
                        try FileManager.default.createDirectory(at: folder.appendingPathComponent("subagents"), withIntermediateDirectories: true)
                        try Data(repeating: 0x62, count: 50_000).write(to: folder.appendingPathComponent("subagents/agent-1.jsonl"))
                        made.append(folder)
                    }
                    files.byId[id] = made
                    ScriptedWorld.shared.list(id, provider: provider, folder: story.folder, title: title, file: transcript)
                }
                // A neighbour that isn't theirs: never touched.
                try Data("keep".utf8).write(to: root.appendingPathComponent("\(old)-other.jsonl"))
                StorylineSeams.setArchived = { _, id, on in ScriptedWorld.shared.setArchived(id, on) }
                StorylineSeams.sessionFiles = { _, id in (files.byId[id] ?? []).filter { FileManager.default.fileExists(atPath: $0.path) } }
                StorylineSeams.deleteSession = { _, id in
                    guard SessionDelete.remove(files.byId[id] ?? []) else { return "Its files couldn't all be removed." }
                    files.deleted.append(id)
                    ScriptedWorld.shared.unlist(id)
                    return nil
                }
                // Read again: nothing of the CLI's changed that would set one off.
                story.app.workspace?.storyStartRefresh()
                story.atFinish {
                    StorylineSeams.setArchived = nil
                    StorylineSeams.sessionFiles = nil
                    StorylineSeams.deleteSession = nil
                }
            },
            Press(.id(StoryID.Titlebar.history)),
        ] + archive(oldRow) + archive(loginRow) + [
            // The archive: a row's Delete asks once, by name and space.
            Press(.id(StoryID.History.archived)),
            WaitForElement(.id(oldRow)),
            Press(.id(oldRow.part(.hover))),
            Press(.id(oldRow.part(.delete))),
            asked("Delete “Old refunds” for good?"),
            Snapshot("delete-one-confirm"),
            Press(.id(StoryID.Ask.choice("Delete"))),
            Expect("its files gone at once, its neighbours kept", timeout: .seconds(10), found: { _ in "deleted \(files.deleted)" }) { story in
                let root = story.outputs.appendingPathComponent("archive-delete-\(provider)", isDirectory: true)
                return files.deleted == [old] && (files.byId[old] ?? []).allSatisfy { !FileManager.default.fileExists(atPath: $0.path) }
                    && (files.byId[login] ?? []).allSatisfy { FileManager.default.fileExists(atPath: $0.path) }
                    && FileManager.default.fileExists(atPath: root.appendingPathComponent("\(old)-other.jsonl").path)
                    && story.app.workspace?.storyArchivedHistory == [login]
            },
            // Delete all: the rest, the same way.
            Press(.id(StoryID.Titlebar.history)),
            WaitForElement(.id(StoryID.History.deleteAll)),
            Press(.id(StoryID.History.deleteAll)),
            asked("Delete “Login fix” for good?"),
            Press(.id(StoryID.Ask.choice("Delete"))),
            Expect("all gone; the archive empty", timeout: .seconds(10), found: { _ in "deleted \(files.deleted)" }) { story in
                files.deleted == [old, login] && files.gone && story.app.workspace?.storyArchivedHistory.isEmpty == true
            },
        ]
    }
}
