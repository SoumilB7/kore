import Foundation
import HostClient
import LinkProtocol
import Testing

@testable import KoreLink
@testable import KoreUI
@testable import src

extension ChatMoveWindowTests {
    @MainActor
    @Suite("The phone can't start a chat here while its window runs on the box", .serialized)
    struct HeldPhoneSendTests {
        @Test func aPhoneSendOrPlanImplementIsRefusedWithTheHoldButStopStillWorks() throws {
            let root = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("kore-held-\(UUID().uuidString.prefix(6))")
            let mac = root.appendingPathComponent("app")
            try FileManager.default.createDirectory(at: mac, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: root) }
            let seen = MacSides.shared
            seen.use(root)
            defer { seen.use(HostCache.root()) }
            SyncPairList.shared.pair(mac: mac, alias: "mybox", box: "/home/me/app")
            defer { SyncPairList.shared.unpair(alias: "mybox", box: "/home/me/app") }
            seen.heard("mybox", "/home/me/app", WindowSide(gen: 1, op: "f1"))
            let line = try #require(seen.held(mac))
            let chat = Chat(provider: .claude, folder: mac)
            let sent = LinkActions.apply(.send(chatId: "c", text: "hi"), chat: chat)
            #expect(!sent.ok && sent.code == .elsewhere && sent.message == line)
            let implement = LinkActions.apply(.planReady(chatId: "c", choice: .implement), chat: chat)
            #expect(!implement.ok && implement.message == line)
            #expect(LinkActions.apply(.stop(chatId: "c"), chat: chat).ok)
        }
    }
}
