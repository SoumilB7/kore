import Foundation
import HostClient
import KoreCore
import LinkProtocol
import Testing

@testable import KoreHost
@testable import KoreLink
@testable import KoreUI
@testable import src

/// 0.3.14 S2d on the Mac. F30: a box chat this Mac doesn't follow (its tab not shown since Kore
/// opened) takes what the box says needs the user in it, as a local chat's tab and the phones
/// this Mac serves would: the box's card waiting, its turn end not yet seen. F13: an agent's
/// rows name a device by Kore's id, a box's link's or this Mac's own. No CLI runs.
@MainActor
@Suite("replica S2d on the Mac", .serialized)
struct ReplicaS2dTests {
    func until(_ seconds: Double = 10, _ condition: () -> Bool) async -> Bool {
        let end = Date().addingTimeInterval(seconds)
        while Date() < end {
            if condition() { return true }
            try? await Task.sleep(for: .milliseconds(20))
        }
        return condition()
    }

    func chatId(_ tab: ChatTab) -> String? { (tab.chat?.services as? BoxChatServices)?.chatId }

    @Test func aBoxChatNotFollowedHereShowsTheBoxsCardAndTurnEnd() async throws {
        let root = URL(fileURLWithPath: "/tmp/kba-\(UUID().uuidString.prefix(6))")
        let app = root.appendingPathComponent("app")
        try FileManager.default.createDirectory(at: app, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let paths = HostPaths(environment: [
            "HOME": root.path, "XDG_STATE_HOME": root.appendingPathComponent("state").path,
            "XDG_RUNTIME_DIR": root.appendingPathComponent("run").path, "XDG_CONFIG_HOME": root.appendingPathComponent("config").path,
        ])
        try HostConfig(folders: [app.path]).save(paths.config)
        let host = HostDaemon.forTest(paths: paths)
        try host.start()
        defer { host.stop() }
        let grant = try GrantStore(paths.grants).allow("laptop", control: .full, socket: paths.socket)
        let first = try #require(host.newChat(folder: app.path, provider: "claude", modelId: nil, title: "First"))
        let second = try #require(host.newChat(folder: app.path, provider: "claude", modelId: nil, title: "Second"))

        let alias = "attn-\(UUID().uuidString.prefix(6))"
        let socket = paths.socket.path
        let connection = HostConnection(alias: alias, cache: HostCache(alias: alias, root: root.appendingPathComponent("cache"))) {
            MoveDaemonTransport(path: socket, grant: grant)
        }
        HostConnection.adopt(connection)
        let box = BoxBinding(alias: alias, folder: app.path)
        let window = Workspace(folder: box.folderURL, restore: false, box: box)
        box.workspace = window
        box.windowOpened()
        defer { box.windowClosed() }
        #expect(await until { Set(window.tabs.compactMap(chatId)) == [first.id, second.id] })
        let chat = try #require(window.tabs.first { chatId($0) == second.id }?.chat)
        let other = try #require(window.tabs.first { chatId($0) == first.id }?.chat)
        #expect(!connection.isFollowed(second.id) && chat.boxAttention == nil)
        // The first link took the box's ledger as it was.
        #expect(await until { connection.attention.heardAt != nil })

        // What the connection tells (the window passes it to the phones' feed). The feed's tap is
        // shared with other suites running alongside, so it's heard here instead.
        var heard: [(id: String, ended: AttnTurn?)] = []
        connection.onAttention("s2d-test") { id, ended in heard.append((id, ended)) }
        defer { connection.onAttention("s2d-test", nil) }
        // The phones this Mac serves: a feed of its own, one phone on it.
        let source = CountingSource()
        source.all = [chat.id.uuidString: chat, other.id.uuidString: other]
        let feed = LinkFeed(source: source, taps: false)
        let phone = KeptClient()
        let client = phone.make()
        feed.attach(client)
        defer { feed.detach(client) }
        feed.tick()
        func tell(_ message: LinkMessage) { for client in host.connections where client.proven { client.send(message) } }
        let hc = try #require(host.chat(second.id))

        // A card waits on the box: the tab's mark, and the chat's card for a phone, by this
        // Mac's id for the chat.
        let card = AttnItem(chatId: second.id, provider: "claude", window: "app", chatTitle: "Second", kind: .permission, cardId: "c1")
        tell(.attnEvent(aid: 900, op: .open, item: card, key: nil, turn: nil))
        #expect(await until { chat.boxAttention == .waiting })
        #expect(LinkAttention.items(chat).map { "\($0.chatId) \($0.cardId)" } == ["\(chat.id.uuidString) c1"])
        #expect(heard.count == 1 && heard.first?.id == second.id && heard.first?.ended == nil)
        // Answered anywhere: gone here too.
        tell(.attnEvent(aid: 901, op: .clear, item: nil, key: card.key, turn: nil))
        #expect(await until { chat.boxAttention == nil })
        #expect(LinkAttention.items(chat).isEmpty)

        // Its turn ends on the box: the tab's done mark, and the phones hear it as this Mac's.
        tell(try #require(host.attention.turnEnded(hc, turn: "t1", outcome: .completed)))
        #expect(await until { chat.boxAttention == .finished })
        let ended = try #require(heard.last?.ended)
        #expect(ended.turnId == "t1" && heard.last?.id == second.id)
        feed.boxNoted(chat, ended)
        let relayed = phone.messages.compactMap { message -> AttnTurn? in
            if case .attnEvent(_, .turn, _, _, let turn?) = message { return turn }
            return nil
        }
        #expect(relayed.map { "\($0.chatId) \($0.turnId) \($0.outcome)" } == ["\(chat.id.uuidString) t1 finished"])

        // Shown here, it follows the box: seen, and its own state shows from then on.
        let follower = LinkChatBackend(connection: connection, provider: .claude, folder: app.path, chatId: second.id)
        connection.follow(follower)
        #expect(chat.boxAttention == nil)
        let before = heard.count
        tell(try #require(host.attention.turnEnded(hc, turn: "t2", outcome: .failed("boom"))))
        // Another chat's, after it: by then the followed one's was heard, and wasn't news.
        let firstHC = try #require(host.chat(first.id))
        tell(try #require(host.attention.turnEnded(firstHC, turn: "t3", outcome: .failed("boom"))))
        #expect(await until { other.boxAttention == .failed })
        #expect(chat.boxAttention == nil)
        #expect(heard.dropFirst(before).map { $0.ended?.turnId } == [nil, "t3"])
        // Its tab closed again: what it saw while shown stays seen.
        connection.unfollow(follower)
        #expect(chat.boxAttention == nil)
    }

    /// F13: the device an agent's rows name: a box's by its link (its KoreNet record, else the
    /// directory's entry for its alias), this Mac's by its own identity; nil while unknown.
    @Test func anAgentsRowsNameEachDeviceByKoresId() throws {
        let suite = "s2d-f13-\(UUID().uuidString.prefix(6))"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let directory = NodeDirectory(defaults: defaults)
        let saved = NodeDirectory.shared
        NodeDirectory.shared = directory
        defer { NodeDirectory.shared = saved }
        let device = UUID()
        let alias = "f13-\(UUID().uuidString.prefix(6))"
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(alias)
        defer { try? FileManager.default.removeItem(at: root) }
        let connection = HostConnection(alias: alias, cache: HostCache(alias: alias, root: root)) { PipeTransport(input: Pipe().fileHandleForReading, output: Pipe().fileHandleForWriting) }
        #expect(AgentReads.deviceId(connection) == nil)
        directory.upsert(NodeDirectory.Entry(device: device, name: "mybox", ssh: alias, nodeKey: nil, identityKey: Data([1])))
        #expect(AgentReads.deviceId(connection) == device.uuidString.lowercased())

        let mac = MacNet.shared
        defer { MacNet.shared = mac }
        MacNet.shared = nil
        #expect(AgentReads.deviceId(nil) == nil)
        let rig = try MacRig()
        defer { rig.finish() }
        MacNet.shared = rig.net
        #expect(AgentReads.deviceId(nil) == rig.host.device.uuidString.lowercased())
    }
}
