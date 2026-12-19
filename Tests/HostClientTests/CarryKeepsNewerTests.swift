import Foundation
@testable import HostClient
import KoreCore
import KoreHost
import LinkProtocol
import Testing

@MainActor
@Suite("carries keep an original that changed", .serialized)
struct CarryKeepsNewerTests {
    func scratch() throws -> String {
        let path = "/tmp/kck-\(UUID().uuidString.prefix(6))"
        try FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: true)
        return path
    }

    func text(_ path: String) -> String? { try? String(contentsOfFile: path, encoding: .utf8) }

    final class Trash: @unchecked Sendable {
        let lock = NSLock()
        var paths: [String] = []
        var fails = false
        let into: String
        init(into: String) { self.into = into }
        func take(_ path: String) throws {
            try lock.withLock {
                if fails { throw CocoaError(.fileWriteNoPermission) }
                paths.append(path)
                try FileManager.default.moveItem(atPath: path, toPath: into + "/" + UUID().uuidString)
            }
        }
    }

    @Test(arguments: ["v2: the owner's new paragraph\n", "v1 DRAFT\n"])
    func aRetryAfterTheOriginalChangedKeepsBoth(_ edit: String) async throws {
        let rig = try BoxRig()
        let connection = rig.connection()
        connection.retain()
        let mac = try scratch()
        defer {
            connection.release()
            rig.finish()
            try? FileManager.default.removeItem(atPath: mac)
        }
        #expect(await until { connection.isOnline })
        let bin = mac + "/fake-trash"
        try FileManager.default.createDirectory(atPath: bin, withIntermediateDirectories: true)
        let trash = Trash(into: bin)
        trash.fails = true
        let source = mac + "/notes.md"
        try Data("v1 draft\n".utf8).write(to: URL(fileURLWithPath: source))
        let journals = CarryJournals(directory: URL(fileURLWithPath: mac + "/transfers"))
        let box = CarryBox(alias: connection.alias, files: connection, ssh: try fakeSSH(rig.root))
        let first = FileCarry(items: [CarryItem(source: .mac(source))], into: .box(alias: "one", path: rig.folder.path), move: true,
            boxes: ["one": box], journals: journals)
        first.macTrash = { try trash.take($0) }
        let stayed = await first.run()
        #expect(stayed.failure?.contains("original stayed") == true, "\(stayed)")

        try Data(edit.utf8).write(to: URL(fileURLWithPath: source))
        trash.fails = false
        let retry = FileCarry(resuming: try #require(journals.load(first.id)), boxes: ["one": box], journals: journals)
        retry.macTrash = { try trash.take($0) }
        let kept = await retry.run()
        #expect(kept.failure?.contains("both are kept") == true, "\(kept)")
        #expect(trash.paths.isEmpty && text(source) == edit, "the newer original is never trashed")
        #expect(text(rig.folder.path + "/notes.md") == "v1 draft\n")
    }

    @Test func aRetryWithTheOriginalUnchangedFinishesTheMove() async throws {
        let rig = try BoxRig()
        let connection = rig.connection()
        connection.retain()
        let mac = try scratch()
        defer {
            connection.release()
            rig.finish()
            try? FileManager.default.removeItem(atPath: mac)
        }
        #expect(await until { connection.isOnline })
        let bin = mac + "/fake-trash"
        try FileManager.default.createDirectory(atPath: bin, withIntermediateDirectories: true)
        let trash = Trash(into: bin)
        trash.fails = true
        let source = mac + "/notes.md"
        try Data("v1 draft\n".utf8).write(to: URL(fileURLWithPath: source))
        let journals = CarryJournals(directory: URL(fileURLWithPath: mac + "/transfers"))
        let box = CarryBox(alias: connection.alias, files: connection, ssh: try fakeSSH(rig.root))
        let first = FileCarry(items: [CarryItem(source: .mac(source))], into: .box(alias: "one", path: rig.folder.path), move: true,
            boxes: ["one": box], journals: journals)
        first.macTrash = { try trash.take($0) }
        _ = await first.run()
        trash.fails = false
        let retry = FileCarry(resuming: try #require(journals.load(first.id)), boxes: ["one": box], journals: journals)
        retry.macTrash = { try trash.take($0) }
        let moved = await retry.run()
        #expect(moved.failure == nil && trash.paths == [source])
    }

    @Test func aReplaceWhoseLastStepFailsPutsTheOriginalBack() async throws {
        let mac = try scratch()
        defer { try? FileManager.default.removeItem(atPath: mac) }
        let (from, to, bin) = (mac + "/a", mac + "/b", mac + "/fake-trash")
        for folder in [from, to, bin] { try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true) }
        try Data("the owner's only copy\n".utf8).write(to: URL(fileURLWithPath: from + "/notes.md"))
        try Data("old\n".utf8).write(to: URL(fileURLWithPath: to + "/notes.md"))
        let journals = CarryJournals(directory: URL(fileURLWithPath: mac + "/transfers"))
        let carry = FileCarry(items: [CarryItem(source: .mac(from + "/notes.md"), replace: true)], into: .mac(to), move: true, boxes: [:], journals: journals)
        carry.macTrash = { path in
            try FileManager.default.moveItem(atPath: path, toPath: bin + "/" + UUID().uuidString)
            try Data("an app wrote it again\n".utf8).write(to: URL(fileURLWithPath: path))
        }
        let outcome = await carry.run()
        #expect(outcome.failure != nil)
        #expect(text(from + "/notes.md") == "the owner's only copy\n", "the original is back where it was")
        #expect(text(to + "/notes.md") == "an app wrote it again\n")
        #expect(((try? FileManager.default.contentsOfDirectory(atPath: to)) ?? []) == ["notes.md"], "nothing left hidden")
        #expect(journals.load(carry.id)?.items.first?.aside == nil)
    }
}
