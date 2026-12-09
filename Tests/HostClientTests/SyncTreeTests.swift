import Foundation
@testable import HostClient
import KoreCore
@testable import KoreHost
@testable import LinkProtocol
import Testing

/// 0.3.14 (the owner: "a comparison between hashes … only diff goes back and forth … even lower of
/// a signature"): a synced folder compared by hash trees. A kore-host in this process, real folders
/// on both sides; rsync and the pipe are stand-ins that count (`SyncFlapTests.Rig`).
@MainActor
@Suite("sync by hash trees", .serialized, .timeLimit(.minutes(2)))
struct SyncTreeTests {
    typealias Rig = SyncFlapTests.Rig
    static let then = Date(timeIntervalSince1970: 1_800_000_000)

    func put(_ rig: Rig, _ path: String, _ text: String, mac: Bool = true, box: Bool = true, at date: Date? = then) throws {
        for side in [box ? rig.box.folder : nil, mac ? rig.mac : nil].compactMap({ $0 }) {
            let url = side.appendingPathComponent(path)
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data(text.utf8).write(to: url)
            if let date { try FileManager.default.setAttributes([.modificationDate: date], ofItemAtPath: url.path) }
        }
    }

    func touch(_ side: URL, _ count: Int) throws {
        let now = Date()
        for i in 0..<count {
            try FileManager.default.setAttributes([.modificationDate: now], ofItemAtPath: side.appendingPathComponent("src/module-\(i / 50)/file-\(i).swift").path)
        }
    }

    /// A whole-list moment, as after a drop longer than the box keeps a watch: the box lets it go,
    /// `meanwhile` happens, and the Mac is back; returns once that compare's round is done.
    func relist(_ rig: Rig, meanwhile: () throws -> Void = {}) async throws {
        let (lists, rounds) = (rig.sync.wholeLists, rig.sync.rounds)
        rig.connection.backoff = [.milliseconds(400)]
        rig.wire.live?.drop()
        #expect(await until { !rig.connection.isOnline })
        #expect(await until { !rig.box.host.parkedSyncs.isEmpty })
        for watch in rig.box.host.parkedSyncs.values { watch.stop() }
        rig.box.host.parkedSyncs = [:]
        try meanwhile()
        #expect(await until { rig.sync.wholeLists == lists + 1 && rig.sync.rounds > rounds && rig.sync.idle }, "\(rig.state)")
    }

    func boxHashes(_ rig: Rig) -> SyncHashCache { rig.box.host.hashes(HostDaemon.standard(rig.box.folder.path)) }

    @Test func equalRootsMoveNoEntries() async throws {
        let rig = try Rig(files: 400, stableAfter: .milliseconds(50))
        defer { rig.finish() }
        await rig.link()
        // No agreed list yet: everything differs, and the first compare lists it all, with hashes.
        #expect(rig.sync.treeRoots == 1 && rig.sync.treeFiles == 400, "\(rig.state)")
        let (bytes, asks) = (rig.sync.syncBytes, rig.sync.treeAsks)
        try await relist(rig)
        // Back after the box let its watch go: the roots match, nothing listed, nothing asked.
        #expect(rig.sync.treeRoots == 2 && rig.sync.treeEqual == 1)
        #expect(rig.sync.treeFiles == 400 && rig.sync.treeAsks == asks)
        let moved = rig.sync.syncBytes - bytes
        #expect(moved < 300, "the compare took \(moved) bytes")
        #expect(rig.wire.rsyncs == 0 && rig.wire.pipes == 0)
    }

    @Test func oneDeepChangeListsOneBranch() async throws {
        let rig = try Rig(files: 400, stableAfter: .milliseconds(50))
        defer { rig.finish() }
        try put(rig, "deep/a/b/c/notes.txt", "one\n")
        await rig.link()
        let (asks, files) = (rig.sync.treeAsks, rig.sync.treeFiles)
        try await relist(rig) {
            try put(rig, "deep/a/b/c/notes.txt", "two, longer\n", mac: false, at: nil)
        }
        // The root, then each folder down to the change: five asks, one file listed, one pulled.
        #expect(rig.sync.treeAsks - asks == 5 && rig.sync.treeFiles - files == 1, "\(rig.state)")
        #expect(rig.wire.rsyncs == 1, "\(rig.state)")
    }

    @Test func aFileTouchedButNotChangedMovesNothing() async throws {
        let rig = try Rig(files: 400, stableAfter: .milliseconds(50))
        defer { rig.finish() }
        await rig.link()
        // On the box: read again for a hash, and not said.
        let hashes = boxHashes(rig)
        let (bytes, read) = (rig.sync.syncBytes, hashes.hashed)
        try touch(rig.box.folder, 100)
        #expect(await until { hashes.hashed >= read + 100 })
        let flushed = await rig.connection.move(.syncFlush, ControlArgs(folder: rig.box.folder.path))
        #expect(flushed.ok)
        #expect(rig.sync.syncBytes == bytes, "\(rig.sync.syncBytes - bytes) bytes for 100 files touched on the box")
        // On the Mac: hashed here, the same as agreed: nothing goes.
        try touch(rig.mac, 100)
        #expect(await until { rig.sync.macHashed >= 100 && rig.sync.idle }, "\(rig.state)")
        #expect(rig.wire.rsyncs == 0 && rig.wire.pipes == 0 && rig.sync.syncBytes == bytes, "\(rig.state)")
        // And a whole-list moment after: the roots still match.
        try await relist(rig)
        #expect(rig.sync.treeEqual == 1 && rig.wire.rsyncs == 0, "\(rig.state)")
    }

    /// The owner's case: back after a drop longer than the box keeps a watch, on 10,000 files.
    @Test func aReconnectOnTenThousandFilesSaysOnlyTheRoot() async throws {
        var said: [String] = []
        for trees in [false, true] {
            let rig = try Rig(files: 10_000, stableAfter: .milliseconds(50))
            defer { rig.finish() }
            rig.sync.trees = trees
            // Bytes from the box only, which a late event from writing 20,000 files here can't add
            // to: no waiting for those to drain.
            await rig.link(settle: false)
            let (sync, link) = (rig.sync.syncBytes, rig.wire.bytesIn)
            try await relist(rig)
            let moved = rig.sync.syncBytes - sync
            said.append("\(trees ? "tree" : "list"): sync \(moved) B, link \(rig.wire.bytesIn - link) B")
            if trees { #expect(moved < 300, "\(said)") } else { #expect(moved > 10_000 * 40, "\(said)") }
        }
    }

    /// A box from before trees (no `syncTree`): the whole list, then size and time, as before.
    @Test func aBoxWithoutTreesListsAsBefore() async throws {
        let rig = try Rig(files: 400, stableAfter: .milliseconds(50))
        defer { rig.finish() }
        rig.sync.trees = false
        await rig.link()
        #expect(rig.sync.treeRoots == 0 && rig.sync.syncBytes > 400 * 40)
        let bytes = rig.sync.syncBytes
        try touch(rig.box.folder, 100)
        #expect(await until { rig.wire.rsyncs >= 1 && rig.sync.idle }, "\(rig.state)")
        #expect(rig.sync.syncBytes - bytes > 100 * 40)
        try await relist(rig)
        #expect(rig.sync.treeRoots == 0 && rig.sync.wholeLists == 2)
    }

    @Test func aCaseOnlyRenameOnTheBoxRenamesOnACaselessMac() async throws {
        let rig = try Rig(files: 50, stableAfter: .milliseconds(50))
        defer { rig.finish() }
        let caseless = try rig.mac.resourceValues(forKeys: [.volumeSupportsCaseSensitiveNamesKey]).volumeSupportsCaseSensitiveNames == false
        try put(rig, "docs/Readme.md", "hi\n")
        await rig.link()
        try await relist(rig) {
            try FileManager.default.moveItem(at: rig.box.folder.appendingPathComponent("docs/Readme.md"), to: rig.box.folder.appendingPathComponent("docs/README.md"))
        }
        let names = try FileManager.default.contentsOfDirectory(atPath: rig.mac.appendingPathComponent("docs").path)
        if caseless {
            #expect(names == ["README.md"], "\(rig.state)")
        } else {
            #expect(names.contains("README.md"), "\(rig.state)")
        }
    }

    @Test func ignoredFilesAndLinksStayOutOfTheTree() async throws {
        let rig = try Rig(files: 100, stableAfter: .milliseconds(50))
        defer { rig.finish() }
        await rig.link()
        let files = rig.sync.treeFiles
        try await relist(rig) {
            try put(rig, "debug.log", "noise\n", mac: false)
            try put(rig, ".git/HEAD", "ref\n", mac: false)
            try put(rig, "src/module-0/scratch.tmp", "tmp\n", mac: false)
            try FileManager.default.createSymbolicLink(
                atPath: rig.box.folder.appendingPathComponent("src/alias.swift").path, withDestinationPath: "module-0/file-0.swift")
        }
        #expect(rig.sync.treeEqual == 1 && rig.sync.treeFiles == files, "\(rig.state)")
        for name in ["debug.log", ".git", "src/module-0/scratch.tmp", "src/alias.swift"] {
            #expect(!FileManager.default.fileExists(atPath: rig.mac.appendingPathComponent(name).path), "\(name) came")
        }
    }

    @Test func aFileChangedOnBothKeepsBoth() async throws {
        let rig = try Rig(files: 50, stableAfter: .milliseconds(50))
        defer { rig.finish() }
        try put(rig, "notes/plan.md", "v1\n")
        await rig.link()
        try await relist(rig) {
            try put(rig, "notes/plan.md", "the box's edit\n", mac: false, at: nil)
            try put(rig, "notes/plan.md", "this Mac's own edit\n", box: false, at: nil)
        }
        #expect(rig.sync.notice?.hasPrefix("Kept both") == true, "\(rig.state)")
        #expect(rig.wire.rsyncs >= 1)
    }

    /// A change the box's watch hears before its first list went (a write from just before the
    /// watch began, said late under load) waits for the list, and isn't said when the list has it.
    @Test func aChangeHeardBeforeTheFirstListWaitsForIt() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("kore-firstlist-\(UUID().uuidString.prefix(8))")
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root.appendingPathComponent("a"), withIntermediateDirectories: true)
        try Data("one\n".utf8).write(to: root.appendingPathComponent("a/notes.txt"))
        var said: [[String: Any]] = []
        let watch = SyncWatch(folder: root.path, settle: 0.05) { data in
            if let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] { said.append(object) }
        }
        defer { watch.stop() }
        watch.hashes = SyncHashCache()
        watch.start()
        // Heard and flushed before the list, which is read off the main thread, can come back.
        watch.noted("a/notes.txt")
        watch.flushNow()
        #expect(await until { watch.unsettled == 0 })
        #expect(said.first?["tree"] != nil, "\(said)")
        let changes = said.filter { $0["all"] == nil }.flatMap { ($0["paths"] as? [[String: Any]]) ?? [] }
        #expect(changes.isEmpty, "\(changes)")
    }
}

/// The hash tree on its own.
@Suite("sync hash trees")
struct SyncFoldersTests {
    func stat(_ hash: String, size: Int64 = 10, mtime: Int64 = 1) -> SyncStat { SyncStat(size: size, mtime: mtime, hash: hash) }

    @Test func theSameFilesMakeTheSameRootWhateverTheOrderOrTimes() {
        let a = SyncFolders([("x/1", stat("A")), ("x/y/2", stat("B")), ("3", stat("C"))])
        let b = SyncFolders([("3", stat("C", mtime: 9)), ("x/y/2", stat("B", mtime: 7)), ("x/1", stat("A"))])
        #expect(a.root == b.root && a.count == 3)
        b.set("x/y/2", stat("B2"))
        #expect(a.root != b.root && a.digest("x/y") != b.digest("x/y") && a.digest("x") != b.digest("x"))
        b.set("x/y/2", stat("B"))
        #expect(a.root == b.root)
    }

    @Test func aFolderGoesWithItsLastFile() {
        let a = SyncFolders([("x/1", stat("A")), ("x/y/2", stat("B"))])
        let empty = SyncFolders([("x/1", stat("A"))])
        a.remove("x/y")
        #expect(a.digest("x/y") == nil && a.root == empty.root && a.count == 1)
        a.set("x/1", nil)
        #expect(a.digest("x") == nil && a.root == SyncFolders().root && a.count == 0)
    }

    @Test func withoutHashesTimesCount() {
        let a = SyncFolders([("f", SyncStat(size: 1, mtime: 1))])
        let b = SyncFolders([("f", SyncStat(size: 1, mtime: 2))])
        #expect(a.root != b.root)
        #expect(SyncStat.same(stat("A", mtime: 1), stat("A", mtime: 2)))
        #expect(!SyncStat.same(SyncStat(size: 1, mtime: 1), SyncStat(size: 1, mtime: 2)))
    }

    @Test func anAgreedFileStandsUnderTheFirstFolderNotListed() {
        let listing = SyncFolders.Listing(files: [:], folders: [:])
        let listed = ["": listing, "a": listing]
        let equal: Set<String> = ["a/same"]
        #expect(HostSync.agreedStands("a/same/f", listed: listed, equal: equal))
        #expect(HostSync.agreedStands("a/same/deeper/f", listed: listed, equal: equal))
        #expect(!HostSync.agreedStands("a/gone/f", listed: listed, equal: equal))
        #expect(!HostSync.agreedStands("a/f", listed: listed, equal: equal))
        #expect(!HostSync.agreedStands("f", listed: listed, equal: equal))
        #expect(HostSync.agreedStands("any/f", listed: [:], equal: [""]))
    }
}
