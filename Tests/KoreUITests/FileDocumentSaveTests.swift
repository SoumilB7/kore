import AppKit
import Foundation
import Testing

@testable import KoreUI

/// ⌘S and autosave (`FileDocument.save`) write a file with other hard links in place (L1): the
/// other name sees the edit, and the mode and inode stay.
@MainActor @Suite("saving an open file")
struct FileDocumentSaveTests {
    @Test func aSaveKeepsTheOtherHardLinkAndTheMode() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("kore-docsave-\(UUID())", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appendingPathComponent("k.env")
        let link = folder.appendingPathComponent("k-link.env")
        try Data("SECRET=1\n".utf8).write(to: file)
        chmod(file.path, 0o600)
        #expect(Foundation.link(file.path, link.path) == 0)
        var before = stat()
        stat(file.path, &before)

        let document = FileDocument(url: file, autoSave: FileAutoSave(defaults: nil, pause: { _ in }))
        defer { document.closeAutoSave() }
        await document.load().value
        #expect(document.loaded && document.isText)
        document.storage.replaceCharacters(in: NSRange(location: 7, length: 1), with: "2")
        #expect(document.save())

        #expect(try String(contentsOf: link, encoding: .utf8) == "SECRET=2\n")
        var after = stat()
        stat(file.path, &after)
        #expect(after.st_ino == before.st_ino && after.st_mode & 0o7777 == 0o600 && after.st_nlink == 2)
    }

    /// Opened through a symbolic link: ⌘S changes the target, and the link stays a link.
    @Test func aSaveThroughASymlinkKeepsTheLink() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("kore-docsave-\(UUID())", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let target = folder.appendingPathComponent("AGENTS.md")
        let link = folder.appendingPathComponent("CLAUDE.md")
        try Data("# Agents\n".utf8).write(to: target)
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: target)

        let document = FileDocument(url: link, autoSave: FileAutoSave(defaults: nil, pause: { _ in }))
        defer { document.closeAutoSave() }
        await document.load().value
        document.storage.replaceCharacters(in: NSRange(location: 2, length: 6), with: "Rules")
        #expect(document.save())

        #expect(try String(contentsOf: target, encoding: .utf8) == "# Rules\n")
        var info = stat()
        #expect(lstat(link.path, &info) == 0 && (info.st_mode & S_IFMT) == S_IFLNK)
    }
}
