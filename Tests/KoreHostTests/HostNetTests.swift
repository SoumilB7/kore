import Foundation
import KoreNet
import KoreTrust
import Tailnet
import Testing

@testable import KoreHost
@testable import LinkProtocol
@testable import src

/// kore-host on KoreNet: devices dialling the daemon over socketpairs through `HostNet.greet`
/// (a fake tailnet's WhoIs, no port, no real tailnet), and over SSH through the attach relay.
@Suite("korenet host", .serialized)
@MainActor
struct HostNetTests {
    func up(_ rig: NetRig, _ device: Device, route: Binding.Route = .tailnet, whois: TailnetWhoIs? = nil) async throws -> Dialled {
        let dialled = try rig.dial(device, route: route, whois: whois)
        try await dialled.until { dialled.types.contains("snapshot") || dialled.closed != nil }
        #expect(dialled.up, "\(dialled.closed ?? "")")
        return dialled
    }

    /// Whether `check` holds within 5 s, yielding to the main queue (the box's sources) between
    /// looks; never sleeps.
    func settles(_ check: () -> Bool) async -> Bool {
        let end = ContinuousClock.now + .seconds(5)
        while !check() {
            guard ContinuousClock.now < end else { return false }
            await Task.yield()
        }
        return true
    }

    @Test func aKnownDeviceGetsTheLinkWithTheBooksRev() async throws {
        let rig = try await NetRig.make()
        defer { rig.finish() }
        let journal = Journal()
        let mac = Device("mac")
        try rig.allow(mac)
        let dialled = try await up(rig, mac)
        guard case .established(let peer) = dialled.session.state else { return }
        #expect(peer.abilities.allows(.run))
        #expect(Array(dialled.types.prefix(3)) == ["welcome", "snapshot", "attn.state"])
        let id = mac.id.uuidString.lowercased()
        #expect(journal.audit("connect").contains { $0.contains("device=\(id)") && $0.contains("route=tailnet") && $0.contains("control=full") })
    }

    @Test func anUnknownDeviceIsToldUnknownAndWaitsAsPending() async throws {
        let rig = try await NetRig.make()
        defer { rig.finish() }
        let journal = Journal()
        try rig.allow(Device("owner"))
        let phone = Device("pixel", kind: .phone)
        let enroll = NetControl.Enroll(name: "Pixel 9", kind: .phone, identityKey: phone.key.publicKey)
        let first = try rig.dial(phone, whois: FakeTailnet.who(key: phone.nodeKey, name: "pixel-9.tail.ts.net."), enroll: enroll)
        try await first.until { first.closed != nil }
        #expect(first.closed == "bye unknown")
        let waiting = try #require(rig.store.pending().first)
        #expect(waiting.nodeKey == phone.nodeKey && waiting.device == phone.id && waiting.kind == .phone && waiting.login == "me@example.com")
        #expect(waiting.identityKey == phone.key.publicKey && !waiting.claim)
        // This phone's notes: the journal is the process's, and tests running alongside note
        // their own devices in it.
        let notes = { journal.audit("pending").filter { $0.contains("device=\(phone.id.uuidString.lowercased())") } }
        // Again within the cool-down: kept once, noted once.
        let again = try rig.dial(phone, enroll: enroll)
        try await again.until { again.closed != nil }
        #expect(rig.store.pending().count == 1 && notes().count == 1)
        rig.clock.advance(DeviceStore.coolDown)
        let later = try rig.dial(phone, enroll: enroll)
        try await later.until { later.closed != nil }
        #expect(notes().count == 2)
        // Another user's node (shared in): closed, nothing kept.
        let stranger = Device("other")
        let shared = try rig.dial(stranger, whois: FakeTailnet.who(key: stranger.nodeKey, user: 99))
        try await shared.until { shared.closed != nil }
        #expect(rig.store.pending().count == 1)
        // Allowed on the box: the next hello is let in.
        try rig.store.allow(DeviceRecord.code(phone.id), at: rig.clock.now)
        let allowed = try await up(rig, phone)
        guard case .established(let peer) = allowed.session.state else { return }
        #expect(peer.abilities == [.read, .ask])
    }

    /// Never silent (2026-11-15: a Mac whose book lost this box hung up after the challenge
    /// every few seconds, and the journal said nothing): every refusal before the proof, and every
    /// peer that hangs up after the challenge, is an audit line with the device and the reason.
    /// A connect that closes without a word (Kore's probe) isn't one.
    @Test func everyRefusalAndHangUpAfterTheChallengeIsJournaled() async throws {
        let rig = try await NetRig.make()
        defer { rig.finish() }
        let journal = Journal()
        let mac = Device("mac")
        try rig.allow(mac)
        let id = mac.id.uuidString.lowercased()
        // The Mac's own book doesn't hold this box: it says `bye unknown` to the challenge.
        let lost = try rig.dial(mac, pinned: false)
        try await lost.until { lost.closed != nil }
        #expect(lost.closed == "unknown")
        let hungUp = await settles { journal.audit("refused").contains { $0.contains("device=\(id)") } }
        #expect(hungUp, "\(journal.lines)")
        #expect(journal.audit("refused").contains { $0.contains("device=\(id)") && $0.contains("node=\(mac.nodeKey)") && $0.contains("reason=\"bye unknown\"") })
        // Over SSH too (no node key there to name it by).
        let overSSH = try rig.dial(mac, route: .ssh, pinned: false)
        try await overSSH.until { overSSH.closed != nil }
        #expect(await settles { journal.audit("refused").contains { $0.contains("route=ssh") && $0.contains("reason=\"bye unknown\"") } }, "\(journal.lines)")
        // A device the box doesn't hold, refused before its proof: its hello names it.
        let stranger = Device("other")
        let shared = try rig.dial(stranger, whois: FakeTailnet.who(key: stranger.nodeKey, user: 99))
        try await shared.until { shared.closed != nil }
        let other = stranger.id.uuidString.lowercased()
        #expect(await settles { journal.audit("refused").contains { $0.contains("device=\(other)") && $0.contains("reason=unknown") } }, "\(journal.lines)")
        // A probe: connected, closed without a word (its own node key: suites run side by side).
        let key = "nodekey:probe-\(UUID().uuidString.prefix(8))"
        let (probe, boxSide) = try Sockets.pair()
        rig.net.greet(boxSide, route: .tailnet, facts: HostNet.facts(FakeTailnet.who(key: key)), whois: FakeTailnet.who(key: key))
        Sockets.closeFD(probe)
        _ = await settles { rig.net.handshaking(.tailnet) == 0 }
        #expect(!journal.audit("refused").contains { $0.contains(key) }, "\(journal.lines)")
    }

    @Test func anOwnerMacIsToldWhenADeviceWaits() async throws {
        let rig = try await NetRig.make()
        defer { rig.finish() }
        let mac = Device("mac")
        try rig.allow(mac)
        let owner = try await up(rig, mac)
        let phone = Device("pixel", kind: .phone)
        let knock = try rig.dial(phone)
        try await knock.until { knock.closed != nil }
        try await owner.until { owner.types.contains(DevicesWire.pending) }
        let pushed = try #require(owner.got.last { StreamWire.type($0) == DevicesWire.pending }.flatMap { DevicesWire.decode(DevicesWire.Pending.self, $0) })
        #expect(pushed.pending.map(\.nodeKey) == [phone.nodeKey])
    }

    @Test func aWaitingPhoneLeavesTheListAndGetsInOnceItsMacPushesIt() async throws {
        let rig = try await NetRig.make()
        defer { rig.finish() }
        let mac = Device("mac")
        try rig.allow(mac)
        let owner = try await up(rig, mac)
        let phone = Device("pixel", kind: .phone)
        let knock = try rig.dial(phone)
        try await knock.until { knock.closed != nil }
        try await owner.until { owner.types.contains(DevicesWire.pending) }
        // The Mac's catch-up: the box holds the phone, its pending entry goes, the owner hears.
        try owner.sendRaw(DevicesWire.encode(DevicesWire.Set(id: "m1", rev: 0, records: [rig.record(phone, issuedBy: mac.id)], merge: true)))
        try await owner.until { owner.types.filter { $0 == DevicesWire.pending }.count == 2 }
        let pushed = try #require(owner.got.last { StreamWire.type($0) == DevicesWire.pending }.flatMap { DevicesWire.decode(DevicesWire.Pending.self, $0) })
        #expect(pushed.pending.isEmpty && rig.store.pending().isEmpty)
        // Its next dial is let in, nothing else done.
        let back = try await up(rig, phone)
        guard case .established(let peer) = back.session.state else { return }
        #expect(peer.abilities == [.read, .ask])
    }

    @Test func anUnclaimedBoxKeepsItsFirstMacUntilItsOwnerAllows() async throws {
        let rig = try await NetRig.make()
        defer { rig.finish() }
        let journal = Journal()
        let mac = Device("mac")
        let enroll = NetControl.Enroll(name: "MacBook", kind: .mac, identityKey: mac.key.publicKey)
        let first = try rig.dial(mac, enroll: enroll)
        try await first.until { first.closed != nil }
        #expect(first.closed == "bye claim" && rig.store.claimant?.device == mac.id)
        // A second Mac of the same user waits as an ordinary pending device.
        let second = Device("mac2")
        let other = try rig.dial(second, enroll: .init(name: "iMac", kind: .mac, identityKey: second.key.publicKey))
        try await other.until { other.closed != nil }
        #expect(rig.store.claimant?.device == mac.id && rig.store.pending().count == 2)
        // Hours later the window has closed: its owner's Allow is refused.
        rig.clock.advance(6 * 3600)
        var allowed = enroll
        allowed.claim = true
        let late = try rig.dial(mac, enroll: allowed)
        try await late.until { late.closed != nil }
        #expect(late.closed == "bye unknown" && !rig.store.claimed)
        #expect(journal.audit("deny").contains { $0.contains("reason=\"claim window closed\"") })
        // `kore-host join` again opens it: the Allow now takes.
        try NetJoin.mark(rig.rig.paths, at: rig.clock.now)
        let claimed = try rig.dial(mac, enroll: allowed)
        try await claimed.until { claimed.types.contains("snapshot") || claimed.closed != nil }
        #expect(claimed.up)
        let record = try #require(try rig.store.book.record(mac.id))
        #expect(record.owner && record.kind == .mac && record.abilities.allows(.run) && record.nodeKeys == [mac.nodeKey])
        #expect(rig.store.claimed && rig.store.claimant == nil)
        #expect(journal.audit("allow").contains { $0.contains("how=claim") })
        // Claimed: the second Mac's own "claim" is just a pending device now.
        var other2 = NetControl.Enroll(name: "iMac", kind: .mac, identityKey: second.key.publicKey)
        other2.claim = true
        let refused = try rig.dial(second, enroll: other2)
        try await refused.until { refused.closed != nil }
        #expect(refused.closed == "bye unknown" && rig.store.all().count == 1)
    }

    @Test func aClaimNeedsTheSameUserAndKey() async throws {
        let rig = try await NetRig.make()
        defer { rig.finish() }
        let mac = Device("mac")
        // Another user's Mac never becomes the claimant.
        let elsewhere = try rig.dial(mac, whois: FakeTailnet.who(key: mac.nodeKey, user: 42), enroll: .init(name: "x", kind: .mac, identityKey: mac.key.publicKey))
        try await elsewhere.until { elsewhere.closed != nil }
        #expect(rig.store.claimant == nil)
        let enroll = NetControl.Enroll(name: "MacBook", kind: .mac, identityKey: mac.key.publicKey)
        let first = try rig.dial(mac, enroll: enroll)
        try await first.until { first.closed != nil }
        // The same device id with another key: refused, not claimed.
        var thief = mac
        thief.key = SoftwareIdentity()
        let forged = try rig.dial(thief, enroll: .init(name: "MacBook", kind: .mac, identityKey: thief.key.publicKey, claim: true))
        try await forged.until { forged.closed != nil }
        #expect(!rig.store.claimed)
    }

    @Test func devicesSetIsTakenOnlyFromAnOwnerMacAndRevokesAtOnce() async throws {
        let rig = try await NetRig.make()
        defer { rig.finish() }
        let journal = Journal()
        let mac = Device("mac"), phone = Device("pixel", kind: .phone)
        try rig.allow(mac)
        try rig.allow(phone, issuedBy: mac.id)
        let owner = try await up(rig, mac)
        let watching = try await up(rig, phone)
        // The phone can't set devices.
        try watching.send(DevicesWire.Set(id: "s0", rev: 50, records: []))
        try await watching.until { watching.types.contains(DevicesWire.result) }
        let refused = try #require(watching.got.compactMap { DevicesWire.decode(DevicesWire.Result.self, $0) }.first)
        #expect(!refused.ok && refused.rev == 2)
        #expect(journal.audit("denied").contains { $0.contains("kind=devices.set") })
        // The owner Mac drops the phone: its link ends with bye revoked at once.
        try owner.sendRaw(DevicesWire.encode(DevicesWire.Set(id: "s1", rev: 3, records: [rig.record(mac)])))
        try await owner.until { owner.types.contains(DevicesWire.result) }
        let done = try #require(owner.got.compactMap { DevicesWire.decode(DevicesWire.Result.self, $0) }.first)
        #expect(done.ok && done.rev == 3)
        try await watching.until { watching.closed != nil }
        #expect(watching.got.contains { (try? LinkMessage.decode($0)) == .bye(.revoked) })
        #expect(journal.audit("revoke").contains { $0.contains(phone.id.uuidString.lowercased()) })
        // The welcome says the rev a box offline through a change would compare.
        let back = try rig.dial(mac)
        try await back.until { back.up || back.closed != nil }
        #expect(rig.store.rev == 3)
    }

    @Test func aRecordRemovedEndsTheLinkAtItsNextCommand() async throws {
        let rig = try await NetRig.make()
        defer { rig.finish() }
        let mac = Device("mac")
        try rig.allow(mac)
        let dialled = try await up(rig, mac)
        _ = try rig.store.remove(mac.id.uuidString)
        try dialled.send(LinkMessage.cmd(id: "c1", .stop(chatId: "none")))
        try await dialled.until { dialled.closed != nil }
        #expect(dialled.got.contains { (try? LinkMessage.decode($0)) == .bye(.revoked) })
    }

    @Test func aRotatedNodeKeyIsKeptOnlyAfterProofAndTheLastThreeStay() async throws {
        let rig = try await NetRig.make()
        defer { rig.finish() }
        let journal = Journal()
        var mac = Device("mac")
        try rig.allow(mac)
        for n in 2...4 {
            mac.nodeKey = "nodekey:mac\(n)"
            _ = try await up(rig, mac)
        }
        let record = try #require(try rig.store.book.record(mac.id))
        #expect(record.nodeKeys == ["nodekey:mac2", "nodekey:mac3", "nodekey:mac4"])
        // Only this test's Mac: other suites rotate node keys in the same process.
        let mine = journal.audit("node-key").filter { $0.localizedCaseInsensitiveContains(mac.id.uuidString) }
        #expect(mine.count == 3 && mine.last?.contains("dropped=1") == true)
        // Another user behind a new key: refused, nothing kept.
        mac.nodeKey = "nodekey:mac5"
        let other = try rig.dial(mac, whois: FakeTailnet.who(key: "nodekey:mac5", user: 8))
        try await other.until { other.closed != nil }
        #expect(other.closed == "bye proof")
        // A wrong signature with a new key: refused before anything is kept.
        var forged = mac
        forged.key = SoftwareIdentity()
        forged.nodeKey = "nodekey:mac6"
        let bad = try rig.dial(forged)
        try await bad.until { bad.closed != nil }
        let kept = try rig.store.book.record(mac.id)?.nodeKeys
        #expect(kept == ["nodekey:mac2", "nodekey:mac3", "nodekey:mac4"])
    }

    @Test func preAuthFramesAreSmall() async throws {
        let rig = try await NetRig.make()
        defer { rig.finish() }
        let (client, box) = try Sockets.pair()
        defer { Sockets.closeFD(client) }
        rig.net.greet(box, route: .tailnet, facts: NetPeerFacts(nodeKey: "nodekey:x", userId: 7), whois: FakeTailnet.who(key: "nodekey:x"))
        // A frame over 4 KiB before the hello: the box hangs up.
        try Sockets.writeAll(client, NetFrame(queue: .interactive, stream: 0, payload: Data(repeating: 0x20, count: 5000)).encoded)
        var hungUp = false
        let end = ContinuousClock.now + .seconds(5)
        while !hungUp, ContinuousClock.now < end {
            await Task.yield()
            if let bytes = try? Sockets.read(client, max: 65536), bytes.isEmpty { hungUp = true }
        }
        #expect(hungUp)
    }

    @Test func thePortAdmitsThreeConnectionsAMinutePerSource() async throws {
        let rig = try await NetRig.make()
        defer { rig.finish() }
        let clock = HandClock()
        let tailnet = FakeTailnet(status: FakeTailnet.status(.running, ips: ["127.0.0.1"]))
        tailnet.state.withLock { $0.whois["127.0.0.1"] = FakeTailnet.who(key: "nodekey:lo") }
        let net = HostNet(host: rig.rig.host, identity: rig.identity, port: 0, limiter: PreAuthLimiter(clock: { clock.now }))
        net.join(tailnet)
        await net.settled()
        defer { net.stop() }
        #expect(net.bound == ["127.0.0.1"])
        // Port 0 for the test: the kernel's pick.
        let port = try #require(net.listenerPort)
        var answered = 0
        for _ in 0..<4 {
            let fd = try Sockets.connectTCP(try #require(IPAddress("127.0.0.1")), port: port)
            defer { Sockets.closeFD(fd) }
            Sockets.setNonBlocking(fd)
            let end = ContinuousClock.now + .seconds(5)
            var outcome: Bool?
            while outcome == nil, ContinuousClock.now < end {
                await Task.yield()
                do {
                    let bytes = try Sockets.read(fd, max: 4096)
                    outcome = !bytes.isEmpty
                } catch SocketError.timedOut {
                    continue
                } catch {
                    outcome = false
                }
            }
            if outcome == true {
                answered += 1
                // It speaks (a probe that only connects and closes costs no slot).
                try? Sockets.writeAll(fd, Data([0]))
            }
        }
        // Three got a challenge; the fourth was closed unread.
        #expect(answered == 3)
    }

    /// A device the box knows, proven, spends none of its source's three pre-auth connections a
    /// minute: a Mac following a box between its nodes (stop, move, `restart`) dials it 4–6 times
    /// in a minute, and was turned away unread until the minute ran out (the rig's box-ts-stops:
    /// 40 s back on Tailscale).
    @Test func aProvenDeviceSpendsNoPreAuthSlot() async throws {
        let rig = try await NetRig.make()
        defer { rig.finish() }
        let mac = Device("mac")
        try rig.allow(mac)
        let clock = HandClock()
        let tailnet = FakeTailnet(status: FakeTailnet.status(.running, ips: ["127.0.0.1"]))
        tailnet.state.withLock { $0.whois["127.0.0.1"] = FakeTailnet.who(key: mac.nodeKey) }
        let net = HostNet(host: rig.rig.host, identity: rig.identity, port: 0, limiter: PreAuthLimiter(clock: { clock.now }))
        net.join(tailnet)
        await net.settled()
        defer { net.stop() }
        let port = try #require(net.listenerPort)
        for i in 0..<5 {
            let link = try rig.client(mac, fd: try Sockets.connectTCP(try #require(IPAddress("127.0.0.1")), port: port))
            try await link.until { link.up || link.closed != nil }
            #expect(link.up, "link \(i + 1) turned away: \(link.closed ?? "")")
            link.session.close("quit")
        }
    }

    @Test func aTailnetLinkReplacesAnSSHOneNeverTheReverse() async throws {
        let rig = try await NetRig.make()
        defer { rig.finish() }
        let mac = Device("mac")
        try rig.allow(mac)
        let overSSH = try await up(rig, mac, route: .ssh)
        let overTailnet = try await up(rig, mac)
        try await overSSH.until { overSSH.closed != nil }
        #expect(overSSH.got.contains { (try? LinkMessage.decode($0)) == .bye(.replaced) })
        // An SSH link beside a live tailnet one: both stay.
        let sshAgain = try await up(rig, mac, route: .ssh)
        for _ in 0..<50 {
            overTailnet.pump()
            await Task.yield()
        }
        #expect(overTailnet.up && sshAgain.up)
        // The same route replaces.
        let tailnetAgain = try await up(rig, mac)
        try await overTailnet.until { overTailnet.closed != nil }
        #expect(tailnetAgain.up && sshAgain.up)
    }

    @Test func limitsAreKeptPerDeviceAcrossReconnects() async throws {
        let rig = try await NetRig.make()
        defer { rig.finish() }
        let phone = Device("pixel", kind: .phone)
        try rig.allow(phone)
        var dialled = try await up(rig, phone)
        for i in 0..<30 { try dialled.send(LinkMessage.cmd(id: "c\(i)", .stop(chatId: "none"))) }
        try await dialled.until { dialled.decoded(ResultProbe.self).filter { $0.t == "result" }.count >= 30 }
        dialled.session.close("quit")
        dialled = try await up(rig, phone)
        try dialled.send(LinkMessage.cmd(id: "c30", .stop(chatId: "none")))
        try await dialled.until { dialled.got.contains { (try? LinkMessage.decode($0)).map(Self.isRateLimited) ?? false } }
    }

    struct ResultProbe: Decodable { var t: String }

    static func isRateLimited(_ message: LinkMessage) -> Bool {
        if case .result(let r) = message { return r.code == .rateLimited }
        return false
    }

    @Test func aPhoneMayNotDriveAChatAndTheJournalSaysOnlyTheKind() async throws {
        let rig = try await NetRig.make()
        defer { rig.finish() }
        let journal = Journal()
        let phone = Device("pixel", kind: .phone)
        try rig.allow(phone)
        let hc = try #require(rig.rig.host.newChat(folder: rig.rig.folder.path, provider: "claude", modelId: "haiku"))
        let dialled = try await up(rig, phone)
        try dialled.send(ChatCall(id: "x1", chatId: hc.id, command: .send(text: "secret words", files: [], queued: nil, id: "m1")))
        try await dialled.until { !dialled.decoded(ChatCallResult.self).isEmpty }
        #expect(dialled.decoded(ChatCallResult.self).first?.code == .deniedControl)
        let denied = journal.audit("denied")
        #expect(denied.contains { $0.contains("kind=chat.call") })
        #expect(!journal.lines.joined().contains("secret words"))
    }

    @Test func usageSincePagesTheLedgerToAFullDevice() async throws {
        let rig = try await NetRig.make()
        defer { rig.finish() }
        let mac = Device("mac")
        try rig.allow(mac)
        rig.rig.host.usage.append(chat: "c1", provider: "claude", RequestUsage(id: "r1", at: rig.clock.now, model: "m", input: 5, output: 1))
        rig.rig.host.usage.append(chat: "c2", provider: "codex", RequestUsage(id: "r2", at: rig.clock.now, model: "m", input: 5, output: 1))
        let dialled = try await up(rig, mac)
        try dialled.send(UsageWire.Since(id: "u1", cursor: 1))
        try await dialled.until { !dialled.decoded(UsageWire.Page.self).isEmpty }
        let page = try #require(dialled.decoded(UsageWire.Page.self).first)
        #expect(page.lines.map(\.id) == ["r2"] && page.cursor == 2 && page.lines.first?.provider == "codex")
    }
}

/// The SSH → KoreNet upgrade and the dedupe across routes, for both CLIs.
@Suite("korenet upgrade", .serialized)
@MainActor
struct HostUpgradeTests {
    func upgraded(_ rig: NetRig, _ mac: Device, grant: Grant) async throws -> Dialled {
        let enroll = NetControl.Enroll(name: "MacBook", kind: .mac, identityKey: mac.key.publicKey)
        let dialled = try rig.dialAttach(mac, grant: grant, enroll: enroll)
        try await dialled.until { dialled.types.contains("snapshot") || dialled.closed != nil }
        return dialled
    }

    @Test func attachProto2EnrollsOnceExpiresTheGrantAndMovesItsChats() async throws {
        let rig = try await NetRig.make()
        defer { rig.finish() }
        let journal = Journal()
        let grants = GrantStore(rig.rig.paths.grants)
        let grant = try grants.allow("laptop", control: .full, socket: rig.rig.paths.socket)
        let hc = try #require(rig.rig.host.newChat(folder: rig.rig.folder.path, provider: "codex", modelId: nil))
        hc.setOwner(ChatOwner(host: "laptop", gen: 1, since: 0, name: "MacBook"))
        let mac = Device("mac")
        let dialled = try await upgraded(rig, mac, grant: grant)
        #expect(dialled.up, "\(dialled.closed ?? "")")
        let record = try #require(try rig.store.book.record(mac.id))
        #expect(record.kind == .mac && record.owner && record.abilities.allows(.run) && record.nodeKeys == ["ssh"] && record.userId == nil)
        let used = try #require(grants.load("laptop"))
        #expect(used.device == mac.id)
        #expect(used.expires == Int(rig.clock.now.timeIntervalSince1970 + Grant.upgradeGrace))
        #expect(hc.record.owner?.host == mac.id.uuidString.lowercased())
        #expect(journal.audit("enroll").contains { $0.contains("grant=laptop") && $0.contains("route=ssh") })
        // The secret is honoured once: another device naming the grant is refused.
        let thief = Device("thief")
        let again = try rig.dialAttach(thief, grant: grant, enroll: .init(name: "x", kind: .mac, identityKey: thief.key.publicKey))
        try await again.until { again.closed != nil }
        let stolen = try rig.store.book.record(thief.id)
        #expect(again.closed == "bye grant" && stolen == nil, "\(again.closed ?? "-"), stolen \(stolen != nil)")
        // A wrong secret too.
        var wrong = grant
        wrong.name = "laptop"
        wrong.secret = LinkProof.random(32)
        let other = Device("other")
        let forged = try rig.dialAttach(other, grant: wrong, enroll: .init(name: "x", kind: .mac, identityKey: other.key.publicKey))
        try await forged.until { forged.closed != nil }
        #expect(forged.closed == "bye grant")
        #expect(journal.audit("deny").filter { $0.contains("grant=laptop") }.count == 2)
        // 30 days on, the grant's SSH link is refused; the device's isn't.
        rig.clock.advance(Grant.upgradeGrace)
        #expect(grants.current("laptop", secret: grant.secret, at: rig.clock.now) == nil)
        let still = try rig.dial(mac, route: .ssh)
        try await still.until { still.up || still.closed != nil }
        #expect(still.up)
    }

    @Test func anExpiredGrantCarriesOnlyItsDevicesProofOverAttachProto2() async throws {
        let rig = try await NetRig.make()
        defer { rig.finish() }
        let grants = GrantStore(rig.rig.paths.grants)
        let grant = try grants.allow("laptop", control: .full, socket: rig.rig.paths.socket)
        let mac = Device("mac")
        _ = try await upgraded(rig, mac, grant: grant)
        rig.clock.advance(Grant.upgradeGrace + 1)
        let expired = try #require(grants.load("laptop"))
        #expect(expired.expired(at: rig.clock.now))
        // `attach` starts for it with `--proto 2` only, never 1.11; a grant never upgraded, no way.
        #expect(NetAttach.admits(expired, proto2: true, at: rig.clock.now))
        #expect(!NetAttach.admits(expired, proto2: false, at: rig.clock.now))
        var plain = expired
        plain.device = nil
        #expect(!NetAttach.admits(plain, proto2: true, at: rig.clock.now))
        // The enrolled device's proof gets in.
        let mine = try rig.dialAttach(mac, grant: expired, enroll: nil)
        try await mine.until { mine.types.contains("snapshot") || mine.closed != nil }
        #expect(mine.up)
        mine.session.close("quit")
        // No proof of that device: the same id with another key, or an enroll on the old secret.
        var forger = Device("mac")
        forger.id = mac.id
        let forged = try rig.dialAttach(forger, grant: expired, enroll: nil)
        try await forged.until { forged.closed != nil }
        #expect(forged.closed == "bye unknown")
        let other = Device("other")
        let enrolling = try rig.dialAttach(other, grant: expired, enroll: .init(name: "x", kind: .mac, identityKey: other.key.publicKey))
        try await enrolling.until { enrolling.closed != nil }
        let kept = try rig.store.book.record(other.id)
        #expect(enrolling.closed == "bye grant" && kept == nil)
    }

    /// Kore 0.3.7 keeps its identity in a file and made a new key (the Keychain's never read):
    /// the same Mac, over SSH on the grant it enrolled with, takes the new key in its own record.
    @Test func aMacWithANewKeyTakesItOverSSHOnItsOwnGrantOnly() async throws {
        let rig = try await NetRig.make()
        defer { rig.finish() }
        let journal = Journal()
        let grants = GrantStore(rig.rig.paths.grants)
        let grant = try grants.allow("laptop", control: .full, socket: rig.rig.paths.socket)
        let other = try grants.allow("desk", control: .full, socket: rig.rig.paths.socket)
        let mac = Device("mac")
        _ = try await upgraded(rig, mac, grant: grant)
        let before = try #require(try rig.store.book.record(mac.id))
        var fresh = Device("mac")
        fresh.id = mac.id
        let enroll = NetControl.Enroll(name: "MacBook", kind: .mac, identityKey: fresh.key.publicKey)
        // Not proved: on the tailnet, over SSH on another grant, or saying no key.
        let net = try rig.dial(fresh, enroll: enroll)
        try await net.until { net.closed != nil }
        let wrong = try rig.dialAttach(fresh, grant: other, enroll: enroll)
        try await wrong.until { wrong.closed != nil }
        let silent = try rig.dialAttach(fresh, grant: grant, enroll: nil)
        try await silent.until { silent.closed != nil }
        #expect(net.closed == "bye unknown" && wrong.closed == "bye unknown" && silent.closed == "bye unknown")
        #expect(try rig.store.book.record(mac.id)?.identityKey == mac.key.publicKey)
        #expect(journal.audit("deny").contains { $0.contains("grant=desk") && $0.contains("rekey grant") })
        // On its own grant once expired: refused (RC1, 2026-12-04: whoever read that grant on the
        // box took the Mac's place with it), in the journal.
        rig.clock.advance(Grant.upgradeGrace + 1)
        let stale = try #require(grants.load("laptop"))
        let late = try rig.dialAttach(fresh, grant: stale, enroll: enroll)
        try await late.until { late.closed != nil }
        #expect(try late.closed == "bye unknown" && rig.store.book.record(mac.id)?.identityKey == mac.key.publicKey)
        #expect(journal.audit("deny").contains { $0.contains("grant=laptop") && $0.contains("rekey grant") })
        // Set up's `allow` (the owner, over SSH) gives it a fresh window: then the key is taken,
        // nothing else of the record changes, and the owner's box line says it.
        let expired = try grants.allow("laptop", control: .full, socket: rig.rig.paths.socket, now: rig.clock.now)
        #expect(expired.device == mac.id && !expired.expired(at: rig.clock.now))
        let rekeyed = try rig.dialAttach(fresh, grant: expired, enroll: enroll)
        try await rekeyed.until { rekeyed.types.contains("snapshot") || rekeyed.closed != nil }
        #expect(rekeyed.up, "\(rekeyed.closed ?? "")")
        var after = try #require(try rig.store.book.record(mac.id))
        #expect(after.identityKey == fresh.key.publicKey)
        after.identityKey = before.identityKey
        after.lastSeen = before.lastSeen
        #expect(after == before)
        #expect(journal.audit("rekey").contains { $0.contains(mac.id.uuidString.lowercased()) && $0.contains("grant=laptop") && $0.contains("route=ssh") })
        rekeyed.session.close("quit")
        let said = HostRekeys.lines(rig.rig.paths, now: rig.clock.now)
        #expect(said.count == 1 && said[0].hasPrefix("\(after.name)'s key was replaced over SSH at "), "\(said)")
        #expect(HostRekeys.lines(rig.rig.paths, now: rig.clock.now.addingTimeInterval(86400 + 1)).isEmpty)
        // The old key no longer proves it, and the new one gets in with no enroll.
        let old = try rig.dialAttach(mac, grant: expired, enroll: nil)
        try await old.until { old.closed != nil }
        #expect(old.closed == "bye unknown")
        let plain = try rig.dialAttach(fresh, grant: expired, enroll: nil)
        try await plain.until { plain.types.contains("snapshot") || plain.closed != nil }
        #expect(plain.up)
    }

    /// Set up runs `allow` again on the grant a Mac enrolled with: the reissue keeps its device,
    /// and the Mac's new key still goes in over SSH (the critic's lockout: `bye unknown`, then
    /// Set up reissuing the grant again, round and round).
    @Test func criticRekeyOnAReissuedGrant() async throws {
        let rig = try await NetRig.make()
        defer { rig.finish() }
        let grants = GrantStore(rig.rig.paths.grants)
        let grant = try grants.allow("laptop", control: .full, socket: rig.rig.paths.socket)
        let mac = Device("mac")
        let first = try await upgraded(rig, mac, grant: grant)
        #expect(first.up)
        first.session.close("quit")
        let bound = try #require(grants.load("laptop"))
        // Set up again from the Mac (same grant name): a fresh secret, its device and expiry kept.
        let again = try grants.allow("laptop", control: .full, socket: rig.rig.paths.socket)
        #expect(again.secret != grant.secret && again.device == mac.id && again.expires == bound.expires)
        // 0.3.6 over SSH on the new grant: its old key still proves it.
        let old = try rig.dialAttach(mac, grant: again, enroll: nil)
        try await old.until { old.types.contains("snapshot") || old.closed != nil }
        #expect(old.up, "\(old.closed ?? "")")
        old.session.close("quit")
        // 0.3.7: a new key, on the grant it holds now.
        var fresh = Device("mac")
        fresh.id = mac.id
        let enroll = NetControl.Enroll(name: "MacBook", kind: .mac, identityKey: fresh.key.publicKey)
        let rekeyed = try rig.dialAttach(fresh, grant: again, enroll: enroll)
        try await rekeyed.until { rekeyed.types.contains("snapshot") || rekeyed.closed != nil }
        #expect(rekeyed.up, "rekey on reissued grant: \(rekeyed.closed ?? "")")
        rekeyed.session.close("quit")
        #expect(try rig.store.book.record(mac.id)?.identityKey == fresh.key.publicKey)
    }

    /// A grant a 0.3.6 `allow` issued again (no device on it): the Mac's SSH re-key on it binds
    /// it to that Mac, with an audit line; another Mac's grant, a forged id and the tailnet still
    /// get `bye unknown`.
    @Test func aRekeyOnAnUnboundReissuedGrantBindsItToItsMacOnly() async throws {
        let rig = try await NetRig.make()
        defer { rig.finish() }
        let journal = Journal()
        let grants = GrantStore(rig.rig.paths.grants)
        let mac = Device("mac"), desk = Device("desk")
        _ = try await upgraded(rig, mac, grant: try grants.allow("laptop", control: .full, socket: rig.rig.paths.socket))
        let deskGrant = try grants.allow("desk", control: .full, socket: rig.rig.paths.socket)
        _ = try await upgraded(rig, desk, grant: deskGrant)
        // kore-host 0.3.6's `allow` again: a fresh secret, no device, no expiry.
        try grants.save(Grant(name: "laptop", socket: rig.rig.paths.socket.path, secret: LinkProof.random(32), control: .full, created: 0))
        let unbound = try #require(grants.load("laptop"))
        var fresh = Device("mac")
        fresh.id = mac.id
        let enroll = NetControl.Enroll(name: "MacBook", kind: .mac, identityKey: fresh.key.publicKey)
        // Not on the tailnet; not on the desk Mac's own grant.
        let net = try rig.dial(fresh, enroll: enroll)
        try await net.until { net.closed != nil }
        let others = try rig.dialAttach(fresh, grant: try #require(grants.load("desk")), enroll: enroll)
        try await others.until { others.closed != nil }
        // A forged id: the desk Mac's id with a key it never held, on the unbound grant (desk has
        // its own grant, so this one isn't its).
        var forger = Device("desk")
        forger.id = desk.id
        let forged = try rig.dialAttach(forger, grant: unbound, enroll: .init(name: "x", kind: .mac, identityKey: forger.key.publicKey))
        try await forged.until { forged.closed != nil }
        #expect(net.closed == "bye unknown" && others.closed == "bye unknown" && forged.closed == "bye unknown")
        #expect(try rig.store.book.record(desk.id)?.identityKey == desk.key.publicKey)
        #expect(try #require(grants.load("laptop")).device == nil)
        // The Mac itself: its new key is taken and the grant is its own from now on.
        let rekeyed = try rig.dialAttach(fresh, grant: unbound, enroll: enroll)
        try await rekeyed.until { rekeyed.types.contains("snapshot") || rekeyed.closed != nil }
        #expect(rekeyed.up, "\(rekeyed.closed ?? "")")
        rekeyed.session.close("quit")
        let stamped = try #require(grants.load("laptop"))
        #expect(stamped.device == mac.id && stamped.secret == unbound.secret)
        #expect(stamped.expires == Int(rig.clock.now.timeIntervalSince1970 + Grant.upgradeGrace))
        #expect(try rig.store.book.record(mac.id)?.identityKey == fresh.key.publicKey)
        let id = mac.id.uuidString.lowercased()
        #expect(journal.audit("bind").contains { $0.contains(id) && $0.contains("grant=laptop") && $0.contains("how=rekey") })
        #expect(journal.audit("rekey").contains { $0.contains(id) && $0.contains("grant=laptop") })
        // An expired unbound grant isn't one.
        try grants.save(Grant(name: "spare", socket: rig.rig.paths.socket.path, secret: "s", control: .full, created: 0, expires: 1))
        #expect(!HostNet.rekeys(try #require(grants.load("spare")), for: UUID(), among: grants.all(), at: rig.clock.now))
        // A device gone from the book: `allow` lets its grant go back to unbound.
        let freed = try grants.allow("desk", control: .full, socket: rig.rig.paths.socket) { _ in false }
        #expect(freed.device == nil && freed.expires == nil)
    }

    @Test func theFirstTailnetLinkOfAnUpgradedMacTakesItsNodeKey() async throws {
        let rig = try await NetRig.make()
        defer { rig.finish() }
        let grant = try GrantStore(rig.rig.paths.grants).allow("laptop", control: .full, socket: rig.rig.paths.socket)
        let mac = Device("mac")
        _ = try await upgraded(rig, mac, grant: grant)
        // Another user's WhoIs: refused.
        let wrong = try rig.dial(mac, whois: FakeTailnet.who(key: mac.nodeKey, user: 9))
        try await wrong.until { wrong.closed != nil }
        // The box's own user: kept.
        let right = try rig.dial(mac)
        try await right.until { right.types.contains("snapshot") || right.closed != nil }
        #expect(right.up)
        let record = try #require(try rig.store.book.record(mac.id))
        #expect(record.userId == 7 && record.nodeKeys == [mac.nodeKey])
    }

    @Test(arguments: ["claude", "codex"])
    func aCallSentOnTheTailnetThenResentOverAttachIsAnsweredOnce(provider: String) async throws {
        let rig = try await NetRig.make()
        defer { rig.finish() }
        let backend = StreamStandIn()
        rig.rig.host.services.backend = { _, _ in backend }
        let grant = try GrantStore(rig.rig.paths.grants).allow("laptop", control: .full, socket: rig.rig.paths.socket)
        let hc = try #require(rig.rig.host.newChat(folder: rig.rig.folder.path, provider: provider, modelId: nil))
        let mac = Device("mac")
        let setup = try await upgraded(rig, mac, grant: grant)
        setup.session.close("quit")
        // On the tailnet: the call goes, then the link drops before its answer is read.
        let tailnet = try rig.dial(mac)
        try await tailnet.until { tailnet.types.contains("snapshot") || tailnet.closed != nil }
        let call = ChatCall(id: "call-1", chatId: hc.id, command: .send(text: "hello", files: [], queued: nil, id: "m1"))
        try tailnet.send(call)
        for _ in 0..<5 { tailnet.pump() }
        tailnet.session.close("quit")
        // Over SSH (link 1.11, the upgraded grant): the same call again.
        let attach = try await StreamClient(rig.rig, grant: try #require(GrantStore(rig.rig.paths.grants).load("laptop")))
        attach.send(call)
        try await until { attach.frames.contains { (try? JSONDecoder().decode(ChatCallResult.self, from: $0))?.id == "call-1" } }
        let answer = try #require(attach.frames.lazy.compactMap { try? JSONDecoder().decode(ChatCallResult.self, from: $0) }.first { $0.id == "call-1" })
        #expect(answer.ok)
        #expect(backend.calls.filter { $0.hasPrefix("send hello") }.count == 1)
        attach.close()
    }
}

extension HostNet {
    /// The first listener's port (a test binds port 0).
    var listenerPort: UInt16? { firstListener.flatMap(Sockets.localPort) }
}

/// 1.13: `kore-host devices logs`: the daemon reads a linked phone's own log over its live link.
extension HostNetTests {
    @Test func aPhoneLogAskIsReadOverItsLinkIntoTheStateFolder() async throws {
        let rig = try await NetRig.make()
        defer { rig.finish() }
        let phone = Device("pixel", kind: .phone)
        try rig.allow(phone)
        let dialled = try await up(rig, phone)
        let name = phone.id.uuidString.lowercased()
        let asks = rig.rig.host.paths.state.appendingPathComponent("asks", isDirectory: true)
        try FileManager.default.createDirectory(at: asks, withIntermediateDirectories: true)
        FileManager.default.createFile(atPath: asks.appendingPathComponent("phone-logs-" + name).path, contents: Data())
        rig.rig.host.phoneLogAsks()
        // The phone answers the ask with its log, in one piece.
        var ask: (id: String, offset: Int)?
        try await dialled.until {
            for message in dialled.decoded(LinkMessage.self) { if case .logsGet(let id, let offset) = message { ask = (id, offset) } }
            return ask != nil
        }
        #expect(ask?.offset == 0)
        let log = "2026-11-17T10:41:03.118Z info screen on=true\n"
        try dialled.send(LinkMessage.logsChunk(id: ask!.id, offset: 0, total: log.utf16.count, text: log))
        let file = rig.rig.host.paths.state.appendingPathComponent("phone-logs/\(name).log")
        try await dialled.until { FileManager.default.fileExists(atPath: file.path) }
        #expect(try String(contentsOf: file, encoding: .utf8) == log)
        #expect((try? FileManager.default.contentsOfDirectory(atPath: asks.path))?.isEmpty == true)
    }
}
