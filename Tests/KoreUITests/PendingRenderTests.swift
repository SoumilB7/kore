import Foundation
import KoreCore
@testable import src
import Testing

@testable import KoreUI

@MainActor
@Suite("a picture marked up, then sent at once")
struct PendingRenderTests {
    @MainActor final class Sent {
        var paths: [String]?
    }

    @Test(arguments: ["claude", "codex"])
    func aSendRightAfterDoneTakesTheMarkedUpPicture(cli: String) async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("render-\(UUID().uuidString.prefix(6))")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let original = folder.appendingPathComponent("shot.png")
        let marked = folder.appendingPathComponent("shot marked.png")
        let chat = Chat(provider: try #require(Registry.provider(cli)), folder: folder)
        chat.attach([original])
        let id = try #require(chat.attachments.first?.id)
        let gate = AsyncStream<Void>.makeStream()
        PendingRenders.add(chat) {
            for await _ in gate.stream { break }
            chat.replaceAttachment(id, with: marked)
        }
        let sent = Sent()
        PendingRenders.after(chat) { sent.paths = chat.attachments.compactMap { $0.url?.path } }
        await Task.yield()
        #expect(sent.paths == nil)
        gate.continuation.yield()
        for _ in 0..<1000 where sent.paths == nil { await Task.yield() }
        #expect(sent.paths == [marked.path])
    }

    @Test func aPastedPictureIsKeptOutsideTheTemporaryFolder() throws {
        let png = Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A]) + Data(repeating: 1, count: 32)
        let one = try #require(Attachments.saveImage(png))
        let two = try #require(Attachments.saveImage(png))
        defer { [one, two].forEach { try? FileManager.default.removeItem(at: $0) } }
        #expect(one != two)
        #expect(one.deletingLastPathComponent() == Attachments.pictures)
        #expect(one.path.hasPrefix(KoreFolders.support.path + "/"))
    }
}
