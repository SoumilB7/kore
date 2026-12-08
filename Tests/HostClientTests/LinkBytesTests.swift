import Foundation
@testable import HostClient
import KoreCore
import KoreNet
import KoreTrust
@testable import LinkProtocol
import Testing

/// 0.3.13 (the owner: flaky wifi, few bytes): a link that comes back to a box whose CLIs didn't
/// change isn't sent them again. The Mac says the hash of the ones it holds in its hello; the box
/// leaves them out when they still hash the same. A box from before sends them whole, as ever.
@MainActor
@Suite("link bytes on a reconnect", .serialized, .timeLimit(.minutes(1)))
struct LinkBytesTests {
    /// Two CLIs the size of a box's (mybox, 2026-12-09: 15 Claude models, 8 Codex ones).
    static let clis: [CLIState] = [
        CLIState(
            provider: "claude",
            models: (0..<15).map { .init(id: "claude-model-\($0)", name: "Claude Model \($0)", efforts: ["low", "medium", "high", "xhigh", "max"], fast: true, auto: true) },
            effortScale: ["low", "medium", "high", "xhigh", "max"]),
        CLIState(
            provider: "codex",
            models: (0..<8).map { .init(id: "gpt-model-\($0)", name: "GPT Model \($0)", efforts: ["low", "medium", "high", "xhigh", "max", "ultra"], fast: true, auto: false) },
            effortScale: ["low", "medium", "high", "xhigh", "max", "ultra"]),
    ]

    /// A box linked over KoreNet, dropped once by the network (`between` runs while it's down),
    /// and linked again.
    func reconnect(_ box: FakeNetBox, root: URL, between: () -> Void = {}) async throws -> HostConnection {
        let defaults = suite()
        let secrets = MemorySecrets()
        let identity = try MacIdentity.loadOrCreate(secrets: secrets, defaults: defaults)
        try box.allow(mac: identity.device, key: identity.signer.publicKey)
        let own = FakeTailnet()
        own.addBox(key: box.nodeKey)
        own.held.withLock { $0.dial = { _ in try box.accept(.tailnet) } }
        let id = box.device.uuidString.lowercased()
        let directory = NodeDirectory(defaults: defaults)
        directory.upsert(.init(
            device: box.device, name: "box-1", ssh: nil, nodeKey: box.nodeKey, identityKey: box.identity.publicKey, enrolled: true, rekeyed: true, on: true))
        let support = root.appendingPathComponent("Kore")
        try DeviceBook(url: support.appendingPathComponent("net/devices.json")).update { $0 = [box.pinned] }
        let connection = HostConnection(alias: id, cache: HostCache(alias: id, root: support.appendingPathComponent("hosts")))
        connection.backoff = [.milliseconds(10)]
        let (switcher, settled) = netSwitch(defaults, root: root, directory: directory, connections: { [connection] }) {
            fakeEnv(.missing(.absent), sidecar: own, box: box, root: root, defaults: defaults, calls: EnvCalls(), secrets: secrets)
        }
        connection.router = switcher
        switcher.set(true)
        #expect(await arrives(settled) { $0 == "chose" })
        connection.retain()
        #expect(await holds { connection.isOnline && connection.route == .net && box.snapshotBytes.count == 1 })
        // The wifi drops: the link ends without a bye; the network back, it dials again.
        between()
        box.cut(0)
        #expect(await holds { !connection.isOnline })
        connection.retry()
        #expect(await holds { connection.isOnline })
        try #require(box.snapshotBytes.count == 2)
        connection.release()
        switcher.set(false)
        return connection
    }

    @Test func aReconnectWithTheSameCLIsIsntSentThemAgain() async throws {
        let root = netScratch()
        defer { try? FileManager.default.removeItem(at: root) }
        let box = FakeNetBox(root: root)
        box.clis = Self.clis
        let connection = try await reconnect(box, root: root)
        let hash = LinkExtras.hash(Self.clis)
        // The first link holds none; the second says the ones it holds.
        #expect(box.heardClisHashes == [nil, hash])
        let (first, again) = (box.snapshotBytes[0], box.snapshotBytes[1])
        let clisBytes = try JSONEncoder().encode(Self.clis).count
        #expect(first - again >= clisBytes - 64, "saved \(first - again) of \(first) bytes; the CLIs are \(clisBytes)")
        // The Mac still has them, and the box's hash with them.
        #expect(connection.clis == Self.clis)
        #expect(connection.clisHash == hash)
    }

    @Test func changedCLIsAreSentWholeAgain() async throws {
        let root = netScratch()
        defer { try? FileManager.default.removeItem(at: root) }
        let box = FakeNetBox(root: root)
        box.clis = Self.clis
        // The box's CLIs change while the link is down: the Mac's hash is another, so all come.
        var changed = Self.clis
        changed[0].models.removeLast()
        let connection = try await reconnect(box, root: root) { box.clis = changed }
        #expect(box.heardClisHashes == [nil, LinkExtras.hash(Self.clis)])
        #expect(box.snapshotBytes[1] >= box.snapshotBytes[0] - 256)
        #expect(connection.clis == changed)
        #expect(connection.clisHash == LinkExtras.hash(changed))
    }

    /// An older box (0.3.11): no hash with its CLIs, so the Mac says none, and every snapshot
    /// carries them as before.
    @Test func anOlderBoxSendsThemEveryTimeAsBefore() async throws {
        let root = netScratch()
        defer { try? FileManager.default.removeItem(at: root) }
        let box = FakeNetBox(root: root)
        box.clis = Self.clis
        box.hashesClis = false
        let connection = try await reconnect(box, root: root)
        #expect(box.heardClisHashes == [nil, nil])
        #expect(box.snapshotBytes[0] == box.snapshotBytes[1])
        #expect(connection.clis == Self.clis)
        #expect(connection.clisHash == nil)
    }

    /// The hello's field: an older peer's hello (none) reads as none, and the Mac's says it.
    @Test func theHelloSaysTheHashAndAnOlderOneReadsAsNone() throws {
        let hash = LinkExtras.hash(Self.clis)
        guard case .hello(_, let client, _, _, _) = try LinkMessage.decode(HostWire.hello(build: "1", clisHash: hash)) else { Issue.record("not a hello"); return }
        #expect(client.clisHash == hash)
        let older = #"{"t":"hello","proto":{"major":1,"minor":10},"client":{"name":"Kore","build":"0.3.12"},"proof":""}"#
        guard case .hello(_, let old, _, _, _) = try LinkMessage.decode(Data(older.utf8)) else { Issue.record("not a hello"); return }
        #expect(old.clisHash == nil)
        // KoreNet's hello the same.
        let net = NetControl.Hello(service: "link", device: UUID(), nonce: Data([1]), sig: Data([2]), credit: 4, clisHash: hash)
        let back = try JSONDecoder().decode(NetControl.Hello.self, from: JSONEncoder().encode(net))
        #expect(back.clisHash == hash)
        // The same CLIs hash the same, whatever order their fields were written in.
        #expect(LinkExtras.hash(Self.clis) == LinkExtras.hash(try JSONDecoder().decode([CLIState].self, from: JSONEncoder().encode(Self.clis))))
    }

    // MARK: "/" lists

    /// Four lists of the size a box's are (mybox, 2026-12-09: 4 distinct among 15 chats, ~8 KB each).
    static func list(_ count: Int, _ tag: String) -> [LinkSlash] {
        (0..<count).map { LinkSlash(name: "\(tag)-command-\($0)", description: "What \(tag) command \($0) does, as the menu shows it under its name.", kind: .command) }
    }

    static let lists = [list(70, "a"), list(70, "b"), list(70, "c"), list(45, "d")]

    static let chats: [ChatMeta] = (0..<15).map { i in
        ChatMeta(
            id: "chat-\(i)", provider: "claude", title: "Chat \(i)", state: .idle, mode: .init(id: "default", level: .manual), modeIds: ["default"],
            allowedModeIds: ["default"], model: nil, queued: 0, running: false, cards: [], can: .init(send: true, stop: false), commands: lists[i % 4])
    }

    @Test func aReconnectBringsEachSlashListOnceThenNone() async throws {
        let root = netScratch()
        defer { try? FileManager.default.removeItem(at: root) }
        let box = FakeNetBox(root: root)
        box.chats = Self.chats
        let connection = try await reconnect(box, root: root)
        let hashes = Self.lists.map { LinkHash.of($0) }.sorted()
        // The first link holds none (and says so); the second holds all four.
        #expect(box.heardLists == [[], hashes])
        let today = try LinkMessage.snapshot(rev: 1, windows: [], chats: Self.chats).encoded().count
        let (once, none) = (box.snapshotBytes[0], box.snapshotBytes[1])
        #expect(once < today / 3 && none < once / 2, "today \(today), once \(once), none \(none)")
        // The Mac's chats have their lists either way.
        #expect(Self.chats.allSatisfy { meta in connection.chats[meta.id]?.commands == meta.commands })
        #expect(Set(connection.commandLists.keys) == Set(hashes))
    }

    /// An older box (0.3.12): no hashes, every meta whole, as before; the Mac takes them so.
    @Test func anOlderBoxsMetasCarryTheirListsAsBefore() async throws {
        let root = netScratch()
        defer { try? FileManager.default.removeItem(at: root) }
        let box = FakeNetBox(root: root)
        box.chats = Self.chats
        box.namesLists = false
        let connection = try await reconnect(box, root: root)
        #expect(box.snapshotBytes[0] == box.snapshotBytes[1])
        #expect(Self.chats.allSatisfy { meta in connection.chats[meta.id]?.commands == meta.commands })
        #expect(connection.commandLists.isEmpty)
    }
}
