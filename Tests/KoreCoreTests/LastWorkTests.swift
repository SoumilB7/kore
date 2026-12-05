import Foundation
import Testing

@testable import KoreCore

/// A folder's last work (the owner, 2026-12-04): an edit marks its file's folder and each above it
/// up to home, a newer one wins, a deleted chat goes, the least recent past the cap go; the file
/// is written whole, owner-only, in its approved shape, and read back.
@Suite("last work")
struct LastWorkTests {
    static let home = "/Users/me"
    static func entry(_ chat: String, at: Int64, cli: String = "claude") -> LastWorkEntry {
        LastWorkEntry(chat: chat, cli: cli, folder: "/Users/me/app", at: at)
    }

    @Test func anEditMarksItsFolderAndEachAboveUpToHome() {
        #expect(LastWorkBook.folders(of: "/Users/me/app/src/ui/a.swift", home: Self.home)
            == ["/Users/me/app/src/ui", "/Users/me/app/src", "/Users/me/app", "/Users/me"])
        #expect(LastWorkBook.folders(of: "/Users/me/a.txt", home: Self.home + "/") == ["/Users/me"])
        // Outside home: up to the top, never `/`.
        #expect(LastWorkBook.folders(of: "/srv/w/x.txt", home: Self.home) == ["/srv/w", "/srv"])
        #expect(LastWorkBook.folders(of: "/x.txt", home: Self.home).isEmpty)
        #expect(LastWorkBook.folders(of: "/Users/me/app/./src/../b.txt", home: Self.home).first == "/Users/me/app")
    }

    @Test func theNewestEditWinsAndALookupIsOneKey() {
        var book = LastWorkBook()
        book.note("/Users/me/app/src/a.swift", Self.entry("one", at: 10), home: Self.home)
        book.note("/Users/me/app/docs/b.md", Self.entry("two", at: 20), home: Self.home)
        #expect(book.entry("/Users/me/app/src")?.chat == "one")
        #expect(book.entry("/Users/me/app/docs/")?.chat == "two", "a trailing slash is the same folder")
        #expect(book.entry("/Users/me/app")?.chat == "two" && book.entry("/Users/me")?.at == 20)
        #expect(book.entry("/Users/me/other") == nil)
    }

    @Test func aDeletedChatGoesAndTheLeastRecentGoPastTheCap() {
        var book = LastWorkBook()
        book.note("/Users/me/a/x", Self.entry("s1", at: 1), home: Self.home)
        book.note("/Users/me/b/x", Self.entry("s1", at: 2, cli: "codex"), home: Self.home)
        book.forget(chat: "s1", cli: "claude")
        #expect(book.entry("/Users/me/a") == nil && book.entry("/Users/me/b")?.cli == "codex", "only that CLI's chat")
        var many = LastWorkBook()
        for (index, name) in ["d", "c", "b", "a"].enumerated() { many.dirs["/Users/me/" + name] = Self.entry(name, at: Int64(index)) }
        many.trim(to: 2)
        #expect(Set(many.dirs.keys) == ["/Users/me/b", "/Users/me/a"])
    }

    @Test func theFileIsWholeOwnerOnlyAndInItsShape() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("klw-\(UUID().uuidString.prefix(8))")
        defer { try? FileManager.default.removeItem(at: folder) }
        let url = folder.appendingPathComponent("last-work.json")
        let file = LastWorkFile(url: url, home: Self.home, delay: 3600, clock: { Date(timeIntervalSince1970: 1_000) })
        file.load()
        file.note(["/Users/me/app/src/a.swift"], chat: "sess-1", cli: "codex", folder: "/Users/me/app")
        #expect(!FileManager.default.fileExists(atPath: url.path), "nothing written before its time")
        file.flush()
        let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
        #expect((attributes[.posixPermissions] as? NSNumber)?.intValue == 0o600)
        let json = try #require(try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
        #expect(json["v"] as? Int == 1)
        let src = try #require((json["dirs"] as? [String: Any])?["/Users/me/app/src"] as? [String: Any])
        #expect(src["chat"] as? String == "sess-1" && src["cli"] as? String == "codex" && src["at"] as? Int == 1_000)
        #expect(try FileManager.default.contentsOfDirectory(atPath: folder.path) == ["last-work.json"], "no temporary file left")
        // Read back, and what's noted before the read stays over what the file held.
        let again = LastWorkFile(url: url, home: Self.home, clock: { Date(timeIntervalSince1970: 2_000) })
        again.note(["/Users/me/app/src/b.swift"], chat: "sess-2", cli: "claude", folder: "/Users/me/app")
        again.load()
        #expect(again.entry("/Users/me/app/src")?.chat == "sess-2" && again.snapshot.dirs.count == 3)
        // Nothing new: nothing written.
        let stamp = try FileManager.default.attributesOfItem(atPath: url.path)[.modificationDate] as? Date
        file.flush()
        #expect(try FileManager.default.attributesOfItem(atPath: url.path)[.modificationDate] as? Date == stamp)
        // A deleted chat leaves the file too.
        file.forget(chat: "sess-1", cli: "codex")
        file.flush()
        let reread = LastWorkFile(url: url, home: Self.home)
        reread.load()
        #expect(reread.entry("/Users/me/app") == nil && reread.snapshot.dirs.isEmpty)
    }

    @Test func aBrokenFileIsAnEmptyBook() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("klw-\(UUID().uuidString.prefix(8)).json")
        defer { try? FileManager.default.removeItem(at: url) }
        try Data("{not json".utf8).write(to: url)
        let file = LastWorkFile(url: url, home: Self.home)
        file.load()
        #expect(file.snapshot.dirs.isEmpty)
    }

    @Test func agoInAFewWords() {
        let now = Date(timeIntervalSince1970: 10_000_000)
        let at: (TimeInterval) -> Int64 = { Int64(now.timeIntervalSince1970 - $0) }
        #expect(LastWorkSeen.ago(at(5), now: now) == "just now")
        #expect(LastWorkSeen.ago(at(-30), now: now) == "just now", "a clock a little ahead")
        #expect(LastWorkSeen.ago(at(125), now: now) == "2m ago")
        #expect(LastWorkSeen.ago(at(2 * 3600 + 59), now: now) == "2h ago")
        #expect(LastWorkSeen.ago(at(3 * 86400), now: now) == "3d ago")
        #expect(LastWorkSeen.ago(at(65 * 86400), now: now) == "2mo ago")
        #expect(LastWorkSeen.ago(at(800 * 86400), now: now) == "2y ago")
    }
}
