import Foundation
import Testing

@testable import KoreCore

/// A save writes the file back as it was: its other hard links and mode (L1), UTF-16's byte
/// order (L10), the ending most lines have and Latin-1's bytes untouched (L11); the editor and
/// the renderers read text by one rule (L14). Each test in a temporary folder of its own.
@Suite("text files round trip")
struct TextFileRoundTripTests {
    /// A fresh folder, removed after `body`.
    static func inFolder(_ body: (URL) throws -> Void) throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("kore-roundtrip-\(UUID())", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        try body(folder)
    }

    static func mode(_ url: URL) -> mode_t {
        var info = stat()
        stat(url.path, &info)
        return info.st_mode & 0o7777
    }

    static func inode(_ url: URL) -> ino_t {
        var info = stat()
        stat(url.path, &info)
        return info.st_ino
    }

    // MARK: L1

    @Test func aSaveKeepsTheOtherHardLinkAndTheMode() throws {
        try Self.inFolder { folder in
            let file = folder.appendingPathComponent("k.env")
            let link = folder.appendingPathComponent("k-link.env")
            try Data("SECRET=1\n".utf8).write(to: file)
            chmod(file.path, 0o600)
            #expect(link_(file, link))
            let before = Self.inode(file)
            let read = TextFile.read(file)
            _ = try read.write("SECRET=2\n", to: file)
            #expect(try String(contentsOf: link, encoding: .utf8) == "SECRET=2\n")
            #expect(Self.inode(file) == before && Self.inode(link) == before)
            #expect(Self.mode(file) == 0o600)
            // Shorter than before: nothing of the old bytes is left at the end.
            _ = try read.write("S\n", to: file)
            #expect(try Data(contentsOf: link) == Data("S\n".utf8))
        }
    }

    /// One name: atomic as before, its mode kept (a script keeps its exec bit).
    @Test func aSingleLinkSaveKeepsItsMode() throws {
        try Self.inFolder { folder in
            let script = folder.appendingPathComponent("run.sh")
            try Data("echo 1\n".utf8).write(to: script)
            chmod(script.path, 0o750)
            _ = try TextFile.read(script).write("echo 2\n", to: script)
            #expect(Self.mode(script) == 0o750)
            #expect(try String(contentsOf: script, encoding: .utf8) == "echo 2\n")
        }
    }

    @Test func aNotebookStyleSaveThroughFileSaveKeepsTheLink() throws {
        try Self.inFolder { folder in
            let file = folder.appendingPathComponent("a.ipynb")
            let link = folder.appendingPathComponent("b.ipynb")
            try Data("{}".utf8).write(to: file)
            #expect(link_(file, link))
            try FileSave.write(Data("{\"cells\":[]}".utf8), to: file)
            #expect(try Data(contentsOf: link) == Data("{\"cells\":[]}".utf8))
        }
    }

    static func isLink(_ url: URL) -> Bool {
        var info = stat()
        return lstat(url.path, &info) == 0 && (info.st_mode & S_IFMT) == S_IFLNK
    }

    /// A file opened through a symbolic link (a dotfile, `CLAUDE.md` → `AGENTS.md`): the link
    /// stays a link, its target takes the save and keeps its mode.
    @Test func aSaveThroughASymlinkChangesItsTarget() throws {
        try Self.inFolder { folder in
            let target = folder.appendingPathComponent("AGENTS.md")
            let link = folder.appendingPathComponent("CLAUDE.md")
            try Data("old\n".utf8).write(to: target)
            chmod(target.path, 0o640)
            try FileManager.default.createSymbolicLink(at: link, withDestinationURL: target)
            _ = try TextFile.read(link).write("new\n", to: link)
            #expect(Self.isLink(link))
            #expect(try String(contentsOf: target, encoding: .utf8) == "new\n")
            #expect(Self.mode(target) == 0o640)
            // A chain of links, relative ones too.
            let outer = folder.appendingPathComponent("outer.md")
            try FileManager.default.createSymbolicLink(atPath: outer.path, withDestinationPath: "CLAUDE.md")
            _ = try TextFile.read(outer).write("newer\n", to: outer)
            #expect(Self.isLink(outer) && Self.isLink(link))
            #expect(try String(contentsOf: target, encoding: .utf8) == "newer\n")
        }
    }

    /// A link to a file with two hard links: written in place, so the link, the target and its
    /// other name all show the save, on the same inode, at the same mode.
    @Test func aSaveThroughASymlinkToAHardLinkedFileKeepsEveryName() throws {
        try Self.inFolder { folder in
            let target = folder.appendingPathComponent("k.env")
            let second = folder.appendingPathComponent("k-copy.env")
            let link = folder.appendingPathComponent(".env")
            try Data("A=1\n".utf8).write(to: target)
            chmod(target.path, 0o600)
            #expect(link_(target, second))
            try FileManager.default.createSymbolicLink(at: link, withDestinationURL: target)
            let inode = Self.inode(target)
            _ = try TextFile.read(link).write("A=2\n", to: link)
            #expect(Self.isLink(link))
            #expect(try String(contentsOf: second, encoding: .utf8) == "A=2\n")
            #expect(Self.inode(target) == inode && Self.inode(second) == inode && Self.mode(target) == 0o600)
        }
    }

    /// A link whose target isn't there yet: the save makes the target, and the link stays.
    @Test func aSaveThroughADanglingLinkMakesItsTarget() throws {
        try Self.inFolder { folder in
            let target = folder.appendingPathComponent("later.md")
            let link = folder.appendingPathComponent("now.md")
            try FileManager.default.createSymbolicLink(at: link, withDestinationURL: target)
            try FileSave.write(Data("made\n".utf8), to: link)
            #expect(Self.isLink(link))
            #expect(try String(contentsOf: target, encoding: .utf8) == "made\n")
        }
    }

    // MARK: L10

    @Test(arguments: [(Data([0xFE, 0xFF]), String.Encoding.utf16BigEndian), (Data([0xFF, 0xFE]), .utf16LittleEndian)])
    func utf16KeepsItsByteOrder(mark: Data, encoding: String.Encoding) throws {
        try Self.inFolder { folder in
            let url = folder.appendingPathComponent("u16.txt")
            let original = mark + "hé\nthere\n".data(using: encoding)!
            try original.write(to: url)
            let file = TextFile.read(url)
            #expect(file.content == .text("hé\nthere\n"))
            #expect(file.encoding == encoding && file.hasBOM)
            _ = try file.write("hé\nthere\n", to: url)
            #expect(try Data(contentsOf: url) == original)
            _ = try file.write("bye\n", to: url)
            #expect(try Data(contentsOf: url) == mark + "bye\n".data(using: encoding)!)
        }
    }

    // MARK: L11

    @Test(arguments: [
        ("a\r\nb\nc\nd\n", TextFile.LineEnding.lf, "a\nb\nc\nd\n"),
        ("a\r\nb\r\nc\n", .crlf, "a\r\nb\r\nc\r\n"),
        ("a\nb\n", .lf, "a\nb\n"),
        ("a\r\nb\n", .lf, "a\nb\n"),
    ])
    func theEndingMostLinesHaveWins(text: String, ending: TextFile.LineEnding, saved: String) throws {
        try Self.inFolder { folder in
            let url = folder.appendingPathComponent("mixed.txt")
            try Data(text.utf8).write(to: url)
            let file = TextFile.read(url)
            #expect(file.lineEnding == ending)
            guard case .text(let shown) = file.content else {
                Issue.record("not text")
                return
            }
            #expect(!shown.contains("\r"))
            _ = try file.write(shown, to: url)
            #expect(try String(contentsOf: url, encoding: .utf8) == saved)
        }
    }

    /// Latin-1 (any 8-bit text that isn't UTF-8): byte for byte, its CRLFs too.
    @Test func latin1TextIsKeptByteForByte() throws {
        try Self.inFolder { folder in
            let url = folder.appendingPathComponent("latin.txt")
            let bytes = Data([0x63, 0x61, 0x66, 0xE9, 0x0D, 0x0A, 0x6E, 0x0A, 0x82, 0xA0, 0x0D, 0x0A])
            try bytes.write(to: url)
            let file = TextFile.read(url)
            #expect(file.encoding == .isoLatin1)
            guard case .text(let shown) = file.content else {
                Issue.record("not text")
                return
            }
            _ = try file.write(shown, to: url)
            #expect(try Data(contentsOf: url) == bytes)
        }
    }

    // MARK: L14

    /// The renderers' test for text is the editor's: Latin-1 and Shift-JIS open as text, NUL
    /// doesn't; UTF-16 does by its mark.
    @Test func oneRuleForWhatIsText() {
        let samples: [(Data, Bool)] = [
            (Data("plain".utf8), true),
            (Data([0x63, 0x61, 0x66, 0xE9]), true),
            (Data([0x82, 0xA0, 0x82, 0xA2, 0x0A]), true),
            (Data([0x61, 0x00, 0x62]), false),
            (Data([0xFE, 0xFF, 0x00, 0x68]), true),
            (Data([0xFF, 0xFE, 0x68, 0x00]), true),
        ]
        for (data, text) in samples {
            #expect(TextDecoding.isText(head: data) == text)
            #expect((TextDecoding.decode(data) != nil) == text)
        }
        #expect(TextDecoding.decode(Data([0x63, 0x61, 0x66, 0xE9]))?.text == "café")
        #expect(TextDecoding.decode(Data([0xEF, 0xBB, 0xBF, 0x61]))?.text == "a")
    }
}

/// `link(2)`, true when it made the second name.
private func link_(_ from: URL, _ to: URL) -> Bool { link(from.path, to.path) == 0 }
