import Foundation
@testable import HostClient
import LinkProtocol
import Testing

@MainActor
@Suite("the Mac's outbox for a box", .serialized)
struct OutboxAgeTests {
    @MainActor final class Said {
        var result: ChatCallResult?
    }

    @Test func aSendThatWaitedADayIsntSentAndSaysSo() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("outbox-age-\(UUID().uuidString.prefix(6))")
        defer { try? FileManager.default.removeItem(at: root) }
        let (client, host) = FakeHost.pair()
        let connection = HostConnection(alias: "aged", cache: HostCache(alias: "aged", root: root)) { client }
        connection.retain()
        defer { connection.release() }
        let said = Said()
        Task { said.result = await connection.call("c1", .send(text: "an old one", files: [], queued: nil, id: nil)) }
        for _ in 0..<200 { await Task.yield() }
        let was = HostCache.now
        HostCache.now = { Date.now.addingTimeInterval(HostCache.sendLifetime + 60) }
        defer { HostCache.now = was }
        _ = await host.handshake(windows: [], chats: [])
        #expect(await until { said.result != nil })
        #expect(said.result?.ok == false && said.result?.message == HostCache.expiredLine)
    }

    @Test func sendsKeepTheOrderTheyWereMadeIn() {
        let ids = ["c10.ab12", "c9.ab12", "c100.ab12", "c99.ab12"]
        #expect(ids.sorted(by: HostCache.sendOrder) == ["c9.ab12", "c10.ab12", "c99.ab12", "c100.ab12"])
    }
}
