import Foundation
import Testing

@testable import KoreCore

/// "Restore files too": the copies a chat keeps of its turns' files (bounded), and a restore after
/// a rollback, which puts back only what no one changed since, inside the chat's folder, with what
/// it replaces or removes in the Trash. All in a scratch folder with a Trash of its own.
@Suite("File restore", .serialized)
struct FileRestoreTests {
    final class Scratch: @unchecked Sendable {
        let base: URL
        let folder: URL
        let trash: URL
        /// What went to the Trash, by its name there.
        var trashed: [URL] = []

        init() throws {
            base = FileManager.default.temporaryDirectory.appendingPathComponent("file-restore-\(UUID().uuidString.prefix(8))", isDirectory: true)
            folder = base.appendingPathComponent("work", isDirectory: true)
            trash = base.appendingPathComponent("trash", isDirectory: true)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            try FileManager.default.createDirectory(at: trash, withIntermediateDirectories: true)
        }

        /// A chat's kept turns, in this scratch folder.
        func history() -> FileHistory { FileHistory(session: "s-" + UUID().uuidString, base: base.appendingPathComponent("history", isDirectory: true)) }

        /// The Trash, here.
        var toTrash: @Sendable (URL) throws -> Void {
            { [self] url in
                let to = trash.appendingPathComponent("\(trashed.count)-" + url.lastPathComponent)
                try FileManager.default.moveItem(at: url, to: to)
                trashed.append(to)
            }
        }

        func finish() { try? FileManager.default.removeItem(at: base) }

        func path(_ name: String) -> String { folder.appendingPathComponent(name).path }
        func write(_ name: String, _ text: String) throws {
            try FileManager.default.createDirectory(at: folder.appendingPathComponent(name).deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data(text.utf8).write(to: folder.appendingPathComponent(name))
        }
        func read(_ name: String) -> String? { FileManager.default.contents(atPath: path(name)).map { String(decoding: $0, as: UTF8.self) } }
    }

    /// A turn that sets each file to its new text (nil: removes it), kept as a backend keeps it.
    @discardableResult
    private func turn(_ history: FileHistory, _ scratch: Scratch, key: String, message: String? = nil, _ edits: [String: String?]) throws
        -> TurnFileRecord
    {
        var files: [TurnFileRecord.File] = []
        for (name, text) in edits.sorted(by: { $0.key < $1.key }) {
            let path = scratch.path(name)
            let before: TurnFileRecord.Before = FileManager.default.contents(atPath: path).map { history.keep($0).map { .kept($0) } ?? .none } ?? .absent
            if let text { try scratch.write(name, text) } else { try FileManager.default.removeItem(atPath: path) }
            files.append(.init(path: path, before: before, after: FileRestore.hash(path)))
        }
        let record = TurnFileRecord(key: key, message: message, at: .now, files: files)
        history.append(record)
        return record
    }

    @Test func aRestorePutsBackChangedMadeAndDeletedFilesWithTheReplacedInTheTrash() async throws {
        let scratch = try Scratch()
        defer { scratch.finish() }
        let history = scratch.history()
        try scratch.write("a.txt", "alpha\n")
        try scratch.write("gone.txt", "kept words\n")
        try turn(history, scratch, key: "t0", message: "m0", ["a.txt": "alpha 0\n"])
        try turn(history, scratch, key: "t1", message: "m1", ["a.txt": "beta\n", "new/b.txt": "made\n"])
        try turn(history, scratch, key: "t2", message: "m2", ["a.txt": "gamma\n", "gone.txt": nil])
        // Back to before m1: t1 and t2 are cut, t0 stays.
        #expect(history.cut(message: "m1"))
        #expect(history.records.map(\.key) == ["t0"])
        let plan = await history.plan(in: scratch.folder)
        #expect(Set(plan.items) == [
            .init(path: scratch.path("a.txt"), kind: .changed), .init(path: scratch.path("new/b.txt"), kind: .made),
            .init(path: scratch.path("gone.txt"), kind: .deleted),
        ])
        #expect(plan.skipped.isEmpty)
        let done = await history.restore(in: scratch.folder, trash: scratch.toTrash)
        #expect(done.items.count == 3 && done.skipped.isEmpty)
        // As they were before m1, exactly.
        #expect(scratch.read("a.txt") == "alpha 0\n")
        #expect(scratch.read("new/b.txt") == nil)
        #expect(scratch.read("gone.txt") == "kept words\n")
        // Nothing deleted: what it replaced or removed is in the Trash.
        let inTrash = Set(scratch.trashed.compactMap { FileManager.default.contents(atPath: $0.path).map { String(decoding: $0, as: UTF8.self) } })
        #expect(inTrash == ["gamma\n", "made\n"])
        // Used up.
        #expect(!history.hasCut)
        #expect(await history.plan(in: scratch.folder).isEmpty)
    }

    @Test func aFileChangedSinceIsLeftAndListed() async throws {
        let scratch = try Scratch()
        defer { scratch.finish() }
        let history = scratch.history()
        try scratch.write("a.txt", "one\n")
        try scratch.write("b.txt", "two\n")
        try turn(history, scratch, key: "t1", message: "m1", ["a.txt": "one edited\n", "b.txt": "two edited\n"])
        // The owner edits b.txt after the turn.
        try scratch.write("b.txt", "the owner's words\n")
        history.cut(message: "m1")
        let plan = await history.plan(in: scratch.folder)
        #expect(plan.items == [.init(path: scratch.path("a.txt"), kind: .changed)])
        #expect(plan.skipped == [.init(path: scratch.path("b.txt"), why: .changedSince)])
        // And between the plan and the restore: checked again just before.
        try scratch.write("a.txt", "changed meanwhile\n")
        let done = await history.restore(in: scratch.folder, trash: scratch.toTrash)
        #expect(done.items.isEmpty)
        #expect(Set(done.skipped.map(\.why)) == [.changedSince])
        #expect(scratch.read("a.txt") == "changed meanwhile\n" && scratch.read("b.txt") == "the owner's words\n")
        #expect(scratch.trashed.isEmpty)
    }

    @Test func aFileOutsideTheFolderIsLeftAndListed() async throws {
        let scratch = try Scratch()
        defer { scratch.finish() }
        let history = scratch.history()
        let outside = scratch.base.appendingPathComponent("outside.txt")
        try Data("out\n".utf8).write(to: outside)
        let before = history.keep(Data("out\n".utf8)).map { TurnFileRecord.Before.kept($0) } ?? .none
        try Data("out edited\n".utf8).write(to: outside)
        history.append(.init(key: "t1", message: "m1", at: .now, files: [.init(path: outside.path, before: before, after: FileRestore.hash(outside.path))]))
        history.cut(message: "m1")
        let done = await history.restore(in: scratch.folder, trash: scratch.toTrash)
        #expect(done.items.isEmpty && done.skipped == [.init(path: outside.path, why: .outside)])
        #expect(String(decoding: try Data(contentsOf: outside), as: UTF8.self) == "out edited\n")
    }

    @Test func theCopiesAreBoundedByTurnsBytesAndFileSize() async throws {
        let scratch = try Scratch()
        defer { scratch.finish() }
        let history = scratch.history()
        // 25 turns that each change a file: the last 20 stay, the oldest go with their copies.
        try scratch.write("a.txt", "v0\n")
        for n in 1...25 { try turn(history, scratch, key: "t\(n)", ["a.txt": "v\(n)\n"]) }
        #expect(history.records.map(\.key) == (6...25).map { "t\($0)" })
        let blobs = try FileManager.default.contentsOfDirectory(atPath: history.blobs.path)
        #expect(blobs.count == 20)
        // Turns with no files are kept as places only: they don't use up the 20.
        for n in 26...30 { history.append(.init(key: "t\(n)", message: nil, at: .now, files: [])) }
        #expect(history.records.filter { !$0.files.isEmpty }.count == 20)
        // A file over 10 MB has no copy: a restore lists it.
        let big = Data(repeating: 0x61, count: FileRestore.maxFile + 1)
        #expect(history.keep(big) == nil)
        // 50 MB of copies at most: six 9 MB files in six turns keep the newest five.
        let other = scratch.history()
        for n in 1...6 {
            try scratch.write("big\(n).bin", String(repeating: Character(UnicodeScalar(UInt8(64 + n))), count: 9 << 20))
            try turn(other, scratch, key: "b\(n)", ["big\(n).bin": "small\n"])
        }
        #expect(other.records.map(\.key) == (2...6).map { "b\($0)" })
        #expect(try FileManager.default.contentsOfDirectory(atPath: other.blobs.path).count == 5)
    }

    @Test func aCutIsFoundByItsMessageOrTurnAndNeverPastWhatsKept() throws {
        let scratch = try Scratch()
        defer { scratch.finish() }
        let history = scratch.history()
        try turn(history, scratch, key: "t1", message: "m1", ["a.txt": "1\n"])
        try turn(history, scratch, key: "t2", message: "m2", ["a.txt": "2\n"])
        // Unknown (older than what's kept): nothing offered.
        #expect(!history.cut(message: "m0"))
        #expect(history.records.count == 2)
        // By Codex's turn id.
        #expect(history.cut(key: "t2"))
        #expect(history.records.map(\.key) == ["t1"])
        // The chat closed: its copies go.
        history.drop()
        #expect(!FileManager.default.fileExists(atPath: history.folder.path))
    }

    @Test func linuxTrashKeepsTheFileAndWhereItWas() throws {
        let scratch = try Scratch()
        defer { scratch.finish() }
        let trash = scratch.base.appendingPathComponent("xdg-trash", isDirectory: true)
        try scratch.write("a.txt", "first\n")
        try FreedesktopTrash.put(scratch.folder.appendingPathComponent("a.txt"), into: trash)
        try scratch.write("a.txt", "second\n")
        try FreedesktopTrash.put(scratch.folder.appendingPathComponent("a.txt"), into: trash)
        #expect(scratch.read("a.txt") == nil)
        let names = try FileManager.default.contentsOfDirectory(atPath: trash.appendingPathComponent("files").path).sorted()
        #expect(names == ["a 2.txt", "a.txt"])
        let info = try String(contentsOf: trash.appendingPathComponent("info/a.txt.trashinfo"), encoding: .utf8)
        #expect(info.hasPrefix("[Trash Info]\nPath=") && info.contains("/work/a.txt") && info.contains("DeletionDate="))
    }

    /// A file the restore can't make (a read-only folder) is listed with why, never claimed:
    /// a copy that couldn't be kept, and a Linux Trash entry that couldn't be written.
    @Test func aFileThatCantBeMadeIsListedNotClaimed() async throws {
        let scratch = try Scratch()
        let history = scratch.history()
        _ = history.keep(Data("first\n".utf8))
        let infoFolder = scratch.base.appendingPathComponent("xdg-trash/info", isDirectory: true)
        try FileManager.default.createDirectory(at: infoFolder, withIntermediateDirectories: true)
        for folder in [history.blobs, infoFolder] { try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: folder.path) }
        defer {
            for folder in [history.blobs, infoFolder] { try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: folder.path) }
            scratch.finish()
        }
        // The copy: none made, so none claimed; the turn says so and a restore lists it.
        try scratch.write("a.txt", "alpha\n")
        try turn(history, scratch, key: "t1", message: "m1", ["a.txt": "alpha edited\n"])
        #expect(history.records.first?.files.first?.before == TurnFileRecord.Before.none)
        // The Trash entry: no entry, so the file it would replace stays and isn't restored.
        let other = scratch.history()
        try scratch.write("b.txt", "bravo\n")
        try turn(other, scratch, key: "t2", message: "m2", ["b.txt": "bravo edited\n"])
        #expect(history.cut(message: "m1") && other.cut(message: "m2"))
        let a = await history.restore(in: scratch.folder, trash: scratch.toTrash)
        #expect(a.items.isEmpty && a.skipped == [.init(path: scratch.path("a.txt"), why: .noCopy)])
        let trash = infoFolder.deletingLastPathComponent()
        let b = await other.restore(in: scratch.folder, trash: { try FreedesktopTrash.put($0, into: trash) })
        #expect(b.items.isEmpty && b.skipped == [.init(path: scratch.path("b.txt"), why: .failed)])
        #expect(scratch.read("a.txt") == "alpha edited\n" && scratch.read("b.txt") == "bravo edited\n")
        #expect(((try? FileManager.default.contentsOfDirectory(atPath: trash.appendingPathComponent("files").path)) ?? []).isEmpty)
    }

    // MARK: Codex's patches turned back

    @Test func aDiffTurnsBackExactly() throws {
        let after = Data("one\nTWO\nthree\nfour\nfive\nsix\n".utf8)
        let diff = "@@ -1,3 +1,3 @@\n one\n-two\n+TWO\n three\n@@ -5,2 +5,2 @@\n five\n-6\n+six\n"
        #expect(ReverseDiff.before(after, diff: diff).map { String(decoding: $0, as: UTF8.self) } == "one\ntwo\nthree\nfour\nfive\n6\n")
        // Lines removed (no new ones), and "\ No newline at end of file".
        #expect(ReverseDiff.before(Data("a\nc\n".utf8), diff: "@@ -1,3 +1,2 @@\n a\n-b\n c\n").map { String(decoding: $0, as: UTF8.self) } == "a\nb\nc\n")
        #expect(ReverseDiff.before(Data("a\nb\n".utf8), diff: "@@ -1,2 +1,2 @@\n a\n-b\n\\ No newline at end of file\n+b\n").map { String(decoding: $0, as: UTF8.self) } == "a\nb")
        #expect(ReverseDiff.before(Data("x\n".utf8), diff: "@@ -0,0 +1 @@\n+x\n").map { String(decoding: $0, as: UTF8.self) } == "")
        // A file that changed again since: the diff doesn't fit.
        #expect(ReverseDiff.before(Data("other\n".utf8), diff: "@@ -1 +1 @@\n-one\n+uno\n") == nil)
    }

    @Test func codexPatchesWalkBackFromTheFilesNow() throws {
        let scratch = try Scratch()
        defer { scratch.finish() }
        try scratch.write("a.txt", "v3\n")
        try scratch.write("moved.txt", "m2\n")
        let a = scratch.path("a.txt"), made = scratch.path("made.txt"), gone = scratch.path("gone.txt")
        let from = scratch.path("from.txt"), moved = scratch.path("moved.txt")
        let items: [JSONValue] = [
            .array([.object(["path": .string(a), "kind": .object(["type": .string("update")]), "diff": .string("@@ -1 +1 @@\n-v1\n+v2\n")])]),
            .array([
                .object(["path": .string(made), "kind": .object(["type": .string("add")]), "diff": .string("new\n")]),
                .object(["path": .string(gone), "kind": .object(["type": .string("delete")]), "diff": .string("old words\n")]),
                .object(["path": .string(from), "kind": .object(["type": .string("update"), "move_path": .string(moved)]), "diff": .string("@@ -1 +1 @@\n-m1\n+m2\n")]),
            ]),
            .array([.object(["path": .string(a), "kind": .object(["type": .string("update")]), "diff": .string("@@ -1 +1 @@\n-v2\n+v3\n")])]),
        ]
        let walked = ReverseDiff.patches(items)
        #expect(walked.order == [a, made, gone, from, moved])
        #expect(walked.states[a] == .content(Data("v1\n".utf8)))
        #expect(walked.states[made] == .absent)
        #expect(walked.states[gone] == .content(Data("old words\n".utf8)))
        #expect(walked.states[from] == .content(Data("m1\n".utf8)))
        #expect(walked.states[moved] == .absent)
    }
}
