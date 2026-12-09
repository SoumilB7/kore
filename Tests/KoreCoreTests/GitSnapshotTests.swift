import Foundation
import Testing

@testable import KoreCore

@Suite("git snapshots")
struct GitSnapshotTests {
    private func folder() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("snapshot-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    private func git(_ args: String..., in folder: URL) async {
        _ = await Git.run(Array(args), in: folder)
    }

    private func write(_ text: String, _ name: String, in folder: URL) throws {
        try text.write(to: folder.appendingPathComponent(name), atomically: true, encoding: .utf8)
    }

    @Test func aTurnsEditIsAChange() async throws {
        let dir = try folder()
        defer { try? FileManager.default.removeItem(at: dir) }
        await git("init", "-q", in: dir)
        try write("one\n", "notes.md", in: dir)
        let before = try #require(await GitSnapshot.take(dir))
        try write("one\ntwo\n", "notes.md", in: dir)
        let after = try #require(await GitSnapshot.take(dir))
        let changes = await before.changes(to: after)
        #expect(changes.map { $0.path.hasSuffix("notes.md") } == [true])
        #expect(changes.first?.added == 1)
    }

    @Test func aFolderMadeARepoLaterIsSeen() async throws {
        let dir = try folder()
        defer { try? FileManager.default.removeItem(at: dir) }
        #expect(await GitSnapshot.take(dir) == nil)
        await git("init", "-q", in: dir)
        try write("x\n", "a.txt", in: dir)
        #expect(await GitSnapshot.take(dir) != nil)
    }

    private func big(_ name: String, in folder: URL, size: Int = GitSnapshot.untrackedMax + 1) throws {
        let url = folder.appendingPathComponent(name)
        FileManager.default.createFile(atPath: url.path, contents: nil)
        let handle = try FileHandle(forWritingTo: url)
        try handle.truncate(atOffset: UInt64(size))
        try handle.close()
    }

    private func inTree(_ snapshot: GitSnapshot, _ name: String, in folder: URL) async -> Bool {
        await Git.run(["ls-tree", "--name-only", snapshot.treeId, "--", name], in: folder)?.output.isEmpty == false
    }

    @Test func aBigUntrackedFileIsLeftOutAndNeverHashed() async throws {
        let dir = try folder()
        defer { try? FileManager.default.removeItem(at: dir) }
        await git("init", "-q", in: dir)
        try write("one\n", "notes.md", in: dir)
        try big("data.bin", in: dir)
        let before = try #require(await GitSnapshot.take(dir))
        let (bin, notes) = (await inTree(before, "data.bin", in: dir), await inTree(before, "notes.md", in: dir))
        #expect(!bin && notes)
        let id = try #require(await Git.run(["hash-object", "--", "data.bin"], in: dir)).output.trimmingCharacters(in: .whitespacesAndNewlines)
        #expect(await Git.run(["cat-file", "-e", id], in: dir)?.status != 0, "no object of it")
        try big("data.bin", in: dir, size: GitSnapshot.untrackedMax + 2)
        try write("one\ntwo\n", "notes.md", in: dir)
        let after = try #require(await GitSnapshot.take(dir, after: before))
        #expect(await before.changes(to: after).map { URL(fileURLWithPath: $0.path).lastPathComponent } == ["notes.md"])
    }

    @Test func crossingTheCapInATurnReadsAsWhatTheTurnDid() async throws {
        let dir = try folder()
        defer { try? FileManager.default.removeItem(at: dir) }
        await git("init", "-q", in: dir)
        try write("small\n", "grows.bin", in: dir)
        try big("shrinks.bin", in: dir)
        let before = try #require(await GitSnapshot.take(dir))
        try big("grows.bin", in: dir)
        try write("small now\n", "shrinks.bin", in: dir)
        let after = try #require(await GitSnapshot.take(dir, after: before))
        let changes = await before.changes(to: after)
        #expect(changes.map { URL(fileURLWithPath: $0.path).lastPathComponent } == ["grows.bin"])
        #expect(changes.first?.kind == .update)
        let later = try #require(await GitSnapshot.take(dir))
        #expect(!(await inTree(later, "grows.bin", in: dir)))
    }

    @Test func aRepoMadeAgainInTheSameFolderStillSnapshots() async throws {
        let dir = try folder()
        defer { try? FileManager.default.removeItem(at: dir) }
        await git("init", "-q", in: dir)
        try write("x\n", "a.txt", in: dir)
        #expect(await GitSnapshot.take(dir) != nil)
        try FileManager.default.removeItem(at: dir.appendingPathComponent(".git"))
        await git("init", "-q", in: dir)
        try write("y\n", "b.txt", in: dir)
        let before = try #require(await GitSnapshot.take(dir))
        try write("z\n", "b.txt", in: dir)
        let after = try #require(await GitSnapshot.take(dir))
        #expect(await before.changes(to: after).map { $0.path.hasSuffix("b.txt") } == [true])
    }
}
