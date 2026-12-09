import Foundation
import KoreNet
import KoreTrust
import Tailnet
import Testing

@testable import KoreHost
@testable import LinkProtocol
@testable import src

@Suite("korenet host", .serialized)
@MainActor
struct HostNetTests {
    func up(_ rig: NetRig, _ device: Device, route: Binding.Route = .tailnet, whois: TailnetWhoIs? = nil) async throws -> Dialled {
        let dialled = try rig.dial(device, route: route, whois: whois)
        try await dialled.until { dialled.types.contains("snapshot") || dialled.closed != nil }
        #expect(dialled.up, "\(dialled.closed ?? "")")
        return dialled
    }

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
        let notes = { journal.audit("pending").filter { $0.contains("device=\(phone.id.uuidString.lowercased())") } }
        let again = try rig.dial(phone, enroll: enroll)
        try await again.until { again.closed != nil }
        #expect(rig.store.pending().count == 1 && notes().count == 1)
        rig.clock.advance(DeviceStore.coolDown)
        let later = try rig.dial(phone, enroll: enroll)
        try await later.until { later.closed != nil }
        #expect(notes().count == 2)
        let stranger = Device("other")
        let shared = try rig.dial(stranger, whois: FakeTailnet.who(key: stranger.nodeKey, user: 99))
        try await shared.until { shared.closed != nil }
        #expect(rig.store.pending().count == 1)
        try rig.store.allow(DeviceRecord.code(phone.id), at: rig.clock.now)
        let allowed = try await up(rig, phone)
        guard case .established(let peer) = allowed.session.state else { return }
        #expect(peer.abilities == [.read, .ask])
    }

    @Test func everyRefusalAndHangUpAfterTheChallengeIsJournaled() async throws {
        let rig = try await NetRig.make()
        defer { rig.finish() }
        let journal = Journal()
        let mac = Device("mac")
        try rig.allow(mac)
        let id = mac.id.uuidString.lowercased()
        let lost = try rig.dial(mac, pinned: false)
        try await lost.until { lost.closed != nil }
        #expect(lost.closed == "unknown")
        let hungUp = await settles { journal.audit("refused").contains { $0.contains("device=\(id)") } }
        #expect(hungUp, "\(journal.lines)")
        #expect(journal.audit("refused").contains { $0.contains("device=\(id)") && $0.contains("node=\(mac.nodeKey)") && $0.contains("reason=\"bye unknown\"") })
        let overSSH = try rig.dial(mac, route: .ssh, pinned: false)
        try await overSSH.until { overSSH.closed != nil }
        #expect(await settles { journal.audit("refused").contains { $0.contains("route=ssh") && $0.contains("reason=\"bye unknown\"") } }, "\(journal.lines)")
        let stranger = Device("other")
        let shared = try rig.dial(stranger, whois: FakeTailnet.who(key: stranger.nodeKey, user: 99))
        try await shared.until { shared.closed != nil }
        let other = stranger.id.uuidString.lowercased()
        #expect(await settles { journal.audit("refused").contains { $0.contains("device=\(other)") && $0.contains("reason=unknown") } }, "\(journal.lines)")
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
        try owner.sendRaw(DevicesWire.encode(DevicesWire.Set(id: "m1", rev: 0, records: [rig.record(phone, issuedBy: mac.id)], merge: true)))
        try await owner.until { owner.types.filter { $0 == DevicesWire.pending }.count == 2 }
        let pushed = try #require(owner.got.last { StreamWire.type($0) == DevicesWire.pending }.flatMap { DevicesWire.decode(DevicesWire.Pending.self, $0) })
        #expect(pushed.pending.isEmpty && rig.store.pending().isEmpty)
        let back = try await up(rig, phone)
        guard case .established(let peer) = back.session.state else { return }
        #expect(peer.abilities == [.read, .ask])
    }

    @Test func anUnclaimedBoxIsClaimedOnlyWithItsJoinCode() async throws {
        let rig = try await NetRig.make()
        defer { rig.finish() }
        let journal = Journal()
        let code = try NetJoin.mark(rig.rig.paths, at: rig.clock.now)
        let squatter = Device("squat"), mac = Device("mac")
        let first = try rig.dial(squatter, enroll: .init(name: "MacBook", kind: .mac, identityKey: squatter.key.publicKey))
        try await first.until { first.closed != nil }
        #expect(first.closed == "bye claim")
        let enroll = NetControl.Enroll(name: "MacBook", kind: .mac, identityKey: mac.key.publicKey)
        let second = try rig.dial(mac, enroll: enroll)
        try await second.until { second.closed != nil }
        #expect(second.closed == "bye claim")
        for guess in [nil, "000000"] {
            let tried = try rig.dial(squatter, enroll: .init(name: "MacBook", kind: .mac, identityKey: squatter.key.publicKey, claim: true, joinCode: guess))
            try await tried.until { tried.closed != nil }
            #expect(tried.closed == "bye code" && !rig.store.claimed)
        }
        #expect(journal.audit("deny").contains { $0.contains("wrong claim code") })
        var allowed = enroll
        allowed.claim = true
        allowed.joinCode = NetJoin.shown(code)
        let claimed = try rig.dial(mac, enroll: allowed)
        try await claimed.until { claimed.types.contains("snapshot") || claimed.closed != nil }
        #expect(claimed.up)
        let record = try #require(try rig.store.book.record(mac.id))
        #expect(record.owner && record.kind == .mac && record.abilities.allows(.run) && record.nodeKeys == [mac.nodeKey])
        #expect(try rig.store.book.record(squatter.id) == nil && rig.store.claimed)
        #expect(journal.audit("allow").contains { $0.contains("how=claim") })
        let late = try rig.dial(squatter, enroll: .init(name: "MacBook", kind: .mac, identityKey: squatter.key.publicKey, claim: true, joinCode: code))
        try await late.until { late.closed != nil }
        #expect(late.closed == "bye unknown" && rig.store.all().count == 1)
    }

    @Test func aClaimComesOnlyFromAMacThatKnockedWithThatKey() async throws {
        let rig = try await NetRig.make()
        defer { rig.finish() }
        let journal = Journal()
        let code = try NetJoin.mark(rig.rig.paths, at: rig.clock.now)
        let relay = Device("relay"), mac = Device("mac")
        let cold = try rig.dial(relay, enroll: .init(name: "MacBook", kind: .mac, identityKey: relay.key.publicKey, claim: true, joinCode: code))
        try await cold.until { cold.closed != nil }
        #expect(cold.closed == "bye unknown" && !rig.store.claimed)
        #expect(journal.audit("deny").contains { $0.contains("not a claimant") })
        let knock = try rig.dial(relay, enroll: .init(name: "MacBook", kind: .mac, identityKey: relay.key.publicKey))
        try await knock.until { knock.closed != nil }
        var other = relay
        other.key = SoftwareIdentity()
        let swapped = try rig.dial(other, enroll: .init(name: "MacBook", kind: .mac, identityKey: other.key.publicKey, claim: true, joinCode: code))
        try await swapped.until { swapped.closed != nil }
        #expect(swapped.closed == "bye unknown" && !rig.store.claimed)
        let enroll = NetControl.Enroll(name: "MacBook", kind: .mac, identityKey: mac.key.publicKey)
        let second = try rig.dial(mac, enroll: enroll)
        try await second.until { second.closed != nil }
        var allowed = enroll
        allowed.claim = true
        allowed.joinCode = code
        let claimed = try rig.dial(mac, enroll: allowed)
        try await claimed.until { claimed.types.contains("snapshot") || claimed.closed != nil }
        #expect(claimed.up && rig.store.claimed)
    }

    @Test func wrongCodesAndTimeCloseTheClaimWindow() async throws {
        let rig = try await NetRig.make()
        defer { rig.finish() }
        let mac = Device("mac")
        var code = try NetJoin.mark(rig.rig.paths, at: rig.clock.now)
        let knock = try rig.dial(mac, enroll: .init(name: "MacBook", kind: .mac, identityKey: mac.key.publicKey))
        try await knock.until { knock.closed != nil }
        for _ in 0..<NetJoin.tries {
            let tried = try rig.dial(mac, enroll: .init(name: "MacBook", kind: .mac, identityKey: mac.key.publicKey, claim: true, joinCode: "999999"))
            try await tried.until { tried.closed != nil }
        }
        #expect(!NetJoin.open(rig.rig.paths, now: rig.clock.now))
        let right = try rig.dial(mac, enroll: .init(name: "MacBook", kind: .mac, identityKey: mac.key.publicKey, claim: true, joinCode: code))
        try await right.until { right.closed != nil }
        #expect(right.closed == "bye unknown" && !rig.store.claimed)
        code = try NetJoin.mark(rig.rig.paths, at: rig.clock.now)
        rig.clock.advance(NetJoin.window + 1)
        let late = try rig.dial(mac, enroll: .init(name: "MacBook", kind: .mac, identityKey: mac.key.publicKey, claim: true, joinCode: code))
        try await late.until { late.closed != nil }
        #expect(late.closed == "bye unknown" && !rig.store.claimed)
    }

    @Test func aClaimNeedsTheSameUserAndKey() async throws {
        let rig = try await NetRig.make()
        defer { rig.finish() }
        let mac = Device("mac")
        let elsewhere = try rig.dial(mac, whois: FakeTailnet.who(key: mac.nodeKey, user: 42), enroll: .init(name: "x", kind: .mac, identityKey: mac.key.publicKey))
        try await elsewhere.until { elsewhere.closed != nil }
        #expect(rig.store.claimant == nil)
        let enroll = NetControl.Enroll(name: "MacBook", kind: .mac, identityKey: mac.key.publicKey)
        let first = try rig.dial(mac, enroll: enroll)
        try await first.until { first.closed != nil }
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
        try watching.send(DevicesWire.Set(id: "s0", rev: 50, records: []))
        try await watching.until { watching.types.contains(DevicesWire.result) }
        let refused = try #require(watching.got.compactMap { DevicesWire.decode(DevicesWire.Result.self, $0) }.first)
        #expect(!refused.ok && refused.rev == 2)
        #expect(journal.audit("denied").contains { $0.contains("kind=devices.set") })
        try owner.sendRaw(DevicesWire.encode(DevicesWire.Set(id: "s1", rev: 3, records: [rig.record(mac)])))
        try await owner.until { owner.types.contains(DevicesWire.result) }
        let done = try #require(owner.got.compactMap { DevicesWire.decode(DevicesWire.Result.self, $0) }.first)
        #expect(done.ok && done.rev == 3)
        try await watching.until { watching.closed != nil }
        #expect(watching.got.contains { (try? LinkMessage.decode($0)) == .bye(.revoked) })
        #expect(journal.audit("revoke").contains { $0.contains(phone.id.uuidString.lowercased()) })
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
        let mine = journal.audit("node-key").filter { $0.localizedCaseInsensitiveContains(mac.id.uuidString) }
        #expect(mine.count == 3 && mine.last?.contains("dropped=1") == true)
        mac.nodeKey = "nodekey:mac5"
        let other = try rig.dial(mac, whois: FakeTailnet.who(key: "nodekey:mac5", user: 8))
        try await other.until { other.closed != nil }
        #expect(other.closed == "bye proof")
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
                try? Sockets.writeAll(fd, Data([0]))
            }
        }
        #expect(answered == 3)
    }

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

    @Test func aSlowPhoneGetsInWithinItsMinute() async throws {
        let rig = try await NetRig.make()
        defer { rig.finish() }
        let phone = Device("phone", kind: .phone)
        try rig.allow(phone)
        let limits = HandClock()
        let tailnet = FakeTailnet(status: FakeTailnet.status(.running, ips: ["127.0.0.1"]))
        tailnet.state.withLock { $0.whois["127.0.0.1"] = FakeTailnet.who(key: phone.nodeKey) }
        let net = HostNet(host: rig.rig.host, identity: rig.identity, port: 0, limiter: PreAuthLimiter(clock: { limits.now }))
        net.join(tailnet)
        await net.settled()
        defer { net.stop() }
        let port = try #require(net.listenerPort)
        func slow() async throws -> Bool {
            let fd = try Sockets.connectTCP(try #require(IPAddress("127.0.0.1")), port: port)
            defer { Sockets.closeFD(fd) }
            Sockets.setNonBlocking(fd)
            var challenged = false
            let end = ContinuousClock.now + .seconds(5)
            while ContinuousClock.now < end {
                await Task.yield()
                do {
                    let bytes = try Sockets.read(fd, max: 4096)
                    if bytes.isEmpty { return challenged }
                    guard !challenged else { continue }
                    challenged = true
                    rig.clock.advance(NetSession.preAuthWindow + 1)
                    try Sockets.writeAll(fd, Data([0]))
                } catch SocketError.timedOut {
                    continue
                } catch {
                    return challenged
                }
            }
            return false
        }
        for i in 0..<3 { #expect(try await slow(), "slow \(i + 1) turned away") }
        let link = try rig.client(phone, fd: try Sockets.connectTCP(try #require(IPAddress("127.0.0.1")), port: port))
        try await link.until { link.up || link.closed != nil }
        #expect(link.up, "the phone turned away: \(link.closed ?? "")")
        link.session.close("quit")
        #expect(try await slow(), "its third slot")
        #expect(try await slow() == false, "a timeout given back twice in a minute")
        limits.advance(61)
        tailnet.state.withLock { $0.whois["127.0.0.1"] = FakeTailnet.who(key: "nodekey:stranger-\(UUID().uuidString.prefix(8))") }
        var answered = 0
        for _ in 0..<4 { if try await slow() { answered += 1 } }
        #expect(answered == 3)
    }

    @Test func oneKnownNodeCantHoldEveryHandshake() async throws {
        let rig = try await NetRig.make()
        defer { rig.finish() }
        let phone = Device("phone", kind: .phone)
        let mac = Device("mac")
        try rig.allow(phone)
        try rig.allow(mac)
        let limits = HandClock()
        let tailnet = FakeTailnet(status: FakeTailnet.status(.running, ips: ["127.0.0.1"]))
        tailnet.state.withLock { $0.whois["127.0.0.1"] = FakeTailnet.who(key: phone.nodeKey) }
        let net = HostNet(host: rig.rig.host, identity: rig.identity, port: 0, limiter: PreAuthLimiter(clock: { limits.now }))
        net.join(tailnet)
        await net.settled()
        defer { net.stop() }
        let port = try #require(net.listenerPort)
        func challenged(_ fd: Int32) async -> Bool {
            Sockets.setNonBlocking(fd)
            let end = ContinuousClock.now + .seconds(5)
            while ContinuousClock.now < end {
                await Task.yield()
                do {
                    return !(try Sockets.read(fd, max: 4096)).isEmpty
                } catch SocketError.timedOut {
                    continue
                } catch {
                    return false
                }
            }
            return false
        }
        var silent: [Int32] = []
        defer { for fd in silent { Sockets.closeFD(fd) } }
        var held = 0
        for _ in 0..<5 {
            limits.advance(61)
            let fd = try Sockets.connectTCP(try #require(IPAddress("127.0.0.1")), port: port)
            silent.append(fd)
            if await challenged(fd) { held += 1 }
        }
        #expect(held == PreAuthLimiter.atOnce)
        #expect(net.handshaking(.tailnet) == PreAuthLimiter.atOnce)
        let (other, otherBox) = try Sockets.pair()
        silent.append(other)
        let who = FakeTailnet.who(key: phone.nodeKey)
        net.greet(otherBox, route: .tailnet, facts: HostNet.facts(who), whois: who, remote: "fd7a:115c:a1e0::9")
        #expect(await challenged(other) == false)
        let (macEnd, macBox) = try Sockets.pair()
        let link = try rig.client(mac, fd: macEnd)
        let macWho = FakeTailnet.who(key: mac.nodeKey)
        net.greet(macBox, route: .tailnet, facts: HostNet.facts(macWho), whois: macWho, remote: "100.64.0.20")
        try await link.until { link.up || link.closed != nil }
        #expect(link.up, "the Mac turned away: \(link.closed ?? "")")
        link.session.close("quit")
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
        let sshAgain = try await up(rig, mac, route: .ssh)
        for _ in 0..<50 {
            overTailnet.pump()
            await Task.yield()
        }
        #expect(overTailnet.up && sshAgain.up)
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
        let thief = Device("thief")
        let again = try rig.dialAttach(thief, grant: grant, enroll: .init(name: "x", kind: .mac, identityKey: thief.key.publicKey))
        try await again.until { again.closed != nil }
        let stolen = try rig.store.book.record(thief.id)
        #expect(again.closed == "bye grant" && stolen == nil, "\(again.closed ?? "-"), stolen \(stolen != nil)")
        var wrong = grant
        wrong.name = "laptop"
        wrong.secret = LinkProof.random(32)
        let other = Device("other")
        let forged = try rig.dialAttach(other, grant: wrong, enroll: .init(name: "x", kind: .mac, identityKey: other.key.publicKey))
        try await forged.until { forged.closed != nil }
        #expect(forged.closed == "bye grant")
        #expect(journal.audit("deny").filter { $0.contains("grant=laptop") }.count == 2)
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
        #expect(NetAttach.admits(expired, proto2: true, at: rig.clock.now))
        #expect(!NetAttach.admits(expired, proto2: false, at: rig.clock.now))
        var plain = expired
        plain.device = nil
        #expect(!NetAttach.admits(plain, proto2: true, at: rig.clock.now))
        let mine = try rig.dialAttach(mac, grant: expired, enroll: nil)
        try await mine.until { mine.types.contains("snapshot") || mine.closed != nil }
        #expect(mine.up)
        mine.session.close("quit")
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
        let net = try rig.dial(fresh, enroll: enroll)
        try await net.until { net.closed != nil }
        let wrong = try rig.dialAttach(fresh, grant: other, enroll: enroll)
        try await wrong.until { wrong.closed != nil }
        let silent = try rig.dialAttach(fresh, grant: grant, enroll: nil)
        try await silent.until { silent.closed != nil }
        #expect(net.closed == "bye unknown" && wrong.closed == "bye unknown" && silent.closed == "bye unknown")
        #expect(try rig.store.book.record(mac.id)?.identityKey == mac.key.publicKey)
        #expect(journal.audit("deny").contains { $0.contains("grant=desk") && $0.contains("rekey grant") })
        rig.clock.advance(Grant.upgradeGrace + 1)
        let stale = try #require(grants.load("laptop"))
        let late = try rig.dialAttach(fresh, grant: stale, enroll: enroll)
        try await late.until { late.closed != nil }
        #expect(try late.closed == "bye unknown" && rig.store.book.record(mac.id)?.identityKey == mac.key.publicKey)
        #expect(journal.audit("deny").contains { $0.contains("grant=laptop") && $0.contains("rekey grant") })
        let expired = try grants.allow("laptop", control: .full, socket: rig.rig.paths.socket, now: rig.clock.now)
        #expect(expired.device == mac.id && !expired.expired(at: rig.clock.now))
        let rekeyed = try rig.dialAttach(fresh, grant: expired, enroll: enroll)
        try await rekeyed.until { rekeyed.types.contains("snapshot") || rekeyed.closed != nil }
        #expect(rekeyed.up, "\(rekeyed.closed ?? "")")
        var after = try #require(try rig.store.book.record(mac.id))
        #expect(after.identityKey == fresh.key.publicKey)
        #expect(after.enclaveKey == false)
        after.identityKey = before.identityKey
        after.lastSeen = before.lastSeen
        after.enclaveKey = before.enclaveKey
        #expect(after == before)
        #expect(journal.audit("rekey").contains { $0.contains(mac.id.uuidString.lowercased()) && $0.contains("grant=laptop") && $0.contains("how=ssh") && $0.contains("old=") && $0.contains("new=") })
        rekeyed.session.close("quit")
        let said = HostRekeys.lines(rig.rig.paths, now: rig.clock.now)
        #expect(said.count == 1 && said[0].hasPrefix("\(after.name)'s key was replaced over SSH at "), "\(said)")
        #expect(HostRekeys.lines(rig.rig.paths, now: rig.clock.now.addingTimeInterval(86400 + 1)).isEmpty)
        let old = try rig.dialAttach(mac, grant: expired, enroll: nil)
        try await old.until { old.closed != nil }
        #expect(old.closed == "bye unknown")
        let plain = try rig.dialAttach(fresh, grant: expired, enroll: nil)
        try await plain.until { plain.types.contains("snapshot") || plain.closed != nil }
        #expect(plain.up)
    }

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
        let again = try grants.allow("laptop", control: .full, socket: rig.rig.paths.socket)
        #expect(again.secret != grant.secret && again.device == mac.id && again.expires == bound.expires)
        let old = try rig.dialAttach(mac, grant: again, enroll: nil)
        try await old.until { old.types.contains("snapshot") || old.closed != nil }
        #expect(old.up, "\(old.closed ?? "")")
        old.session.close("quit")
        var fresh = Device("mac")
        fresh.id = mac.id
        let enroll = NetControl.Enroll(name: "MacBook", kind: .mac, identityKey: fresh.key.publicKey)
        let rekeyed = try rig.dialAttach(fresh, grant: again, enroll: enroll)
        try await rekeyed.until { rekeyed.types.contains("snapshot") || rekeyed.closed != nil }
        #expect(rekeyed.up, "rekey on reissued grant: \(rekeyed.closed ?? "")")
        rekeyed.session.close("quit")
        #expect(try rig.store.book.record(mac.id)?.identityKey == fresh.key.publicKey)
    }

    @Test func aRekeyOnAnUnboundReissuedGrantBindsItToItsMacOnly() async throws {
        let rig = try await NetRig.make()
        defer { rig.finish() }
        let journal = Journal()
        let grants = GrantStore(rig.rig.paths.grants)
        let mac = Device("mac"), desk = Device("desk")
        _ = try await upgraded(rig, mac, grant: try grants.allow("laptop", control: .full, socket: rig.rig.paths.socket))
        let deskGrant = try grants.allow("desk", control: .full, socket: rig.rig.paths.socket)
        _ = try await upgraded(rig, desk, grant: deskGrant)
        try grants.save(Grant(name: "laptop", socket: rig.rig.paths.socket.path, secret: LinkProof.random(32), control: .full, created: 0))
        let unbound = try #require(grants.load("laptop"))
        var fresh = Device("mac")
        fresh.id = mac.id
        let enroll = NetControl.Enroll(name: "MacBook", kind: .mac, identityKey: fresh.key.publicKey)
        let net = try rig.dial(fresh, enroll: enroll)
        try await net.until { net.closed != nil }
        let others = try rig.dialAttach(fresh, grant: try #require(grants.load("desk")), enroll: enroll)
        try await others.until { others.closed != nil }
        var forger = Device("desk")
        forger.id = desk.id
        let forged = try rig.dialAttach(forger, grant: unbound, enroll: .init(name: "x", kind: .mac, identityKey: forger.key.publicKey))
        try await forged.until { forged.closed != nil }
        #expect(net.closed == "bye unknown" && others.closed == "bye unknown" && forged.closed == "bye unknown")
        #expect(try rig.store.book.record(desk.id)?.identityKey == desk.key.publicKey)
        #expect(try #require(grants.load("laptop")).device == nil)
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
        try grants.save(Grant(name: "spare", socket: rig.rig.paths.socket.path, secret: "s", control: .full, created: 0, expires: 1))
        #expect(!HostNet.rekeys(try #require(grants.load("spare")), for: UUID(), among: grants.all(), at: rig.clock.now))
        let freed = try grants.allow("desk", control: .full, socket: rig.rig.paths.socket) { _ in false }
        #expect(freed.device == nil && freed.expires == nil)
    }

    @Test func theFirstTailnetLinkOfAnUpgradedMacTakesItsNodeKey() async throws {
        let rig = try await NetRig.make()
        defer { rig.finish() }
        let grant = try GrantStore(rig.rig.paths.grants).allow("laptop", control: .full, socket: rig.rig.paths.socket)
        let mac = Device("mac")
        _ = try await upgraded(rig, mac, grant: grant)
        let wrong = try rig.dial(mac, whois: FakeTailnet.who(key: mac.nodeKey, user: 9))
        try await wrong.until { wrong.closed != nil }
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
        let tailnet = try rig.dial(mac)
        try await tailnet.until { tailnet.types.contains("snapshot") || tailnet.closed != nil }
        let call = ChatCall(id: "call-1", chatId: hc.id, command: .send(text: "hello", files: [], queued: nil, id: "m1"))
        try tailnet.send(call)
        for _ in 0..<5 { tailnet.pump() }
        tailnet.session.close("quit")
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
    var listenerPort: UInt16? { firstListener.flatMap(Sockets.localPort) }
}
