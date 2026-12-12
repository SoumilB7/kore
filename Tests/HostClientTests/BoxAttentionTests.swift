import Foundation
import HostClient
import LinkProtocol
import Testing

@MainActor
@Suite("box attention")
struct BoxAttentionTests {
    static func item(_ chat: String, _ card: String) -> AttnItem {
        AttnItem(chatId: chat, provider: "claude", window: "app", chatTitle: "Totals", kind: .permission, cardId: card)
    }

    static func turn(_ chat: String, _ id: String, at: Double, _ outcome: AttnTurn.Outcome = .finished) -> AttnTurn {
        AttnTurn(chatId: chat, provider: "claude", window: "app", chatTitle: "Totals", turnId: id, outcome: outcome, at: at)
    }

    @Test func aTurnEndIsNewsOnceAndNeverForAChatFollowedHere() {
        var attention = BoxAttention()
        let none: (String) -> Bool = { _ in false }
        #expect(attention.state(open: [Self.item("a", "c1")], recent: [Self.turn("b", "t1", at: 10)], followed: none).isEmpty)
        #expect(attention.heardAt == 10 && attention.mark("a") == .waiting && attention.mark("b") == nil)
        #expect(attention.items("a").map(\.cardId) == ["c1"] && attention.openChats == ["a"])
        #expect(attention.event(.clear, item: nil, key: Self.item("a", "c1").key, turn: nil, followed: none) == nil)
        #expect(attention.mark("a") == nil)
        #expect(attention.event(.turn, item: nil, key: nil, turn: Self.turn("b", "t2", at: 20), followed: none)?.turnId == "t2")
        #expect(attention.mark("b") == .finished)
        attention.seen("b")
        #expect(attention.mark("b") == nil)
        let news = attention.state(open: [], recent: [Self.turn("b", "t1", at: 10), Self.turn("b", "t2", at: 20), Self.turn("c", "t3", at: 30, .failed)], followed: none)
        #expect(news.map(\.turnId) == ["t3"] && attention.mark("b") == nil && attention.mark("c") == .failed && attention.heardAt == 30)
        #expect(attention.event(.turn, item: nil, key: nil, turn: Self.turn("d", "t4", at: 40), followed: { $0 == "d" }) == nil)
        #expect(attention.mark("d") == nil && attention.heardAt == 40)
        _ = attention.event(.open, item: Self.item("c", "c2"), key: nil, turn: nil, followed: none)
        #expect(attention.mark("c") == .waiting)
        attention.gone("c")
        #expect(attention.mark("c") == nil && attention.items("c").isEmpty)
    }

    @Test func theConnectionHearsTheBoxAndKeepsWhatItHeard() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("boxattn-\(UUID().uuidString.prefix(6))")
        defer { try? FileManager.default.removeItem(at: root) }
        let (client, host) = FakeHost.pair()
        let connection = HostConnection(alias: "attn", cache: HostCache(alias: "attn", root: root)) { client }
        connection.retain()
        defer { connection.release() }
        var heard: [String] = []
        connection.onAttention("test") { chatId, ended in heard.append(chatId + (ended.map { ":" + $0.turnId } ?? "")) }
        _ = await host.handshake(windows: [], chats: [])
        #expect(await until { connection.isOnline })
        host.send(.attnState(aid: 3, open: [Self.item("a", "c1")], recent: [Self.turn("b", "t1", at: 10)]))
        #expect(await until { connection.attention.mark("a") == .waiting })
        #expect(heard == ["a"] && connection.attention.heardAt == 10)
        host.send(.attnEvent(aid: 4, op: .turn, item: nil, key: nil, turn: Self.turn("b", "t2", at: 20)))
        #expect(await until { connection.attention.mark("b") == .finished })
        #expect(heard == ["a", "b:t2"])
        host.send(.attnEvent(aid: 5, op: .clear, item: nil, key: Self.item("a", "c1").key, turn: nil))
        #expect(await until { connection.attention.mark("a") == nil })
        #expect(heard.last == "a")
        #expect(await until { HostCache(alias: "attn", root: root).state()?.attnAt == 20 })
        let again = HostConnection(alias: "attn", cache: HostCache(alias: "attn", root: root)) { FakeHost.pair().client }
        #expect(again.attention.heardAt == 20)
    }

    @Test func aChatShownHereTellsTheBoxItWasSeen() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("boxack-\(UUID().uuidString.prefix(6))")
        defer { try? FileManager.default.removeItem(at: root) }
        let (client, host) = FakeHost.pair()
        let connection = HostConnection(alias: "ack", cache: HostCache(alias: "ack", root: root)) { client }
        connection.retain()
        defer { connection.release() }
        _ = await host.handshake(windows: [], chats: [], caps: ["tx", "control", "stream", LayoutExport.authorityCap])
        #expect(await until { connection.isOnline })
        func ack() async -> [String: Any]? {
            guard let sent = await host.next("cmd", within: 5), let cmd = sent["cmd"] as? [String: Any], cmd["type"] as? String == "attn.ack" else { return nil }
            host.send(.result(.init(id: sent["id"] as? String ?? "", ok: true)))
            return cmd
        }
        connection.sawAttention("b")
        #expect(await host.next("cmd", within: 0.3) == nil)

        host.send(.attnState(aid: 7, open: [], recent: [Self.turn("b", "t1", at: 10)]))
        #expect(await until { connection.attention.heardAt == 10 })
        connection.sawAttention("b")
        let first = try #require(await ack())
        #expect(first["chatId"] as? String == "b" && first["seen"] as? Int == 7)
        connection.sawAttention("b")
        #expect(await host.next("cmd", within: 0.3) == nil)
        host.send(.attnEvent(aid: 9, op: .turn, item: nil, key: nil, turn: Self.turn("b", "t2", at: 20)))
        #expect(await until { connection.attention.heardAt == 20 })
        connection.sawAttention("b")
        #expect(try #require(await ack())["seen"] as? Int == 9)

        let (oldClient, oldHost) = FakeHost.pair()
        let old = HostConnection(alias: "ack-old", cache: HostCache(alias: "ack-old", root: root)) { oldClient }
        old.retain()
        defer { old.release() }
        _ = await oldHost.handshake(windows: [], chats: [])
        #expect(await until { old.isOnline })
        oldHost.send(.attnEvent(aid: 2, op: .turn, item: nil, key: nil, turn: Self.turn("c", "t3", at: 30)))
        #expect(await until { old.attention.heardAt == 30 })
        old.sawAttention("c")
        #expect(await oldHost.next("cmd", within: 0.3) == nil)
    }
}
