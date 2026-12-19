import Foundation
import Testing

@testable import KoreUI
@testable import src

@MainActor @Suite("a peer's stop", .serialized)
struct PeerStopTests {
    @Test(arguments: ["claude", "codex"])
    func aPeersStopEndsTheTurnAndLeavesTheOwnersSends(_ cli: String) throws {
        let chat = Chat(provider: try #require(Registry.provider(cli)), folder: FileManager.default.temporaryDirectory)
        defer { chat.close() }
        #expect(!chat.stop(peer: true), "nothing was running")
        chat.status.setRunning(true)
        chat.queueSend("after this")
        #expect(chat.heldCount == 1)
        #expect(chat.stop(peer: true))
        #expect(!chat.heldPaused, "a peer's stop never pauses the owner's held sends")
        chat.status.setRunning(false)
        #expect(!chat.stop(peer: true), "no turn to stop, and the held send is left alone")
        #expect(chat.heldCount == 1)
        chat.status.setRunning(true)
        chat.stop()
        #expect(chat.heldPaused, "the owner's own stop still pauses them")
        chat.status.setRunning(false)
    }
}
