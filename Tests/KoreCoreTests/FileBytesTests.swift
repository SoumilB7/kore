import Foundation
import Testing

@testable import KoreCore

/// `FileBytes`: a file's size is looked at before any read, and no read goes past the cap.
@Suite("reading files with a cap", .serialized)
struct FileBytesTests {
    @Test func overTheCapNothingIsRead() throws {
        let url = try sparseFile("big.txt")
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let (whole, rise) = peakRise { FileBytes.whole(url, cap: FileCap.text) }
        #expect(whole == .failure(.tooLarge(3 << 30)))
        #expect(FileBytes.read(url, cap: FileCap.image) == nil)
        #expect(FileBytes.mapped(url, cap: 50 << 20) == .failure(.tooLarge(3 << 30)))
        #expect(rise < flat)
    }

    @Test func aHeadAndARangeReadOnlyThemselves() throws {
        let url = try sparseFile("big.txt")
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let (parts, rise) = peakRise { (FileBytes.head(url, 15), FileBytes.range(url, offset: (3 << 30) - 4, count: 64 << 10)) }
        #expect(parts.0 == Data("a line of text\n".utf8))
        #expect(parts.1 == Data(count: 4))
        #expect(rise < flat)
    }

    @Test func aFIFODeviceOrFolderIsRefusedAtOnce() throws {
        let folder = try sparseFile("x", size: 1).deletingLastPathComponent()
        defer { try? FileManager.default.removeItem(at: folder) }
        let fifo = folder.appendingPathComponent("notes.md")
        #expect(mkfifo(fifo.path, 0o600) == 0)
        // No writer: a blocking open would wait for one forever.
        #expect(FileBytes.whole(fifo, cap: 1 << 20) == .failure(.unreadable))
        #expect(FileBytes.head(fifo, 8192) == nil)
        #expect(FileBytes.sha256(fifo) == nil)
        #expect(FileBytes.mapped(fifo, cap: 1 << 20) == .failure(.unreadable))
        #expect(FileBytes.size(fifo) == nil)
        #expect(FileBytes.whole(URL(fileURLWithPath: "/dev/zero"), cap: 1 << 20) == .failure(.unreadable))
        #expect(FileBytes.whole(folder, cap: 1 << 20) == .failure(.unreadable))
    }

    @Test func aLinksSizeIsItsTargets() throws {
        let huge = try sparseFile("huge.bin")
        defer { try? FileManager.default.removeItem(at: huge.deletingLastPathComponent()) }
        let link = huge.deletingLastPathComponent().appendingPathComponent("small.png")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: huge)
        let (read, rise) = peakRise { FileBytes.whole(link, cap: 12 << 20) }
        #expect(read == .failure(.tooLarge(3 << 30)))
        #expect(FileBytes.size(link) == 3 << 30)
        // Where links aren't followed (a box's served files), one is refused.
        #expect(FileBytes.head(link, 8, noLinks: true) == nil)
        #expect(rise < flat)
    }

    @Test func beneathAFolderNoNameMayBeALink() throws {
        let root = try sparseFile("x", size: 1).deletingLastPathComponent()
        defer { try? FileManager.default.removeItem(at: root) }
        let served = root.appendingPathComponent("served", isDirectory: true)
        try FileManager.default.createDirectory(at: served.appendingPathComponent("docs"), withIntermediateDirectories: true)
        try Data("notes\n".utf8).write(to: served.appendingPathComponent("docs/notes.md"))
        let outside = root.appendingPathComponent("outside", isDirectory: true)
        try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: true)
        try Data("secret\n".utf8).write(to: outside.appendingPathComponent("notes.md"))
        let base = realPath(served.path)
        #expect(FileBytes.whole(beneath: base, ["docs", "notes.md"], cap: 100) == .success(Data("notes\n".utf8)))
        // The folder swapped for a link out after the path was checked: refused, not followed.
        try FileManager.default.removeItem(at: served.appendingPathComponent("docs"))
        try FileManager.default.createSymbolicLink(at: served.appendingPathComponent("docs"), withDestinationURL: outside)
        #expect(FileBytes.whole(beneath: base, ["docs", "notes.md"], cap: 100) == .failure(.unreadable))
        // The file itself a link, or a FIFO: refused at once.
        try FileManager.default.createSymbolicLink(at: served.appendingPathComponent("link.md"), withDestinationURL: outside.appendingPathComponent("notes.md"))
        #expect(FileBytes.range(beneath: base, ["link.md"], offset: 0, count: 100) == nil)
        #expect(mkfifo(served.appendingPathComponent("pipe.md").path, 0o600) == 0)
        #expect(FileBytes.whole(beneath: base, ["pipe.md"], cap: 100) == .failure(.unreadable))
        #expect(FileBytes.whole(beneath: base, ["..", "outside", "notes.md"], cap: 100) == .failure(.unreadable))
    }

    @Test func underTheCapTheWholeFile() throws {
        let url = try sparseFile("small.txt", size: 15)
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        #expect(FileBytes.whole(url, cap: 15) == .success(Data("a line of text\n".utf8)))
        #expect(FileBytes.whole(url, cap: 14) == .failure(.tooLarge(15)))
        #expect(FileBytes.whole(url.appendingPathExtension("gone"), cap: 15) == .failure(.missing))
        #expect(FileBytes.whole(url.deletingLastPathComponent(), cap: 15) == .failure(.unreadable))
    }

    @Test func gitOutputPastItsCapIsRefused() async throws {
        let repo = FileManager.default.temporaryDirectory.appendingPathComponent("kore-big-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: repo, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: repo) }
        #expect(await Git.run(["init", "-q"], in: repo)?.status == 0)
        try Data(repeating: 0x61, count: 2 << 20).write(to: repo.appendingPathComponent("two.txt"))
        let blob = try #require(await Git.run(["hash-object", "-w", "two.txt"], in: repo)).output.trimmingCharacters(in: .whitespacesAndNewlines)
        #expect(await Git.data(["cat-file", "blob", blob], in: repo, max: 1 << 20) == nil)
        #expect(await Git.data(["cat-file", "blob", blob], in: repo, max: 4 << 20)?.output.count == 2 << 20)
    }
}
