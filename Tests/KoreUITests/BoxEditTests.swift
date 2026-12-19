import Foundation
import HostClient
import LinkProtocol
import Testing

@testable import KoreUI

@MainActor
struct BoxEditTests {
    private static func fake() -> BoxExplorerTests.FakeBox {
        let box = BoxExplorerTests.FakeBox()
        box.folders["/w"] = [FileEntry(name: "src", kind: .dir), FileEntry(name: "a.txt", kind: .file)]
        box.folders["/w/src"] = [FileEntry(name: "b.swift", kind: .file)]
        box.files["/w/a.txt"] = BoxFileRead(path: "/w/a.txt", kind: .text, size: 3, text: "hi\n", image: nil, truncated: false, stamp: FileStamp(size: 3, mtime: 5))
        box.files["/w/src/b.swift"] = BoxFileRead(
            path: "/w/src/b.swift", kind: .text, size: 4, text: "let\n", image: nil, truncated: false, stamp: FileStamp(size: 4, mtime: 5))
        return box
    }

    private func until(_ check: () -> Bool) async throws {
        let end = ContinuousClock.now + .seconds(30)
        while !check() {
            guard ContinuousClock.now < end else { throw CancellationError() }
            try await Task.sleep(for: .milliseconds(5))
        }
    }

    @Test func newRenameMoveAndTrashGoToTheBox() async throws {
        let box = Self.fake()
        let store = BoxExplorerStore(root: "/w", source: box)
        var moved: [(String, String)] = []
        var gone: [String] = []
        store.onMoved = { moved.append(($0, $1)) }
        store.onTrashed = { gone += $0 }
        await store.start()
        store.pickOnly("/w/src")
        store.startNew(folder: false)
        #expect(store.edit == .newFile(parent: "/w/src"))
        try await until { store.rows.contains { $0.kind == .newFile && $0.depth == 1 } && store.rows.contains { $0.id == "/w/src/b.swift" } }
        store.edit = nil
        #expect(try await store.create("c.swift", in: "/w/src", folder: false).get() == "/w/src/c.swift")
        #expect(store.selection == "/w/src/c.swift")
        #expect(store.rows.map(\.id).contains("/w/src/c.swift"))
        if case .success = await store.create("B.swift", in: "/w/src", folder: false) { Issue.record("a taken name went") }
        #expect(BoxExplorerStore.refusal("a/b") != nil)
        #expect(try await store.rename("/w/a.txt", to: "b.txt").get() == "/w/b.txt")
        #expect(moved.last! == ("/w/a.txt", "/w/b.txt"))
        #expect(await store.move(["/w/b.txt"], into: "/w/src") == nil)
        #expect(store.rows.map(\.id).contains("/w/src/b.txt"))
        store.pickOnly("/w/src/b.txt")
        #expect(await store.trash(["/w/src/b.txt"]) == nil)
        #expect(box.trashed == ["/w/src/b.txt"])
        #expect(gone == ["/w/src/b.txt"])
        #expect(store.selection == nil)
        box.refuseEdits = "Can't move it to the trash on this box."
        #expect(await store.trash(["/w/src"]) == "Can't move it to the trash on this box.")
        #expect(store.rows.map(\.id).contains("/w/src"))
    }

    @Test func aChosenRowTheTreeNoLongerShowsStillGoes() async throws {
        let store = BoxExplorerStore(root: "/w", source: Self.fake())
        await store.start()
        store.expand("/w/src")
        try await until { store.rows.contains { $0.id == "/w/src/b.swift" } }
        store.pickOnly("/w/a.txt")
        store.pickToggle("/w/src/b.swift")
        store.collapse("/w/src")
        #expect(!store.rows.contains { $0.id == "/w/src/b.swift" })
        #expect(store.chosenTops == ["/w/a.txt", "/w/src/b.swift"])
        store.pickToggle("/w/src")
        #expect(Set(store.chosenTops) == ["/w/a.txt", "/w/src"])
    }

    @Test func choosingSeveralWorksAsTheFilesExplorer() async {
        let box = Self.fake()
        let store = BoxExplorerStore(root: "/w", source: box)
        await store.start()
        store.pickOnly("/w/src")
        store.pickRange(to: "/w/a.txt")
        #expect(store.chosenTops == ["/w/src", "/w/a.txt"])
        store.pickToggle("/w/src")
        #expect(store.chosenTops == ["/w/a.txt"])
        #expect(store.targetFolder() == "/w")
    }

    @Test func theOpenFoldersAreWatchedAndTheirChangesShow() async throws {
        let box = Self.fake()
        let store = BoxExplorerStore(root: "/w", source: box)
        var changed: Set<String> = []
        store.onChanged = { changed.formUnion($0.folders) }
        await store.start()
        try await until { box.watched.values.contains(["/w"]) }
        store.expand("/w/src")
        try await until { box.watched.values.contains(["/w", "/w/src"]) }
        #expect(store.watching)
        box.folders["/w/src"]?.append(FileEntry(name: "new.swift", kind: .file))
        box.say(["/w/src"])
        try await until { store.rows.map(\.id).contains("/w/src/new.swift") }
        #expect(changed == ["/w/src"])
        store.collapse("/w/src")
        try await until { box.watched.values.contains(["/w"]) }
        store.stop()
        try await until { box.watched.isEmpty }
    }

    @Test func aDropFromThisMacUploadsAndAskedNamesKeepBoth() async {
        let box = Self.fake()
        let store = BoxExplorerStore(root: "/w", source: box)
        await store.start()
        let failure = await store.upload([("a.txt", Data("new".utf8)), ("d.txt", Data("d".utf8))], into: "/w") { _ in .keepBoth }
        #expect(failure == nil)
        #expect(box.files["/w/a copy.txt"]?.text == "new")
        #expect(box.files["/w/a.txt"]?.text == "hi\n")
        #expect(box.files["/w/d.txt"]?.text == "d")
    }

    @Test func aSaveChecksTheBoxAndAConflictAsks() async throws {
        let box = Self.fake()
        let document = FileDocument(box: "/w/a.txt", source: box, standIn: URL(fileURLWithPath: "/fakebox/w/a.txt"))
        document.load()
        try await until { document.loaded }
        #expect(!document.readOnly)
        document.storage.replaceCharacters(in: NSRange(location: 0, length: 2), with: "hello")
        document.edited()
        #expect(document.isDirty)
        document.save()
        try await until { !document.isDirty }
        #expect(box.files["/w/a.txt"]?.text == "hello\n")
        box.files["/w/a.txt"] = BoxFileRead(path: "/w/a.txt", kind: .text, size: 6, text: "theirs", image: nil, truncated: false, stamp: FileStamp(size: 6, mtime: 99))
        document.storage.replaceCharacters(in: NSRange(location: 0, length: 0), with: "mine ")
        document.edited()
        document.save()
        try await until { document.notice == .changed }
        #expect(box.files["/w/a.txt"]?.text == "theirs")
        document.keepMine()
        try await until { document.notice == nil && !document.isDirty }
        #expect(box.files["/w/a.txt"]?.text == "mine hello\n")
        box.files["/w/a.txt"] = BoxFileRead(path: "/w/a.txt", kind: .text, size: 2, text: "t2", image: nil, truncated: false, stamp: FileStamp(size: 2, mtime: 200))
        document.reloadFromBox()
        try await until { document.storage.string == "t2" }
        #expect(!document.isDirty)
    }

    @Test func closingDuringASaveStillSendsTheNewestTextAndSaveNeverOverwritesAConflict() async throws {
        let box = Self.fake()
        let document = FileDocument(box: "/w/a.txt", source: box, standIn: URL(fileURLWithPath: "/fakebox/w/a.txt"))
        document.load()
        try await until { document.loaded }
        let (opened, open) = AsyncStream<Void>.makeStream()
        box.writeGate = Task { for await _ in opened { return } }
        document.storage.replaceCharacters(in: NSRange(location: 0, length: 2), with: "first")
        document.edited()
        #expect(document.save())
        document.storage.replaceCharacters(in: NSRange(location: 0, length: 5), with: "newest")
        document.edited()
        #expect(document.save())
        document.closeAutoSave()
        open.finish()
        try await until { box.files["/w/a.txt"]?.text == "newest\n" }
        #expect(!document.isDirty)

        box.writeGate = nil
        box.files["/w/a.txt"] = BoxFileRead(path: "/w/a.txt", kind: .text, size: 6, text: "theirs", image: nil, truncated: false, stamp: FileStamp(size: 6, mtime: 99))
        document.resumeAutoSave()
        document.reloadFromBox()
        try await until { document.storage.string == "theirs" }
        box.files["/w/a.txt"] = BoxFileRead(path: "/w/a.txt", kind: .text, size: 5, text: "agent", image: nil, truncated: false, stamp: FileStamp(size: 5, mtime: 120))
        document.storage.replaceCharacters(in: NSRange(location: 0, length: 0), with: "mine ")
        document.edited()
        document.save()
        try await until { document.notice == .changed }
        #expect(!document.save())
        #expect(box.files["/w/a.txt"]?.text == "agent" && document.notice == .changed && document.isDirty)
    }

    @Test func changesShowAtOnceAndGoBackWhenTheBoxRefuses() async throws {
        let box = Self.fake()
        let store = BoxExplorerStore(root: "/w", source: box)
        await store.start()
        box.refuseEdits = "Can't move it there on this box."
        box.lag = .milliseconds(100)
        let renaming = Task { await store.rename("/w/a.txt", to: "z.txt") }
        try await until { store.rows.map(\.name).contains("z.txt") }
        _ = await renaming.value
        #expect(store.rows.map(\.name).contains("a.txt"))
        #expect(!store.rows.map(\.name).contains("z.txt"))
        #expect(store.problem == "Can't move it there on this box.")
        let trashing = Task { await store.trash(["/w/a.txt"]) }
        try await until { !store.rows.map(\.name).contains("a.txt") }
        _ = await trashing.value
        #expect(store.rows.map(\.name).contains("a.txt"))
    }

    @Test func aFileReadAgainUnchangedCostsNoText() async throws {
        let box = Self.fake()
        let document = FileDocument(box: "/w/a.txt", source: box, standIn: URL(fileURLWithPath: "/fakebox/w/a.txt"))
        document.load()
        try await until { document.loaded }
        let revision = document.revision
        document.reloadFromBox()
        try await until { box.reads == 2 }
        try await Task.sleep(for: .milliseconds(20))
        #expect(document.revision == revision)
        #expect(document.preview != nil)
        let store = BoxExplorerStore(root: "/w", source: box)
        await store.start()
        #expect(BoxChange(folders: ["/w"], names: ["/w": ["a.txt"]]).paths == ["/w/a.txt"])
    }
}
