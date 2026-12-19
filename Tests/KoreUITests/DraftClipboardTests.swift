import AppKit
import Foundation
import HostClient
import ImageIO
@testable import src
import Testing
import UniformTypeIdentifiers

@testable import KoreUI

@MainActor
@Suite("Copying a whole draft", .serialized)
final class DraftClipboardTests {
    let board = NSPasteboard(name: .init("kore-tests-draft"))
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent("kore-draft-\(UUID().uuidString)")

    init() throws {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    }

    deinit { try? FileManager.default.removeItem(at: folder) }

    private func rotatedJPEG() throws -> Data {
        let rep = try #require(
            NSBitmapImageRep(
                bitmapDataPlanes: nil, pixelsWide: 6, pixelsHigh: 4, bitsPerSample: 8, samplesPerPixel: 4,
                hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
        let image = try #require(rep.cgImage)
        let data = NSMutableData()
        let destination = try #require(CGImageDestinationCreateWithData(data, UTType.jpeg.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(destination, image, [kCGImagePropertyOrientation: 6] as CFDictionary)
        #expect(CGImageDestinationFinalize(destination))
        return data as Data
    }

    private func orientation(_ data: Data) -> Int? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
            let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any]
        else { return nil }
        return properties[kCGImagePropertyOrientation] as? Int
    }

    private func files() throws -> (image: URL, file: URL, second: URL, bytes: Data) {
        let bytes = try rotatedJPEG()
        let image = folder.appendingPathComponent("Photo 1.jpg")
        try bytes.write(to: image)
        let file = folder.appendingPathComponent("notes.md")
        try Data("# notes\n".utf8).write(to: file)
        let second = folder.appendingPathComponent("b.swift")
        try Data("let b = 1\n".utf8).write(to: second)
        return (image, file, second, bytes)
    }

    @Test func everythingComesBackInItsOrder() async throws {
        let (image, file, second, bytes) = try files()
        let pdf = folder.appendingPathComponent("spec.pdf")
        try Data("%PDF-1.4\n".utf8).write(to: pdf)
        let binary = folder.appendingPathComponent("blob.bin")
        try Data([0, 1, 2, 255]).write(to: binary)
        let directory = folder.appendingPathComponent("src", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let order = [file, image, pdf, binary, directory, second]
        let text = "look at these $review-skill and @src/a.swift\n```\nlet pasted = \"block\"\n```\n  trailing  "
        let command = SlashCommand(name: "review", description: "Review", hint: "objective", kind: .command)
        let attachments = order.map(Attachment.init(url:))
        let copying = DraftClipboard.copy(provider: "claude", text: text, command: command, attachments: attachments, to: board)
        let atOnce = try #require(DraftClipboard.read(from: board))
        #expect(atOnce.files.map(\.path) == order.map(\.path) && atOnce.files.allSatisfy { $0.image == nil })
        await copying?.value
        let copied = DraftClipboard(provider: "claude", text: text, command: command, attachments: attachments)
            .reading(pictures: DraftClipboard.pictures(attachments))

        let pasted = try #require(DraftClipboard.read(from: board))
        #expect(pasted == copied)
        #expect(pasted.text == text)
        #expect(pasted.command?.slashCommand == command)
        #expect(pasted.files.map(\.name) == ["notes.md", "Photo 1.jpg", "spec.pdf", "blob.bin", "src", "b.swift"])
        #expect(pasted.urls().map(\.standardizedFileURL.path) == order.map(\.standardizedFileURL.path))
        #expect(pasted.urls().map(Attachments.kind(of:)) == [.text, .image, .pdf, .other, .other, .text])
        #expect(pasted.files.filter { $0.image != nil }.count == 1)
        #expect(pasted.files[1].image == bytes)
        #expect(orientation(try #require(pasted.files[1].image)) == 6)
    }

    @Test func aBoxsFilesComeBackOnlyInThatBox() async throws {
        let notes = BoxFileRef.url("/home/kore/app/notes.md")
        let shot = BoxFileRef.url("/home/kore/app/shot.png")
        let local = folder.appendingPathComponent("here.md")
        try Data("here".utf8).write(to: local)
        await DraftClipboard.copy(
            provider: "claude", text: "see", command: nil, attachments: [notes, shot, local].map(Attachment.init(url:)), box: "mybox", to: board)?.value
        let copied = try #require(DraftClipboard.read(from: board))
        #expect(copied.files.map(\.box) == ["mybox", "mybox", nil] && copied.files.allSatisfy { $0.image == nil })
        let advertised = board.pasteboardItems?.compactMap { $0.string(forType: .fileURL) } ?? []
        #expect(advertised == [local.absoluteString])
        #expect(copied.urls(box: "mybox") == [notes, shot, local])
        #expect(copied.urls(box: "otherbox") == [local])
        #expect(copied.urls() == [local])
    }

    @Test func anImageWhoseFileHasGoneComesBackFromItsBytes() async throws {
        let (image, file, _, bytes) = try files()
        await DraftClipboard.copy(provider: "codex", text: "", command: nil, attachments: [image, file].map(Attachment.init(url:)), to: board)?.value
        try FileManager.default.removeItem(at: image)

        let urls = try #require(DraftClipboard.read(from: board)).urls()
        defer { try? FileManager.default.removeItem(at: urls[0].deletingLastPathComponent()) }
        #expect(urls.count == 2)
        #expect(urls[0].lastPathComponent == "Photo 1.jpg")
        #expect(try Data(contentsOf: urls[0]) == bytes)
        #expect(urls[1] == file)
    }

    @Test func aPastedDraftIsDecodedAndPlacedOffMain() async throws {
        let (_, file, _, _) = try files()
        let picture = folder.appendingPathComponent("Shot.png")
        let bytes = Data(repeating: 0x5A, count: 24 << 20)
        try bytes.write(to: picture)
        await DraftClipboard.copy(provider: "claude", text: "see", command: nil, attachments: [picture, file].map(Attachment.init(url:)), to: board)?.value
        try FileManager.default.removeItem(at: picture)

        let start = ContinuousClock.now
        let pasting = try #require(DraftClipboard.pasting(from: board))
        let held = ContinuousClock.now - start
        let (draft, urls) = try #require(await pasting.value)
        let took = ContinuousClock.now - start
        defer { try? FileManager.default.removeItem(at: urls[0].deletingLastPathComponent()) }
        print("paste of a draft with a 24 MB gone picture: main \(held), whole \(took)")
        #expect(draft.text == "see" && urls.count == 2 && urls[1] == file)
        #expect(urls[0].lastPathComponent == "Shot.png" && urls[0].path != picture.path)
        #expect(try Data(contentsOf: urls[0]) == bytes)
        #expect(held < .milliseconds(15))
        board.clearContents()
        board.setString("just text", forType: .string)
        #expect(DraftClipboard.pasting(from: board) == nil)
    }

    @Test func otherAppsGetTextFilesAndImages() async throws {
        let (image, file, _, bytes) = try files()
        let command = SlashCommand(name: "review", description: "Review", hint: "", kind: .command)
        await DraftClipboard.copy(provider: "claude", text: "this PR", command: command, attachments: [image, file].map(Attachment.init(url:)), to: board)?.value

        #expect(board.string(forType: .string) == "/review this PR")
        let urls = board.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL]
        #expect(urls == [image, file])
        #expect(board.pasteboardItems?[1].data(forType: NSPasteboard.PasteboardType(UTType.jpeg.identifier)) == bytes)
        #expect(try #require(DraftClipboard.read(from: board)).command?.name == "review")
    }

    @Test func aLaterCopyKeepsTheBoard() async throws {
        let (image, _, _, _) = try files()
        let copying = DraftClipboard.copy(provider: "claude", text: "first", command: nil, attachments: [Attachment(url: image)], to: board)
        board.clearContents()
        board.setString("later", forType: .string)
        await copying?.value
        #expect(board.string(forType: .string) == "later" && !DraftClipboard.isOn(board))
    }

    @Test func plainTextIsNoDraft() {
        board.clearContents()
        board.setString("just text", forType: .string)
        #expect(DraftClipboard.read(from: board) == nil)
        #expect(!DraftClipboard.isOn(board))
    }
}
