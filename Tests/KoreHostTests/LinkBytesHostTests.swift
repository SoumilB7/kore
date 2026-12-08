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
}
