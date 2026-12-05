import Foundation
import Testing

@testable import KoreCore
@testable import KoreHost
@testable import LinkProtocol

/// Link 1.11: `fs.copy` and `fs.count`. Both ends inside served folders, links copied and counted
/// as themselves (never followed out), nothing replaced, a folder never into itself.
@Suite("kore-host file copies", .serialized)
struct FilesCopyTests {
    private struct Rig {
        let root: String
        let home: String
        let work: String
        let other: String
        let outside: String
        var files: HostFiles { HostFiles(home: home, served: [work, other]) }

        init() throws {
            root = "/tmp/khc-\(UUID().uuidString.prefix(8))"
            home = root + "/home"
            work = home + "/work"
            other = root + "/other"
            outside = root + "/secret"
            for folder in [work + "/src/deep", other, outside, home + "/notes"] {
                try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
            }
            try Data("hello\n".utf8).write(to: URL(fileURLWithPath: work + "/a.txt"))
            try Data("let a = 1\n".utf8).write(to: URL(fileURLWithPath: work + "/src/a.swift"))
            try Data("deep\n".utf8).write(to: URL(fileURLWithPath: work + "/src/deep/b.md"))
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: work + "/src/a.swift")
            try FileManager.default.createSymbolicLink(atPath: work + "/src/up", withDestinationPath: "../a.txt")
            try Data("secret\n".utf8).write(to: URL(fileURLWithPath: outside + "/key.txt"))
            try FileManager.default.createSymbolicLink(atPath: work + "/escape", withDestinationPath: outside)
        }

        func text(_ path: String) -> String? { try? String(contentsOfFile: path, encoding: .utf8) }
        func finish() { try? FileManager.default.removeItem(atPath: root) }
    }

    /// Audit L3: a file swapped for a link (to the secret, or through a linked folder) or a FIFO
    /// after the copy looked at it is opened beneath its folder, never followed: refused, unread.
    @Test func aFileSwappedAfterItWasLookedAtIsNeverFollowed() throws {
        let rig = try Rig()
        defer { rig.finish() }
        let run = CopyRun()
        try FileManager.default.createSymbolicLink(atPath: rig.work + "/swapped.txt", withDestinationPath: rig.outside + "/key.txt")
        #expect(mkfifo(rig.work + "/pipe.txt", 0o600) == 0)
        for (names, to) in [(["swapped.txt"], "/one"), (["escape", "key.txt"], "/two"), (["pipe.txt"], "/three")] {
            #expect(!HostFiles.copyFile(rig.work, names, rig.other + to, run: run))
            #expect(rig.text(rig.other + to) == nil || rig.text(rig.other + to) == "")
        }
        // A plain file still copies.
        #expect(HostFiles.copyFile(rig.work, ["src", "a.swift"], rig.other + "/four", run: run))
        #expect(rig.text(rig.other + "/four") == "let a = 1\n")
    }

    /// Audit L3b (`poc/l3b`): a folder above the copied one swapped for a link to outside while
    /// the copy runs (here, after its first file). Every file is opened from the served folder
    /// itself, a name at a time, so the rest is refused, never read from outside.
    @Test func aFolderAboveTheSourceSwappedForALinkIsNeverFollowed() throws {
        let rig = try Rig()
        defer { rig.finish() }
        let manager = FileManager.default
        for (folder, text) in [(rig.work + "/a/b", "served file\n"), (rig.outside + "/b", "OUTSIDE-SECRET\n")] {
            try manager.createDirectory(atPath: folder, withIntermediateDirectories: true)
            for name in ["one", "two"] { try Data(text.utf8).write(to: URL(fileURLWithPath: folder + "/" + name)) }
        }
        let (work, outside) = (rig.work, rig.outside)
        let run = CopyRun { _, _ in
            let manager = FileManager.default
            guard (try? manager.destinationOfSymbolicLink(atPath: work + "/a")) == nil else { return }
            try? manager.moveItem(atPath: work + "/a", toPath: outside + "/a-old")
            try? manager.createSymbolicLink(atPath: work + "/a", withDestinationPath: outside)
        }
        let copied = rig.files.copy(id: "1", from: rig.work + "/a/b", to: rig.other + "/b", run: run)
        #expect(try manager.destinationOfSymbolicLink(atPath: rig.work + "/a") == rig.outside)
        #expect(!copied.ok)
        let landed = (manager.enumerator(atPath: rig.other)?.allObjects as? [String]) ?? []
        #expect(!landed.contains { rig.text(rig.other + "/" + $0) == "OUTSIDE-SECRET\n" })
    }

    @Test func aFolderCopiesWholeLinksAsLinksAndCountsTheSame() throws {
        let rig = try Rig()
        defer { rig.finish() }
        let copied = rig.files.copy(id: "1", from: rig.work + "/src", to: rig.other + "/src")
        #expect(copied.ok && copied.files == 3 && copied.dir == true)
        #expect(rig.text(rig.other + "/src/deep/b.md") == "deep\n")
        #expect((try FileManager.default.attributesOfItem(atPath: rig.other + "/src/a.swift")[.posixPermissions] as? Int) == 0o755)
        #expect(try FileManager.default.destinationOfSymbolicLink(atPath: rig.other + "/src/up") == "../a.txt")
        let counted = rig.files.count(id: "2", path: rig.work + "/src")
        #expect(counted.ok && counted.files == copied.files && counted.size == copied.size && counted.size == 15)
        // Nothing hidden is left beside it.
        #expect(try FileManager.default.contentsOfDirectory(atPath: rig.other) == ["src"])
        // A file, and a link to outside copied as the link itself.
        #expect(rig.files.copy(id: "3", from: rig.work + "/a.txt", to: rig.work + "/a copy.txt").ok)
        #expect(rig.text(rig.work + "/a copy.txt") == "hello\n")
        #expect(rig.files.copy(id: "4", from: rig.work + "/escape", to: rig.other + "/escape").ok)
        #expect(try FileManager.default.destinationOfSymbolicLink(atPath: rig.other + "/escape") == rig.outside)
        let link = rig.files.count(id: "5", path: rig.work + "/escape")
        #expect(link.ok && link.files == 1 && link.dir == false && link.size == 0)
    }

    @Test func copiesOutsideTheServedFoldersOrOverAnythingAreRefused() throws {
        let rig = try Rig()
        defer { rig.finish() }
        let files = rig.files
        // Out of the served folders, either end.
        #expect(files.copy(id: "1", from: rig.outside + "/key.txt", to: rig.work + "/key.txt").code == .deniedPath)
        #expect(files.copy(id: "2", from: rig.work + "/a.txt", to: rig.home + "/notes/a.txt").code == .deniedPath)
        // Through a link out.
        #expect(files.copy(id: "3", from: rig.work + "/escape/key.txt", to: rig.work + "/key.txt").code == .deniedPath)
        #expect(files.copy(id: "4", from: rig.work + "/a.txt", to: rig.work + "/escape/a.txt").code == .deniedPath)
        #expect(!FileManager.default.fileExists(atPath: rig.outside + "/a.txt"))
        // Nothing replaced.
        try Data("mine\n".utf8).write(to: URL(fileURLWithPath: rig.other + "/a.txt"))
        #expect(files.copy(id: "5", from: rig.work + "/a.txt", to: rig.other + "/a.txt").code == .invalid)
        #expect(rig.text(rig.other + "/a.txt") == "mine\n")
        // A folder into itself, and a served folder's own place.
        #expect(files.copy(id: "6", from: rig.work + "/src", to: rig.work + "/src/deep/src").code == .invalid)
        #expect(files.copy(id: "7", from: rig.other + "/a.txt", to: rig.other).code == .invalid)
        // Not there; and relative or dotted paths.
        #expect(files.copy(id: "8", from: rig.work + "/gone", to: rig.work + "/x").code == .goneFile)
        #expect(files.copy(id: "9", from: "work/a.txt", to: rig.work + "/b.txt").code == .invalid)
        #expect(files.copy(id: "10", from: rig.work + "/../secret/key.txt", to: rig.work + "/k").code == .deniedPath)
        #expect(files.count(id: "11", path: rig.outside).code == .deniedPath)
        #expect(files.count(id: "12", path: rig.work + "/escape/key.txt").code == .deniedPath)
    }

    @Test func aCopySaysHowFarAndACancelLeavesNothing() throws {
        let rig = try Rig()
        defer { rig.finish() }
        try Data(repeating: 1, count: 5 * 1024 * 1024).write(to: URL(fileURLWithPath: rig.work + "/src/big.bin"))
        final class Said: @unchecked Sendable {
            let lock = NSLock()
            var frames: [(Int64, Int64)] = []
        }
        let said = Said()
        // Progress, a frame at most every 250 ms: the first comes at once, with the total.
        let run = CopyRun { bytes, total in said.lock.withLock { said.frames.append((bytes, total)) } }
        let copied = rig.files.copy(id: "1", from: rig.work + "/src", to: rig.other + "/src", run: run)
        #expect(copied.ok)
        let frames = said.lock.withLock { said.frames }
        #expect(!frames.isEmpty && frames.allSatisfy { $0.1 == 5 * 1024 * 1024 + 15 } && frames.first!.0 > 0)

        // Cancelled at its first MiB: refused, nothing left, the source whole.
        final class Holder: @unchecked Sendable { var run: CopyRun? }
        let holder = Holder()
        let stop = CopyRun { _, _ in holder.run?.cancel() }
        holder.run = stop
        let cancelled = rig.files.copy(id: "2", from: rig.work + "/src", to: rig.other + "/again", run: stop)
        #expect(!cancelled.ok && cancelled.message == "Cancelled.")
        #expect(try FileManager.default.contentsOfDirectory(atPath: rig.other) == ["src"])
        let source = rig.files.count(id: "3", path: rig.work + "/src")
        #expect(source.size == Int64(5_242_895) && source.files == 4)
    }

    @Test func onlyAFullGrantCopiesOrCounts() {
        let path = "/srv/work/a.txt"
        for kind in [ControlKind.fsCopy, .fsCount] {
            let args = kind == .fsCopy ? ControlArgs(from: path, to: path + ".2") : ControlArgs(path: path)
            if case .deny(let code, _) = LinkPolicy.checkBox(kind, args, nil, control: .standard) {
                #expect(code == .deniedControl)
            } else {
                Issue.record("\(kind) allowed without full control")
            }
            #expect(LinkPolicy.checkBox(kind, args, nil, control: .full) == .allow)
            #expect(kind.onFiles)
        }
        #expect(LinkPolicy.checkBox(.fsCopy, ControlArgs(from: "a.txt", to: path), nil, control: .full) != .allow)
        #expect(LinkPolicy.checkBox(.fsCopy, ControlArgs(from: path), nil, control: .full) != .allow)
        #expect(LinkPolicy.checkBox(.fsCount, ControlArgs(path: "x\ny"), nil, control: .full) != .allow)
        var cancel = ControlArgs()
        cancel.copyId = "c12.ab"
        #expect(LinkPolicy.checkBox(.fsCancel, cancel, nil, control: .full) == .allow)
        #expect(LinkPolicy.checkBox(.fsCancel, cancel, nil, control: .standard) != .allow)
        #expect(LinkPolicy.checkBox(.fsCancel, ControlArgs(), nil, control: .full) != .allow)
    }

    /// `resume`: a stopped copy's landing (fixed by `to`) is kept, and the next run keeps its
    /// finished files (same size and time, not written again), makes a half-written one again,
    /// and lands whole.
    @Test func aResumedCopySkipsWhatItFinished() throws {
        let rig = try Rig()
        defer { rig.finish() }
        let files = rig.files
        let to = rig.other + "/src"
        let landing = LinkFiles.copyLanding(to)
        // Stopped before it began: refused, its landing kept.
        let stopped = CopyRun()
        stopped.cancel()
        #expect(files.copy(id: "1", from: rig.work + "/src", to: to, run: stopped, resume: true).message == "Cancelled.")
        // What a stopped run left: one file whole, one cut short.
        try FileManager.default.createDirectory(atPath: landing + "/deep", withIntermediateDirectories: true)
        try FileManager.default.copyItem(atPath: rig.work + "/src/a.swift", toPath: landing + "/a.swift")
        try Data("de".utf8).write(to: URL(fileURLWithPath: landing + "/deep/b.md"))
        let kept = try #require(try FileManager.default.attributesOfItem(atPath: landing + "/a.swift")[.systemFileNumber] as? Int)
        let copied = files.copy(id: "2", from: rig.work + "/src", to: to, resume: true)
        #expect(copied.ok && copied.files == 3 && copied.size == 15)
        #expect(rig.text(to + "/deep/b.md") == "deep\n" && rig.text(to + "/a.swift") == "let a = 1\n")
        #expect(try FileManager.default.destinationOfSymbolicLink(atPath: to + "/up") == "../a.txt")
        // The finished file kept as it was (the same file), the landing renamed into place.
        #expect((try FileManager.default.attributesOfItem(atPath: to + "/a.swift")[.systemFileNumber] as? Int) == kept)
        #expect(try FileManager.default.contentsOfDirectory(atPath: rig.other) == ["src"])
        // A failure with resume keeps the landing; without, nothing is left.
        let unreadable = rig.work + "/locked"
        try FileManager.default.createDirectory(atPath: unreadable + "/inner", withIntermediateDirectories: true)
        try Data("x".utf8).write(to: URL(fileURLWithPath: unreadable + "/inner/x"))
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: unreadable + "/inner")
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: unreadable + "/inner") }
        #expect(!files.copy(id: "3", from: unreadable, to: rig.other + "/locked", resume: true).ok)
        #expect(FileManager.default.fileExists(atPath: LinkFiles.copyLanding(rig.other + "/locked")))
        #expect(!files.copy(id: "4", from: unreadable, to: rig.other + "/locked2").ok)
        #expect(try FileManager.default.contentsOfDirectory(atPath: rig.other).filter { $0.contains("locked2") }.isEmpty)
    }
}

