import Foundation
@testable import HostClient
import KoreCore
import Testing

@MainActor
@Suite("sync rounds only agree on what they read", .serialized)
struct SyncHonestTests {
    nonisolated static let then = Date(timeIntervalSince1970: 1_800_000_000)
    static var second: Int64 { Int64(then.timeIntervalSince1970) }

    struct Work {
        let root: URL
        var mac: URL { root.appendingPathComponent("mac") }
        var scratch: URL { root.appendingPathComponent("scratch") }
        var manifest: SyncManifest { SyncManifest(url: root.appendingPathComponent("m.tsv")) }
        var round: SyncRound { SyncRound(tree: SyncTree(root: mac), manifest: manifest, scratch: scratch, alias: "box", caseless: false) }

        init() throws {
            root = URL(fileURLWithPath: "/tmp/ksh-\(UUID().uuidString.prefix(6))")
            for url in [root.appendingPathComponent("mac"), root.appendingPathComponent("scratch")] {
                try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
            }
        }

        func put(_ path: String, _ text: String, at date: Date = SyncHonestTests.then) throws {
            let url = mac.appendingPathComponent(path)
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data(text.utf8).write(to: url)
            try FileManager.default.setAttributes([.modificationDate: date], ofItemAtPath: url.path)
        }

        func list(_ name: String, _ rows: [(String, SyncStat)]) -> URL {
            let url = root.appendingPathComponent(name)
            let writer = SyncLines.Writer(url)
            for (path, stat) in rows { writer.write(path, stat) }
            writer.close()
            return url
        }

        func agreed(_ rows: [(String, SyncStat)]) { _ = list("m.tsv", rows) }

        func hash(_ text: String) -> String {
            let url = root.appendingPathComponent("h-\(UUID().uuidString.prefix(4))")
            try? Data(text.utf8).write(to: url)
            return SyncHash.file(url) ?? ""
        }

        func text(_ url: URL) -> String { (try? String(contentsOf: url, encoding: .utf8)) ?? "" }
    }

    @Test func aBoxEditInTheSameSecondAndSizeIsPulledNotAgreed() throws {
        let w = try Work()
        defer { try? FileManager.default.removeItem(at: w.root) }
        try w.put("a.txt", "AAAA")
        w.agreed([("a.txt", SyncStat(size: 4, mtime: Self.second, hash: w.hash("AAAA")))])
        let box = w.list("box.tsv", [("a.txt", SyncStat(size: 4, mtime: Self.second, hash: w.hash("BBBB")))])
        let plan = w.round.whole(boxFile: box, seed: false)
        #expect(plan.pulls == 1 && w.text(plan.pullList) == "a.txt\n", "the Mac's bytes differ from the box digest")
    }

    @Test func aMacEditInTheSameSecondAndSizeIsPushed() throws {
        let w = try Work()
        defer { try? FileManager.default.removeItem(at: w.root) }
        try w.put("a.txt", "CCCC")
        w.agreed([("a.txt", SyncStat(size: 4, mtime: Self.second, hash: w.hash("AAAA")))])
        let plan = w.round.changes(mac: ["a.txt"], box: [:])
        #expect(plan.pushes == 1 && w.text(plan.pushList) == "a.txt\n")
    }

    @Test func anUnreadableFolderMakesTheRoundIncompleteNotDeletes() throws {
        let w = try Work()
        let sub = w.mac.appendingPathComponent("sub")
        defer {
            try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: sub.path)
            try? FileManager.default.removeItem(at: w.root)
        }
        try w.put("sub/b.txt", "b")
        try w.put("a.txt", "a")
        let rows = [("a.txt", SyncStat(size: 1, mtime: Self.second)), ("sub/b.txt", SyncStat(size: 1, mtime: Self.second))]
        w.agreed(rows)
        let box = w.list("box.tsv", rows)
        try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: sub.path)
        let whole = w.round.whole(boxFile: box, seed: false)
        #expect(whole.incomplete, "an unreadable folder isn't proof its files are gone")
        let changed = w.round.changes(mac: ["sub"], box: [:])
        #expect(changed.incomplete)
    }

    @Test func bothChangedPushesOnlyTheOriginalAndACopyMustLand() throws {
        let w = try Work()
        defer { try? FileManager.default.removeItem(at: w.root) }
        try w.put("a.txt", "MMMM", at: Self.then.addingTimeInterval(5))
        w.agreed([("a.txt", SyncStat(size: 4, mtime: Self.second, hash: w.hash("OOOO")))])
        let box = w.list("box.tsv", [("a.txt", SyncStat(size: 5, mtime: Self.second + 6, hash: w.hash("BBBBB")))])
        let plan = w.round.whole(boxFile: box, seed: false)
        #expect(plan.both.count == 1 && w.text(plan.pushList) == "a.txt\n", "the copy goes separately and never over a box file")
        #expect(!HostSync.place(w.root.appendingPathComponent("never-landed"), at: w.mac.appendingPathComponent("copy.txt")))
    }

    @Test func aSyncThatHasntComparedIsntSettled() throws {
        let w = try Work()
        defer { try? FileManager.default.removeItem(at: w.root) }
        let defaults = try #require(UserDefaults(suiteName: "ksh-\(UUID().uuidString.prefix(6))"))
        let cache = w.root.appendingPathComponent("cache")
        let connection = HostConnection(alias: "local", cache: HostCache(alias: "local", root: cache)) { ClosedTransport("no") }
        let pair = HostSync.pair(mac: w.mac, alias: "local", box: "/srv/app", root: cache, defaults: defaults)
        let sync = try #require(HostSync(pair: pair, connection: connection, box: SyncBox.via("/usr/bin/false", alias: "local", base: w.root.path), root: cache, defaults: defaults))
        #expect(sync.unsettled > 0, "a stopped sync can't vouch for the tree")
        sync.start()
        defer { sync.stop() }
        #expect(sync.unsettled > 0, "nothing was compared yet")
    }
}
