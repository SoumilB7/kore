import Foundation
import KoreNet
import KoreTrust
import Tailnet
import Testing

@testable import KoreHost
@testable import LinkProtocol
@testable import src

/// 0.3.14 S4a on the box (§7b "Deltas only, by cursor"): one revision for every client, and a
/// client back after a drop, or back on screen, takes what changed since the revision it holds,
/// not a snapshot. Another run's revision, one off the ring, or a grant changed since: a snapshot.
@Suite("replica S4a on the box", .serialized, .timeLimit(.minutes(1)))
@MainActor
struct ReplicaS4aTests {
    func isSnapshot(_ message: LinkMessage) -> Bool { if case .snapshot = message { true } else { false } }

    @Test func aLinkBackTakesWhatChangedSinceItsRevision() async throws {
        let rig = try HostRig()
        defer { rig.finish() }
        try rig.host.start()
        let a = try #require(rig.host.newChat(folder: rig.folder.path, provider: "claude", modelId: nil))
        let b = try #require(rig.host.newChat(folder: rig.folder.path, provider: "claude", modelId: nil))
        _ = try #require(rig.host.newChat(folder: rig.folder.path, provider: "codex", modelId: nil))
        let grant = try GrantStore(rig.paths.grants).allow("laptop", control: .full, socket: rig.paths.socket)

        /// A link: the challenge, the welcome, its state (a snapshot or a catch-up), the attention.
        func link(_ at: LinkMessage.Cursor?, grant: Grant = grant) async throws -> Client {
            let client = try Client(rig.paths.socket)
            try await until { !client.got.isEmpty }
            client.hello(grant: grant, at: at)
            try await until { client.got.count >= 4 }
            return client
        }

        let first = try await link(nil)
        guard case .welcome(let welcome) = first.got[1], case .snapshot(let rev, _, let all, _) = first.got[2] else { throw Waited.timeout }
        #expect(all.count == 3 && rev == rig.host.revs.rev)
        first.socket.close()

        // Meanwhile: one renamed, one closed.
        a.setTitle("Renamed")
        rig.host.broadcast(chats: [a])
        rig.host.close(b)

        let back = try await link(.init(epoch: welcome.epoch, rev: rev))
        guard case .delta(let now, let windows, let chats, let removed, let extras, let since) = back.got[2] else {
            Issue.record("no catch-up: \(back.got[2])")
            return
        }
        #expect(since == rev && now == rig.host.revs.rev && now > rev)
        #expect(chats?.map(\.id) == [a.id] && chats?.first?.title == "Renamed")
        #expect(removed == [b.id] && windows != nil && extras == nil)
        #expect(!back.got.contains(where: isSnapshot))
        back.socket.close()

        // Nothing changed since: the whole reconnect is a few bytes (§7b: ≤ 4 KB).
        let quiet = try await link(.init(epoch: welcome.epoch, rev: now))
        guard case .delta(let same, nil, nil, nil, nil, let from) = quiet.got[2] else {
            Issue.record("not an empty catch-up: \(quiet.got[2])")
            return
        }
        #expect(same == now && from == now)
        let bytes = quiet.raws[1...3].reduce(0) { $0 + $1.count }
        #expect(quiet.raws[2].count < 100 && bytes <= 4096, "catch-up \(quiet.raws[2].count) B, reconnect \(bytes) B")
        quiet.socket.close()

        // Another run's revision, or one this run never reached: a snapshot.
        let other = try await link(.init(epoch: "another-run", rev: now))
        #expect(isSnapshot(other.got[2]))
        other.socket.close()
        let ahead = try await link(.init(epoch: welcome.epoch, rev: now + 50))
        #expect(isSnapshot(ahead.got[2]))
        ahead.socket.close()
        // Its grant changed since: what it holds was made for the other, so a snapshot.
        let lowered = try GrantStore(rig.paths.grants).allow("laptop", control: .act, socket: rig.paths.socket)
        let act = try await link(.init(epoch: welcome.epoch, rev: rig.host.revs.rev), grant: lowered)
        #expect(isSnapshot(act.got[2]))
        act.socket.close()
    }

    /// Off screen it's sent nothing; back on screen, what it missed since the revision it was
    /// last sent, not a snapshot (§7b "A phone back on screen").
    @Test func backOnScreenItTakesWhatItMissed() async throws {
        let rig = try HostRig()
        defer { rig.finish() }
        try rig.host.start()
        let a = try #require(rig.host.newChat(folder: rig.folder.path, provider: "claude", modelId: nil))
        _ = try #require(rig.host.newChat(folder: rig.folder.path, provider: "claude", modelId: nil))
        let grant = try GrantStore(rig.paths.grants).allow("phone", control: .full, socket: rig.paths.socket)
        let client = try Client(rig.paths.socket)
        defer { client.socket.close() }
        try await until { !client.got.isEmpty }
        client.hello(grant: grant)
        try await until { client.got.count >= 4 }
        let held = rig.host.revs.rev
        client.socket.send(.presence(onScreen: false, chatId: nil))
        try await until { rig.host.provenClients.first?.onScreen == false }
        a.setTitle("While away")
        rig.host.broadcast(chats: [a])
        let before = client.got.count
        client.socket.send(.presence(onScreen: true, chatId: nil))
        try await until { client.got.count > before }
        guard case .delta(_, nil, let chats?, nil, nil, let since) = client.got[before] else {
            Issue.record("not a catch-up: \(client.got[before])")
            return
        }
        #expect(since == held && chats.map(\.title) == ["While away"])
        #expect(!client.got[before...].contains(where: isSnapshot))
    }

    /// §7b "One chat streaming, on screen": a streaming answer reaches a client following it in a
    /// few frames a second (at most `txPerSecond`, the first at once), every piece in them.
    @Test func aStreamingAnswerGoesAFewFramesASecond() async throws {
        let rig = try HostRig()
        defer { rig.finish() }
        try rig.host.start()
        var backends: [FloodStandIn] = []
        rig.host.services.backend = { _, _ in
            let made = FloodStandIn()
            backends.append(made)
            return made
        }
        let grant = try GrantStore(rig.paths.grants).allow("phone", control: .act, socket: rig.paths.socket)
        let hc = try #require(rig.host.newChat(folder: rig.folder.path, provider: "claude", modelId: nil))
        await hc.live(services: rig.host.services).start()
        let backend = try #require(backends.last)
        let client = try Client(rig.paths.socket)
        defer { client.socket.close() }
        try await until { !client.got.isEmpty }
        client.hello(grant: grant)
        try await until { client.got.contains { if case .attnState = $0 { true } else { false } } }
        client.socket.send(.txOpen(chatId: hc.id, last: 60))
        try await until { client.got.contains { if case .txPage = $0 { true } else { false } } }
        let mark = client.got.count
        let start = ContinuousClock.now
        backend.sink.yield(.turnStarted("t1", origin: .user, at: .now))
        for i in 0..<40 {
            backend.sink.yield(.text("a1", .answer, "piece \(i) "))
            try await Task.sleep(for: .milliseconds(10))
        }
        func deltas() -> [LinkMessage.TxDelta] { client.got[mark...].compactMap { if case .txDelta(let d) = $0 { d } else { nil } } }
        try await until { deltas().contains { $0.upserts.contains { $0.text?.contains("piece 39") == true } } }
        let took = ContinuousClock.now - start
        let most = Int((Double(took.components.seconds) + Double(took.components.attoseconds) / 1e18) * HostChat.txPerSecond) + 2
        #expect(deltas().count <= most && deltas().count < 40, "\(deltas().count) frames in \(took)")
    }

    // MARK: F14

    /// A call runs once per id: asked again while its answer is kept, that answer; after it's let
    /// go, fenced (`gone.answer`), never run again. A chat the box never had is unknown (a client
    /// ahead of it asks again); one it closed is gone.
    @Test func aCallRunOnceIsFencedAfterItsAnswerGoes() async throws {
        let rig = try HostRig()
        defer { rig.finish() }
        try rig.host.start()
        let hc = try #require(rig.host.newChat(folder: rig.folder.path, provider: "claude", modelId: nil))
        let other = try #require(rig.host.newChat(folder: rig.folder.path, provider: "claude", modelId: nil))
        let grant = try GrantStore(rig.paths.grants).allow("laptop", control: .full, socket: rig.paths.socket)
        let client = try await StreamClient(rig, grant: grant)
        defer { client.close() }
        func answer(_ id: String, _ chat: String) async throws -> ChatCallResult {
            let mark = client.frames.count
            client.send(ChatCall(id: id, chatId: chat, command: .interrupt))
            var found: ChatCallResult?
            try await until {
                found = client.frames[mark...].lazy.compactMap { try? JSONDecoder().decode(ChatCallResult.self, from: $0) }.first { $0.id == id }
                return found != nil
            }
            return try #require(found)
        }
        let first = try await answer("c1.t", hc.id)
        let again = try await answer("c1.t", hc.id)
        #expect(again.ok == first.ok && again.code == first.code && again.code != .goneAnswer)
        for i in 2...(HostChat.answersKept + 1) { _ = try await answer("c\(i).t", hc.id) }
        let fenced = try await answer("c1.t", hc.id)
        #expect(!fenced.ok && fenced.code == .goneAnswer)
        // A fresh id still runs.
        #expect(try await answer("c999.t", hc.id).code != .goneAnswer)
        #expect(try await answer("u1.t", "no-such-chat").code == .unknownRef)
        rig.host.close(other)
        #expect(try await answer("g1.t", other.id).code == .goneChat)
    }

    // MARK: KoreNet

    /// A device dialling the box over a socketpair (the box's half through `HostNet.greet`),
    /// naming in its hello what it holds of the box (a Mac), or resuming (a phone).
    func dial(_ rig: NetRig, _ device: Device, at: (String, Int)? = nil, resume: NetControl.Resume? = nil) throws -> LiveEnd {
        let (a, b) = try Sockets.pair()
        let book = DeviceBook(url: rig.rig.root.appendingPathComponent("devices-\(device.id.uuidString)-\(UUID().uuidString).json"))
        try book.update { $0 = [rig.boxRecord] }
        let local = NetLocal(device: device.id, kind: device.kind, nodeKey: device.nodeKey, signer: device.key)
        var setup = NetSession.Client(
            local: local, route: .tailnet, peer: NetPeerFacts(nodeKey: "nodekey:box", userId: 7), book: book, server: rig.identity.device,
            service: "link", resume: resume)
        (setup.linkEpoch, setup.linkRev) = (at?.0, at?.1)
        let end = LiveEnd(NetSession(fd: a, role: .client(setup), clock: { [clock = rig.clock] in clock.now }))
        let who = FakeTailnet.who(key: device.nodeKey)
        rig.net.greet(b, route: .tailnet, facts: HostNet.facts(who), whois: who)
        return end
    }

    @Test func overKoreNetAHelloOrAResumeNamesItsRevision() async throws {
        let rig = try await NetRig.make()
        defer { rig.finish() }
        let host = rig.rig.host
        let mac = Device("mac")
        try rig.allow(mac)
        let first = try dial(rig, mac)
        let epoch = try #require(try await first.next("welcome")["epoch"] as? String)
        let rev = try #require(try await first.next("snapshot")["rev"] as? Int)
        try await first.next("attn.state")
        host.broadcast(windows: true, chats: [])

        // A Mac's hello names it: what changed since (the windows), before the attention.
        let back = try dial(rig, mac, at: (epoch, rev))
        let caught = try await back.next("delta")
        try await back.next("attn.state")
        #expect(Array(back.types.prefix(3)) == ["welcome", "delta", "attn.state"])
        #expect(caught["since"] as? Int == rev && caught["windows"] != nil && caught["chats"] == nil)
        let now = try #require(caught["rev"] as? Int)

        // A phone's resume (its ticket honoured: this run's) names only the revision.
        let ticket = try #require(back.peer?.ticket)
        let phone = try dial(rig, mac, resume: .init(ticket: ticket, cursors: LinkResume.cursors(aid: 0, rev: now)))
        let quiet = try await phone.next("delta")
        try await phone.next("attn.state")
        #expect(phone.peer?.resumed == true && Array(phone.types.prefix(3)) == ["welcome", "delta", "attn.state"])
        #expect(quiet["since"] as? Int == now && quiet["windows"] == nil && quiet["chats"] == nil)

        // Its ticket spent (a resume that can't be this run's): a snapshot.
        let stale = try dial(rig, mac, resume: .init(ticket: ticket, cursors: LinkResume.cursors(aid: 0, rev: now)))
        try await stale.next("attn.state")
        #expect(stale.peer?.resumed == false && Array(stale.types.prefix(3)) == ["welcome", "snapshot", "attn.state"])
    }

    // MARK: The ring

    @Test func theRingMergesWhatChangedAndForgetsThePast() {
        var revs = HostRevs(capacity: 3)
        let one = revs.note(chats: ["a"])
        revs.note(removed: ["b"], windows: true)
        revs.note(chats: ["b"])
        // b closed then back: a change, not a removal; the windows changed on the way.
        #expect(revs.since(one) == .init(chats: ["b"], removed: [], windows: true, extras: false))
        #expect(revs.since(revs.rev) == HostRevs.Changes())
        #expect(revs.since(revs.rev + 1) == nil)
        revs.note(extras: true)
        // The ring holds three: revision 1 went, so a client at 0 takes a snapshot; one at 1 doesn't.
        #expect(revs.floor == 1 && revs.since(0) == nil)
        #expect(revs.since(1) == .init(chats: ["b"], removed: [], windows: true, extras: true))
    }
}
