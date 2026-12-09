import Foundation
import Testing

@testable import KoreHost
@testable import LinkProtocol
@testable import src

/// 0.3.13, kore-host's side: a hello that holds the box's CLIs (their hash) gets a snapshot
/// without them; one that holds others, or says nothing (an older Mac, a phone), gets them all.
@Suite("kore-host link bytes", .serialized)
@MainActor
struct LinkBytesHostTests {
    @Test func aHelloHoldingTheSameCLIsGetsASnapshotWithoutThem() async throws {
        let rig = try HostRig()
        defer { rig.finish() }
        try rig.host.start()
        // The box's models, as its CLIs list them.
        let claude = (0..<15).map { ModelOption(id: "claude-model-\($0)", name: "Claude Model \($0)", resolved: "claude-model-\($0)", efforts: ["low", "medium", "high", "xhigh", "max"]) }
        let codex = (0..<8).map { ModelOption(id: "gpt-model-\($0)", name: "GPT Model \($0)", resolved: "gpt-model-\($0)", efforts: ["low", "medium", "high", "xhigh", "max", "ultra"]) }
        rig.host.services.onModels?("claude", claude)
        rig.host.services.onModels?("codex", codex)
        try await until { rig.host.linkClis.count == 2 }
        let grant = try GrantStore(rig.paths.grants).allow("laptop", control: .full, socket: rig.paths.socket)

        /// One link's snapshot: its extras and its frame's size.
        func link(holding hash: String?) async throws -> (LinkExtras?, Int) {
            let client = try Client(rig.paths.socket)
            defer { client.socket.close() }
            try await until { !client.got.isEmpty }
            client.hello(grant: grant, clisHash: hash)
            try await until { client.got.count >= 3 }
            guard case .snapshot(_, _, _, let extras) = client.got[2] else { throw Waited.timeout }
            return (extras, client.raws[2].count)
        }

        // An older Mac (no hash): all of them, with their hash.
        let (old, full) = try await link(holding: nil)
        let hash = LinkExtras.hash(rig.host.linkClis)
        #expect(old?.clis == rig.host.linkClis)
        #expect(old?.clisHash == hash)
        // The Mac back with the same: none, the hash in their place.
        let (same, lean) = try await link(holding: hash)
        #expect(same?.clis == nil)
        #expect(same?.clisHash == hash)
        let clisBytes = try JSONEncoder().encode(rig.host.linkClis).count
        #expect(full - lean >= clisBytes - 64, "saved \(full - lean) of \(full) bytes; the CLIs are \(clisBytes)")
        // Holding others (the box's models changed meanwhile): all of them again.
        let (other, _) = try await link(holding: "0123456789abcdef0123456789abcdef")
        #expect(other?.clis == rig.host.linkClis)
    }

    /// Each distinct "/" list goes once per link, named by hash after; a hello holding them gets
    /// none; a client that names no lists (an older Mac, a phone's first link) gets today's shape.
    @Test func eachSlashListGoesOncePerLinkAndIsNamedAfter() async throws {
        let rig = try HostRig()
        defer { rig.finish() }
        try rig.host.start()
        // Chats that haven't started offer their CLI's own list: 3 Claude, 1 Codex, 2 lists.
        var made: [HostChat] = []
        for provider in ["claude", "claude", "claude", "codex"] {
            made.append(try #require(rig.host.newChat(folder: rig.folder.path, provider: provider, modelId: nil)))
        }
        let grant = try GrantStore(rig.paths.grants).allow("laptop", control: .full, socket: rig.paths.socket)

        func link(holding lists: [String]?) async throws -> (Client, [ChatMeta], Int) {
            let client = try Client(rig.paths.socket)
            try await until { !client.got.isEmpty }
            client.hello(grant: grant, commandLists: lists)
            try await until { client.got.count >= 3 }
            guard case .snapshot(_, _, let chats, _) = client.got[2] else { throw Waited.timeout }
            return (client, chats, client.raws[2].count)
        }

        // An older Mac: every meta with its list, no hash.
        let (old, oldChats, full) = try await link(holding: nil)
        old.socket.close()
        #expect(oldChats.count == 4 && oldChats.allSatisfy { $0.commands?.isEmpty == false && $0.commandsHash == nil })
        // A new Mac holding none: each list once, every meta naming its own.
        let (fresh, freshChats, once) = try await link(holding: [])
        fresh.socket.close()
        let hashes = Set(freshChats.compactMap(\.commandsHash))
        #expect(freshChats.allSatisfy { $0.commandsHash != nil } && hashes.count == 2)
        #expect(freshChats.filter { $0.commands != nil }.count == 2)
        #expect(freshChats.first { $0.commands != nil }.map { LinkHash.of($0.commands!) == $0.commandsHash } == true)
        // Back, holding both: no list at all.
        let (back, backChats, lean) = try await link(holding: hashes.sorted())
        defer { back.socket.close() }
        #expect(backChats.allSatisfy { $0.commands == nil } && Set(backChats.compactMap(\.commandsHash)) == hashes)
        let lists = try oldChats.reduce(0) { $0 + (try JSONEncoder().encode($1.commands)).count }
        #expect(full - lean >= lists - 100 * oldChats.count, "full \(full), once \(once), lean \(lean); lists \(lists)")
        #expect(once < full && lean < once)
        // A change later on this link: the meta names its list, which this link already carried.
        let before = back.got.count
        made[0].setTitle("Renamed")
        rig.host.broadcast(chats: [made[0]])
        try await until { back.got.count > before && back.got.contains { if case .delta = $0 { true } else { false } } }
        guard case .delta(_, _, let changed?, _, _, _) = back.got.last(where: { if case .delta = $0 { true } else { false } }) else { throw Waited.timeout }
        #expect(changed.first?.commands == nil && changed.first?.commandsHash != nil)
    }
}
