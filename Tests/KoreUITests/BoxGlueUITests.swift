import AppKit
import Foundation
import HostClient
import Testing

@testable import KoreUI
@testable import src

@Suite("box window glue") @MainActor
struct BoxGlueUITests {
    @Test func aLinkInABoxChatNamesTheBoxFile() {
        let box = BoxBinding(alias: "mybox", folder: "/home/me/app")
        func file(_ text: String) -> String? { Workspace.boxFile(URL(string: text) ?? URL(fileURLWithPath: text), box: box)?.0 }
        let standIn = box.standIn("/home/me/app/src/a.swift")
        #expect(Workspace.boxFile(standIn, box: box)?.0 == "/home/me/app/src/a.swift")
        #expect(file("/home/me/app/README.md") == "/home/me/app/README.md")
        let relative = Workspace.boxFile(URL(fileURLWithPath: "/home/me/app/src/b.swift:42"), box: box)
        #expect(relative?.0 == "/home/me/app/src/b.swift" && relative?.1 == 42)
        #expect(Workspace.boxFile(URL(string: "notes.md#L7")!, box: box).map { [$0.0, String($0.1 ?? 0)] } == ["/home/me/app/notes.md", "7"])
        #expect(file("/etc/passwd") == nil)
        #expect(file("/home/me/app/../other/x") == nil)
    }

    @Test func aBoxFilesChipNamesItAndReadsNothingHere() async {
        let url = BoxFileRef.url("/home/me/app/shot.png")
        let chip = Attachment(url: url)
        #expect(chip.name == "shot.png" && chip.kind == .image && chip.url == url)
        #expect(chip.thumbnail == nil)
        #expect(await Chat.reattach([chip]).first?.url == url)
    }

    @Test func aPastPictureIsSavedAgainOffMain() async throws {
        let rep = try #require(
            NSBitmapImageRep(
                bitmapDataPlanes: nil, pixelsWide: 4, pixelsHigh: 4, bitsPerSample: 8, samplesPerPixel: 4,
                hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
        let jpeg = try #require(rep.representation(using: .jpeg, properties: [:]))
        let files = await Chat.reattach([Attachment(name: "Image", kind: .image, imageData: jpeg)])
        let url = try #require(files.first?.url)
        defer { try? FileManager.default.removeItem(at: url) }
        #expect(url.pathExtension == "png" && (try? Data(contentsOf: url))?.starts(with: [0x89, 0x50, 0x4E, 0x47]) == true)
    }
}
