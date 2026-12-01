import Foundation
import Testing

@testable import KoreCore
@testable import src

/// What a turn keeps for "Restore files too", through the backends' own `TurnFiles`: in a git repo
/// the turn's start snapshot (shell edits too); elsewhere Claude's `originalFile` and Codex's
/// patches turned back. Then a rollback's cut, restored exactly, the replaced files in a Trash here.
@Suite("Turn files kept for a restore")
struct TurnFilesRestoreTests {
    final class Scratch: @unchecked Sendable {
        let folder: URL
        let trash: URL
        var trashed: [String] = []

        init() throws {
            let base = FileManager.default.temporaryDirectory.appendingPathComponent("turn-restore-\(UUID().uuidString.prefix(8))", isDirectory: true)
            folder = base.appendingPathComponent("work", isDirectory: true)
            trash = base.appendingPathComponent("trash", isDirectory: true)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            try FileManager.default.createDirectory(at: trash, withIntermediateDirectories: true)
        }

        var toTrash: @Sendable (URL) throws -> Void {
            { [self] url in
                trashed.append(String(decoding: (try? Data(contentsOf: url)) ?? Data(), as: UTF8.self))
                try FileManager.default.moveItem(at: url, to: trash.appendingPathComponent(UUID().uuidString))
            }
        }

        func path(_ name: String) -> String { FileRestore.real(folder.appendingPathComponent(name).path) }
        func write(_ name: String, _ text: String) throws { try Data(text.utf8).write(to: folder.appendingPathComponent(name)) }
        func read(_ name: String) -> String? { FileManager.default.contents(atPath: path(name)).map { String(decoding: $0, as: UTF8.self) } }
        func remove(_ name: String) throws { try FileManager.default.removeItem(atPath: path(name)) }
        func finish() { try? FileManager.default.removeItem(at: folder.deletingLastPathComponent()) }
    }

    private func git(_ args: String..., in folder: URL) async { _ = await Git.run(Array(args), in: folder) }

    @Test func inARepoTheStartSnapshotHoldsTheFilesBefore() async throws {
        let scratch = try Scratch()
        defer { scratch.finish() }
        await git("init", "-q", in: scratch.folder)
        try scratch.write("a.txt", "alpha\n")
        try scratch.write("b.txt", "bravo\n")
        let session = "git-" + UUID().uuidString
        defer { FileHistory.drop(session) }
        let files = TurnFiles(folder: scratch.folder)
        // Turn 1 (kept, not cut): a small edit.
        files.begin()
        files.mark(message: "m1")
        await files.ready()
        try scratch.write("a.txt", "alpha 1\n")
        _ = await files.finish(key: "k1", session: session).value
        // Turn 2: an edit, a delete, a new file, all as a shell would (no tool says so).
        files.begin()
        files.mark(message: "m2")
        await files.ready()
        try scratch.write("a.txt", "alpha 2\n")
        try scratch.remove("b.txt")
        try scratch.write("c.txt", "charlie\n")
        let changes = await files.finish(key: "k2", session: session).value
        #expect(changes.count == 3)
        let history = FileHistory.of(session)
        #expect(history.records.map(\.message) == ["m1", "m2"])
        #expect(history.records.last?.git != nil)
        // Back to before m2.
        #expect(history.cut(message: "m2"))
        let plan = await history.plan(in: scratch.folder)
        #expect(Set(plan.items) == [
            .init(path: scratch.path("a.txt"), kind: .changed), .init(path: scratch.path("b.txt"), kind: .deleted),
            .init(path: scratch.path("c.txt"), kind: .made),
        ])
        let done = await history.restore(in: scratch.folder, trash: scratch.toTrash)
        #expect(done.items.count == 3 && done.skipped.isEmpty)
        #expect(scratch.read("a.txt") == "alpha 1\n" && scratch.read("b.txt") == "bravo\n" && scratch.read("c.txt") == nil)
        #expect(Set(scratch.trashed) == ["alpha 2\n", "charlie\n"])
    }

    @Test func outsideGitClaudesOriginalFileIsTheCopy() async throws {
        let scratch = try Scratch()
        defer { scratch.finish() }
        try scratch.write("a.txt", "alpha\n")
        let session = "claude-" + UUID().uuidString
        defer { FileHistory.drop(session) }
        let files = TurnFiles(folder: scratch.folder)
        files.begin()
        files.mark(message: "m1")
        await files.ready()
        // Edit (originalFile: what it found) and Write of a new file (originalFile: null).
        let a = scratch.folder.appendingPathComponent("a.txt").path, b = scratch.folder.appendingPathComponent("b.txt").path
        files.keep(a, before: Data("alpha\n".utf8))
        try scratch.write("a.txt", "beta\n")
        files.keep(b, before: nil)
        try scratch.write("b.txt", "new\n")
        // A second edit of a.txt in the turn: the first word on it stands.
        files.keep(a, before: Data("beta\n".utf8))
        try scratch.write("a.txt", "gamma\n")
        files.record([FileChange(path: a, kind: .update, hunks: []), FileChange(path: b, kind: .add, hunks: [])])
        _ = await files.finish(key: "k1", session: session).value
        let history = FileHistory.of(session)
        #expect(history.records.first?.git == nil)
        #expect(history.cut(message: "m1"))
        let done = await history.restore(in: scratch.folder, trash: scratch.toTrash)
        #expect(Set(done.items) == [.init(path: scratch.path("a.txt"), kind: .changed), .init(path: scratch.path("b.txt"), kind: .made)])
        #expect(scratch.read("a.txt") == "alpha\n" && scratch.read("b.txt") == nil)
    }

    /// Through Claude's translator: an Edit's `tool_use_result.originalFile` is the copy kept, and
    /// the turn is found by the message that started it.
    @Test func claudesTranslatorKeepsTheEditsOriginalFile() async throws {
        let scratch = try Scratch()
        defer { scratch.finish() }
        try scratch.write("a.txt", "alpha\n")
        let session = "claude-tr-" + UUID().uuidString
        defer { FileHistory.drop(session) }
        let translator = ClaudeTranslator(folder: scratch.folder, sessionId: session)
        translator.openTurn(.user)
        translator.files.mark(message: "u1")
        await translator.files.ready()
        let a = scratch.folder.appendingPathComponent("a.txt").path
        try scratch.write("a.txt", "beta\n")
        let result: JSONValue = .object([
            "filePath": .string(a), "oldString": .string("alpha"), "newString": .string("beta"), "originalFile": .string("alpha\n"),
            "structuredPatch": .array([.object(["oldStart": .number(1), "oldLines": .number(1), "newStart": .number(1), "newLines": .number(1),
                "lines": .array([.string("-alpha"), .string("+beta")])])]),
        ])
        let lines: [JSONValue] = [
            .object(["type": .string("assistant"), "message": .object(["id": .string("m1"), "content": .array([
                .object(["type": .string("tool_use"), "id": .string("toolu_E"), "name": .string("Edit"),
                    "input": .object(["file_path": .string(a), "old_string": .string("alpha"), "new_string": .string("beta")])]),
            ])])]),
            .object(["type": .string("user"), "message": .object(["content": .array([
                .object(["type": .string("tool_result"), "tool_use_id": .string("toolu_E"), "content": .string("updated")]),
            ])]), "tool_use_result": result]),
            .object(["type": .string("result"), "subtype": .string("success"), "is_error": .bool(false), "duration_ms": .number(1000)]),
        ]
        var followups: [ClaudeTranslator.Followup] = []
        for line in lines {
            translator.translate(ClaudeEvent(message: line))
            followups += translator.take().followups
        }
        for case .changes(_, _, let task) in followups { _ = await task.value }
        let history = FileHistory.of(session)
        #expect(history.records.map(\.message) == ["u1"])
        #expect(history.cut(message: "u1"))
        let done = await history.restore(in: scratch.folder, trash: scratch.toTrash)
        #expect(done.items == [.init(path: scratch.path("a.txt"), kind: .changed)])
        #expect(scratch.read("a.txt") == "alpha\n")
    }

    @Test func outsideGitCodexsPatchesTurnBack() async throws {
        let scratch = try Scratch()
        defer { scratch.finish() }
        try scratch.write("a.txt", "one\ntwo\n")
        let session = "codex-" + UUID().uuidString
        defer { FileHistory.drop(session) }
        let files = TurnFiles(folder: scratch.folder)
        files.begin()
        await files.ready()
        let a = scratch.folder.appendingPathComponent("a.txt").path, made = scratch.folder.appendingPathComponent("made.txt").path
        try scratch.write("a.txt", "one\nTWO\n")
        try scratch.write("made.txt", "fresh\n")
        let changes: JSONValue = .array([
            .object(["path": .string(a), "kind": .object(["type": .string("update")]), "diff": .string("@@ -1,2 +1,2 @@\n one\n-two\n+TWO\n")]),
            .object(["path": .string(made), "kind": .object(["type": .string("add")]), "diff": .string("fresh\n")]),
        ])
        files.record(FileChange.codex(changes))
        files.keepPatch(changes)
        _ = await files.finish(key: "turn-1", session: session).value
        let history = FileHistory.of(session)
        // Codex's rollback names the turn.
        #expect(history.cut(key: "turn-1"))
        let done = await history.restore(in: scratch.folder, trash: scratch.toTrash)
        #expect(done.items.count == 2 && done.skipped.isEmpty)
        #expect(scratch.read("a.txt") == "one\ntwo\n" && scratch.read("made.txt") == nil)
    }
}
