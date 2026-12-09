import Foundation
import HostClient
import KoreCore
import KoreNet
import KoreTrust
import LinkProtocol
import Synchronization
@testable import Tailnet
import Testing
import src

final class EnvCalls: Sendable {
    let held = Mutex((installed: 0, sidecars: 0, stops: 0, upgrades: 0))
    let stopped = Feed<Int>()
}

func fakeEnv(
    _ installed: TailnetChooser.Installed, local: FakeTailnet? = nil, sidecar: FakeTailnet? = nil, box: FakeNetBox? = nil, root: URL,
    defaults: UserDefaults, calls: EnvCalls, secrets: MemorySecrets = MemorySecrets()
) -> NetEnvironment {
    NetEnvironment(
        installed: {
            calls.held.withLock { $0.installed += 1 }
            return (installed, local)
        },
        sidecar: { key in
            #expect(key.count == 32)
            calls.held.withLock { $0.sidecars += 1 }
            guard let sidecar else { throw TailnetError.sidecar("no helper") }
            return (sidecar, {
                calls.held.withLock { $0.stops += 1 }
                calls.stopped.send(1)
            })
        },
        secrets: secrets, defaults: defaults, support: root.appendingPathComponent("Kore"),
        upgradeDial: { _, _, _ in
            calls.held.withLock { $0.upgrades += 1 }
            guard let box else { throw TailnetError.sidecar("no box") }
            return (try box.accept(.ssh), {})
        },
        macName: { "MacBook" })
}

func suite(ownSignedIn: Bool = true) -> UserDefaults {
    let defaults = UserDefaults(suiteName: "kore-net-\(UUID().uuidString)")!
    if ownSignedIn { defaults.set(true, forKey: KoreNetSwitch.ownReadyKey) }
    return defaults
}

@MainActor
func welcome112(_ host: FakeHost) async {
    host.send(.challenge(nonce: "bm9uY2U="))
    _ = await host.take("hello")
    host.send(json: [
        "t": "welcome", "proto": ["major": 1, "minor": 12], "epoch": "e1", "host": ["name": "box-1", "koreVersion": "1", "kind": "box"],
        "providers": [], "policy": ["sendMaxLevel": 4, "control": "full"], "caps": ["tx", "control", "stream"],
    ])
    host.send(.snapshot(rev: 1, windows: [], chats: [], extras: nil))
}

@MainActor
final class Dials {
    var hosts: [FakeHost] = []
    let made = Feed<Int>()

    func next() async -> FakeHost { hosts[await made.next()] }
}

@MainActor
func links(_ connection: HostConnection) -> Feed<Bool> {
    let feed = Feed<Bool>()
    connection.onLink("test") { feed.send($0) }
    return feed
}

@MainActor
func netSwitch(
    _ defaults: UserDefaults, root: URL, directory: NodeDirectory? = nil, connections: @escaping @MainActor () -> [HostConnection] = { [] },
    env: @escaping () -> NetEnvironment
) -> (KoreNetSwitch, Feed<String>) {
    let switcher = KoreNetSwitch(
        defaults: defaults, directory: directory ?? NodeDirectory(defaults: defaults),
        rekeyer: NodeRekeyer(migration: NodeMigration(root: root, defaults: defaults)), global: false, connections: connections, environment: env)
    let settled = Feed<String>()
    switcher.settled = { settled.send($0) }
    return (switcher, settled)
}

@MainActor
@Suite("korenet on the Mac", .serialized, .timeLimit(.minutes(1)))
struct NetLinkTests {
    static let backoff: [Duration] = [.seconds(3), .seconds(7)]

    func link(_ alias: String, router: FakeRouter, dials: Dials, clock: VirtualClock, root: URL) -> HostConnection {
        let connection = HostConnection(alias: alias, cache: HostCache(alias: alias, root: root.appendingPathComponent("hosts"))) {
            let (client, host) = FakeHost.pair()
            dials.hosts.append(host)
            dials.made.send(dials.hosts.count - 1)
            return client
        }
        connection.router = router
        connection.sleep = clock.sleep
        connection.backoff = Self.backoff
        return connection
    }

    @Test func offCreatesNothing() async throws {
        let root = netScratch()
        defer { try? FileManager.default.removeItem(at: root) }
        let defaults = suite()
        let calls = EnvCalls()
        let secrets = MemorySecrets()
        let made = Box(0)
        let (net, _) = netSwitch(defaults, root: root) {
            made.value += 1
            return fakeEnv(.state(.running), local: FakeTailnet(), root: root, defaults: defaults, calls: calls, secrets: secrets)
        }
        net.start()
        let connection = HostConnection(alias: "off-box", cache: HostCache(alias: "off-box", root: root)) { FakeHost.pair().client }
        net.using(connection, true)
        #expect(!net.on && net.state == .off && made.value == 0 && net.made == 0 && net.env == nil && net.tailnet == nil && !net.busHeld)
        #expect(net.transport(for: connection) == nil)
        #expect(calls.held.withLock { $0 } == (0, 0, 0, 0) && secrets.reads == 0)
        #expect(defaults.object(forKey: MacIdentity.deviceKey) == nil)
        let local = FakeTailnet()
        let (on, settled) = netSwitch(defaults, root: root) { fakeEnv(.missing(.absent), sidecar: local, root: root, defaults: defaults, calls: calls) }
        on.set(true)
        await settled.next { $0 == "chose" }
        #expect(on.state == .sidecar)
        on.hold("devices", true)
        #expect(local.buses == 1)
        on.set(false)
        await calls.stopped.next()
        #expect(on.state == .off && on.tailnet == nil && on.env == nil && !on.busHeld && !defaults.bool(forKey: KoreNetSwitch.onKey))
        await local.busEnded.next()
        #expect(local.buses == 0 && calls.held.withLock { $0.stops } == 1)
    }

    @Test(arguments: [
        (TailnetChooser.Installed.state(.running), NetState.installed, 0, true),
        (.state(.starting), .installed, 0, true),
        (.state(.stopped), .sidecar, 1, true),
        (.state(.needsLogin), .sidecar, 1, true),
        (.state(.noState), .sidecar, 1, true),
        (.state(.inUseOtherUser), .sidecar, 1, true),
        (.missing(.absent), .sidecar, 1, true),
        (.missing(.appStore), .sidecar, 1, true),
        (.missing(.unreadable), .sidecar, 1, true),
    ])
    func theRouteFollowsTheTailnet(installed: TailnetChooser.Installed, state: NetState, sidecars: Int, net: Bool) async throws {
        let root = netScratch()
        defer { try? FileManager.default.removeItem(at: root) }
        let defaults = suite()
        let calls = EnvCalls()
        let directory = NodeDirectory(defaults: defaults)
        let box = FakeNetBox(root: root)
        var entry = NodeDirectory.Entry(device: box.device, name: "box-1", ssh: "route-box", nodeKey: box.nodeKey, identityKey: box.identity.publicKey)
        directory.upsert(entry)
        let json = #"{"PublicKey":"\#(box.nodeKey)","TailscaleIPs":["100.64.0.20"],"Online":true,"UserID":7,"HostName":"box-1","OS":"linux"}"#
        let peers = [try JSONDecoder().decode(TailnetStatus.Peer.self, from: Data(json.utf8))]
        let (switcher, settled) = netSwitch(defaults, root: root, directory: directory) {
            let local: FakeTailnet = if case .state(let backend) = installed { FakeTailnet(backend, peers: peers) } else { FakeTailnet(peers: peers) }
            return fakeEnv(installed, local: local, sidecar: FakeTailnet(peers: peers), root: root, defaults: defaults, calls: calls)
        }
        switcher.set(true)
        await settled.next { $0 == "chose" }
        #expect(switcher.state == state)
        #expect(calls.held.withLock { $0.sidecars } == sidecars)
        let connection = HostConnection(alias: "route-box", cache: HostCache(alias: "route-box", root: root)) { FakeHost.pair().client }
        #expect(switcher.transport(for: connection) == nil)
        entry.enrolled = true
        directory.upsert(entry)
        try switcher.book(try #require(switcher.env)).update { $0 = [box.pinned] }
        #expect((switcher.transport(for: connection) != nil) == net)
        switcher.set(false)
    }

    @Test func aStatusReadMovesTheStateWithoutTheBus() async throws {
        let root = netScratch()
        defer { try? FileManager.default.removeItem(at: root) }
        let defaults = suite()
        let local = FakeTailnet()
        let (switcher, settled) = netSwitch(defaults, root: root, directory: NodeDirectory(defaults: defaults)) {
            var env = fakeEnv(.state(.running), local: local, sidecar: FakeTailnet(), root: root, defaults: defaults, calls: EnvCalls())
            env.installed = { (.state((try? local.status())?.backendState ?? .noState), local) }
            return env
        }
        switcher.set(true)
        await settled.next { $0 == "chose" }
        #expect(switcher.state == .installed)
        local.held.withLock { $0.status.backendState = .stopped }
        switcher.readStatus()
        await settled.next { $0 == "chose" }
        #expect(switcher.state == .sidecar)
        switcher.set(false)
    }

    @Test func koreTailnetThatWontStartLeavesSSHOnly() async throws {
        let root = netScratch()
        defer { try? FileManager.default.removeItem(at: root) }
        let defaults = suite()
        let (switcher, settled) = netSwitch(defaults, root: root) { fakeEnv(.missing(.absent), root: root, defaults: defaults, calls: EnvCalls()) }
        switcher.set(true)
        await settled.next { $0 == "chose" }
        guard case .unavailable = switcher.state else { return #expect(Bool(false), "\(switcher.state)") }
        #expect(switcher.tailnet == nil)
    }

    @Test func aKoreNetDialThatFailsGoesOverSSHAtOnceAndBackoffSpansBoth() async throws {
        let root = netScratch()
        defer { try? FileManager.default.removeItem(at: root) }
        let (box, mac, book) = try pairedBox(root)
        let clock = VirtualClock()
        let router = FakeRouter()
        let netUp = Box(true)
        router.make = { netUp.value ? netTransport(to: box, mac: mac, book: book) : NetTransport(route: .tailnet) { throw TailnetError.notTailnet("box") } }
        let dials = Dials()
        let connection = link("both-box", router: router, dials: dials, clock: clock, root: root)
        let up = links(connection)
        connection.retain()
        #expect(await up.next())
        #expect(connection.route == .net && dials.hosts.isEmpty)
        netUp.value = false
        box.cut(0)
        #expect(await up.next() == false)
        await clock.pending(Self.backoff[0])
        clock.advance(Self.backoff[0])
        let ssh = await dials.next()
        #expect(await up.next() == false)
        await welcome112(ssh)
        #expect(await up.next())
        #expect(connection.route == .ssh(alias: "both-box", grant: HostConnection.defaultGrant))
        netUp.value = true
        ssh.close()
        #expect(await up.next() == false)
        await clock.pending(Self.backoff[1])
        clock.advance(Self.backoff[0])
        #expect(dials.hosts.count == 1 && box.count == 1)
        clock.advance(Self.backoff[1] - Self.backoff[0])
        #expect(await up.next())
        #expect(connection.route == .net && box.count == 2 && dials.hosts.count == 1)
        connection.release()
    }

    @Test func aFirstFailedKoreNetDialIsTriedAgainARepeatHoldsUntilARelink() async throws {
        let root = netScratch()
        defer { try? FileManager.default.removeItem(at: root) }
        let router = FakeRouter()
        router.make = { NetTransport(route: .tailnet) { throw TailnetError.notTailnet("box") } }
        let dials = Dials()
        let connection = link("held-net", router: router, dials: dials, clock: VirtualClock(), root: root)
        let up = links(connection)
        connection.retain()
        defer { connection.release() }
        await welcome112(await dials.next())
        #expect(await up.next { $0 })
        #expect(router.asked == 1)
        connection.preferNet()
        await welcome112(await dials.next())
        #expect(await up.next { $0 })
        #expect(router.asked == 2, "one failure held the next try off")
        connection.preferNet()
        #expect(router.asked == 2 && connection.isOnline, "a second failure in a row flapped the link")
        connection.relink("korenet on")
        await welcome112(await dials.next())
        #expect(await up.next { $0 })
        #expect(router.asked == 3, "a relink didn't look at KoreNet again")
    }

    @Test func statusReadsListingADeadNodeFollowTheHoldNotEachRead() async throws {
        let root = netScratch()
        defer { try? FileManager.default.removeItem(at: root) }
        let router = FakeRouter()
        router.make = { NetTransport(route: .tailnet) { throw TailnetError.notTailnet("box") } }
        let dials = Dials()
        let clock = VirtualClock()
        let connection = link("dead-node", router: router, dials: dials, clock: clock, root: root)
        var downs = 0
        connection.onLink("count") { if !$0 { downs += 1 } }
        connection.retain()
        defer { connection.release() }
        await welcome112(await dials.next())
        var welcomed = 1
        #expect(await until { connection.isOnline && connection.route != .net })
        func answerSSH() async {
            while dials.hosts.count > welcomed {
                await welcome112(dials.hosts[welcomed])
                welcomed += 1
            }
            _ = await until(1) { connection.isOnline || dials.hosts.count > welcomed }
        }
        let before = router.asked
        for _ in 0..<20 {
            connection.peerOnline()
            for _ in 0..<5 {
                await answerSSH()
                await Task.yield()
            }
            clock.advance(.seconds(3))
            await answerSSH()
        }
        let tries = router.asked - before
        #expect(tries <= 3, "\(tries) KoreNet tries in a minute of status reads")
        #expect(downs <= 3, "the SSH link went down \(downs) times")
        #expect(await until { connection.isOnline })
    }

    @Test func aKoreNetDialLetGoWhileOpeningNeverSaysHello() async throws {
        let root = netScratch()
        defer { try? FileManager.default.removeItem(at: root) }
        let (box, mac, book) = try pairedBox(root)
        let (macEnd, boxEnd) = try Sockets.pair()
        defer { Sockets.closeFD(boxEnd) }
        var server = NetSession.Server(
            local: NetLocal(device: box.device, kind: .box, nodeKey: box.nodeKey, signer: box.identity), route: .tailnet,
            peer: NetPeerFacts(nodeKey: "nodekey:mac", userId: 7), book: box.book, tickets: ResumeTickets())
        server.ownUser = 7
        let boxSession = NetSession(fd: boxEnd, role: .server(server))
        boxSession.start()
        let opening = DispatchSemaphore(value: 0)
        let transport = NetTransport(route: .tailnet) {
            opening.wait()
            let local = NetLocal(device: mac.device, kind: .mac, nodeKey: "nodekey:mac", signer: mac.signer)
            var setup = NetSession.Client(
                local: local, route: .tailnet, peer: NetPeerFacts(nodeKey: box.nodeKey, userId: 7), book: book, server: box.device, service: "link")
            setup.ownUser = 7
            return NetTransport.Opened(fd: macEnd, setup: setup)
        }
        try transport.start()
        transport.close()
        opening.signal()
        for await _ in transport.events {}
        let said = try Sockets.read(boxEnd, max: 64 << 10)
        #expect(said.isEmpty, "the let-go dial said \(said.count) bytes to the box")
        _ = boxSession
    }

    @Test func aCallSentOnTheTailnetThenDroppedIsSentOnceMoreOverSSH() async throws {
        let root = netScratch()
        defer { try? FileManager.default.removeItem(at: root) }
        let (box, mac, book) = try pairedBox(root)
        let clock = VirtualClock()
        let router = FakeRouter()
        let netUp = Box(true)
        router.make = { netUp.value ? netTransport(to: box, mac: mac, book: book) : nil }
        let dials = Dials()
        let connection = link("resend-box", router: router, dials: dials, clock: clock, root: root)
        let up = links(connection)
        let answer = Task { await connection.call("chat-1", .send(text: "hi", files: [], queued: nil, id: "m1")) }
        connection.retain()
        let first = await box.received.next { $0.type == "chat.call" }
        let id = try #require(first.id)
        netUp.value = false
        box.cut(0)
        #expect(await up.next { !$0 } == false)
        await clock.pending(Self.backoff[0])
        clock.advance(Self.backoff[0])
        let ssh = await dials.next()
        await welcome112(ssh)
        let again = await ssh.take("chat.call")
        #expect(again["id"] as? String == id)
        ssh.send(json: ["t": "result", "id": id, "ok": true])
        let result = await answer.value
        #expect(result.ok && result.id == id)
        #expect(box.sent("chat.call").count == 1 && ssh.pending.filter { $0["t"] as? String == "chat.call" }.isEmpty)
        connection.release()
    }

    @Test func aReplacedFromBeforeThisMacsOwnNewerSessionDialsAgain() async throws {
        let root = netScratch()
        defer { try? FileManager.default.removeItem(at: root) }
        let dials = Dials()
        let connection = link("stale-box", router: FakeRouter(), dials: dials, clock: VirtualClock(), root: root)
        let up = links(connection)
        connection.retain()
        let first = await dials.next()
        await welcome112(first)
        #expect(await up.next())
        connection.ownRouteCameUp()
        first.send(.bye(.replaced))
        let second = await dials.next()
        #expect(connection.phase != .refused(.replaced))
        await welcome112(second)
        #expect(await up.next { $0 })
        second.send(.bye(.replaced))
        await second.ended.next()
        #expect(connection.phase == .refused(.replaced) && dials.hosts.count == 2)
        connection.release()
    }

    @Test func wakeProbesAndASilentLinkDrops() async throws {
        let root = netScratch()
        defer { try? FileManager.default.removeItem(at: root) }
        let (box, mac, book) = try pairedBox(root)
        let clock = VirtualClock()
        let router = FakeRouter()
        router.make = { netTransport(to: box, mac: mac, book: book) }
        let connection = link("wake-box", router: router, dials: Dials(), clock: clock, root: root)
        let up = links(connection)
        connection.retain()
        #expect(await up.next())
        let center = NotificationCenter()
        let woke = Notification.Name("wake-test")
        let wake = LinkWake(center: center, name: woke) { connection.probe($0) }
        center.post(name: woke, object: nil)
        let probe = await box.received.next { $0.command == "folders.list" }
        box.reply(0, json: ["t": "result", "id": try #require(probe.id), "ok": true])
        await clock.gaveUp(connection.probeWait)
        #expect(connection.isOnline)
        center.post(name: woke, object: nil)
        _ = await box.received.next { $0.command == "folders.list" }
        await clock.pending(connection.probeWait)
        clock.advance(connection.probeWait)
        #expect(await up.next() == false)
        #expect(connection.probes == 2)
        _ = wake
        connection.release()
    }

    @Test func aCommandUnansweredForTenSecondsProbes() async throws {
        let root = netScratch()
        defer { try? FileManager.default.removeItem(at: root) }
        let (box, mac, book) = try pairedBox(root)
        let clock = VirtualClock()
        let router = FakeRouter()
        router.make = { netTransport(to: box, mac: mac, book: book) }
        let connection = link("quiet-box", router: router, dials: Dials(), clock: clock, root: root)
        let up = links(connection)
        connection.retain()
        #expect(await up.next())
        let asked = Task { await connection.command { HostWire.command(id: $0, type: "git.status", [:]) } }
        _ = await box.received.next { $0.command == "git.status" }
        await clock.pending(connection.unansweredAfter)
        clock.advance(connection.unansweredAfter - .seconds(1))
        #expect(connection.probes == 0)
        clock.advance(.seconds(1))
        _ = await box.received.next { $0.command == "folders.list" }
        #expect(connection.probes == 1)
        connection.release()
        _ = await asked.value
    }

    @Test func anOnScreenBeatAsksOnlyABoxThatSaidNothing() async throws {
        let root = netScratch()
        defer { try? FileManager.default.removeItem(at: root) }
        let (box, mac, book) = try pairedBox(root)
        let clock = VirtualClock()
        let router = FakeRouter()
        router.make = { netTransport(to: box, mac: mac, book: book) }
        let connection = link("beat-box", router: router, dials: Dials(), clock: clock, root: root)
        let up = links(connection)
        connection.retain()
        #expect(await up.next())
        let folders: [[String: Any]] = (0..<6).map { ["windowId": "w_\($0)", "path": "/home/me/project-\($0)"] }
        func answer(_ ask: Got) throws {
            box.reply(0, json: ["t": "result", "ok": true, "id": try #require(ask.id), "folders": folders])
        }
        func asked() -> Int { box.commands("folders.list").count }
        let askBytes = HostWire.foldersList(id: "p10").count
        let answerBytes = try JSONSerialization.data(withJSONObject: ["t": "result", "ok": true, "id": "p10", "folders": folders]).count
        connection.onScreen("w", true)
        try answer(await box.received.next { $0.command == "folders.list" })
        await clock.gaveUp(connection.probeWait)
        for i in 0..<10 {
            let heard = connection.heardCount
            box.reply(0, json: ["t": "beat.test", "n": i])
            #expect(await until { connection.heardCount > heard })
            #expect(await clock.pending(connection.onScreenCheck))
            clock.advance(connection.onScreenCheck)
        }
        #expect(await clock.pending(connection.onScreenCheck))
        #expect(asked() == 1 && connection.probes == 1, "\(asked() - 1) checks (\((asked() - 1) * (askBytes + answerBytes)) bytes) while the box talked")
        for n in 2...3 {
            clock.advance(connection.onScreenCheck)
            try answer(await box.received.next { $0.command == "folders.list" })
            await clock.gaveUp(connection.onScreenWait)
            #expect(await clock.pending(connection.onScreenCheck))
            #expect(asked() == n)
        }
        #expect(connection.isOnline)
        connection.release()
    }

    @Test func aPeerComingOnlineRedialsAtOnceAndTheBusIsHeldOnlyWhileInUse() async throws {
        let root = netScratch()
        defer { try? FileManager.default.removeItem(at: root) }
        let defaults = suite()
        let local = FakeTailnet()
        let directory = NodeDirectory(defaults: defaults)
        directory.upsert(.init(device: UUID(), name: "box-1", ssh: "peer-box", nodeKey: "nodekey:peer", identityKey: Data([1])))
        let clock = VirtualClock()
        let dials = Dials()
        let mine = Box<[HostConnection]>([])
        let (switcher, settled) = netSwitch(defaults, root: root, directory: directory, connections: { mine.value }) {
            fakeEnv(.state(.running), local: local, root: root, defaults: defaults, calls: EnvCalls())
        }
        switcher.set(true)
        await settled.next { $0 == "chose" }
        #expect(switcher.state == .installed && local.buses == 0)
        let connection = link("peer-box", router: FakeRouter(), dials: dials, clock: clock, root: root)
        connection.router = switcher
        mine.value = [connection]
        let up = links(connection)
        connection.retain()
        #expect(local.buses == 1)
        let first = await dials.next()
        await welcome112(first)
        #expect(await up.next())
        first.close()
        #expect(await up.next() == false)
        await clock.pending(Self.backoff[0])
        local.push(.peer(nodeID: 1, key: "nodekey:other", online: true))
        local.push(.peer(nodeID: 2, key: "nodekey:peer", online: true))
        _ = await dials.next()
        #expect(dials.hosts.count == 2)
        connection.release()
        await local.busEnded.next()
        #expect(local.buses == 0 && !switcher.busHeld)
        switcher.set(false)
    }

    @Test func theTailnetRunningRedialsAWaitingLinkWhateverWasKnownBefore() async throws {
        let root = netScratch()
        defer { try? FileManager.default.removeItem(at: root) }
        let defaults = suite()
        let local = FakeTailnet()
        let directory = NodeDirectory(defaults: defaults)
        directory.upsert(.init(device: UUID(), name: "box-1", ssh: "peer-box", nodeKey: "nodekey:peer", identityKey: Data([1])))
        let clock = VirtualClock()
        let dials = Dials()
        let mine = Box<[HostConnection]>([])
        let (switcher, settled) = netSwitch(defaults, root: root, directory: directory, connections: { mine.value }) {
            fakeEnv(.state(.running), local: local, root: root, defaults: defaults, calls: EnvCalls())
        }
        switcher.set(true)
        await settled.next { $0 == "chose" }
        let connection = link("peer-box", router: FakeRouter(), dials: dials, clock: clock, root: root)
        connection.router = switcher
        mine.value = [connection]
        let up = links(connection)
        connection.retain()
        let first = await dials.next()
        await welcome112(first)
        #expect(await up.next())
        first.close()
        #expect(await up.next() == false)
        await clock.pending(Self.backoff[0])
        local.push(.state(.running))
        #expect(await until { dials.hosts.count == 2 }, "Running didn't redial the waiting link")
        guard dials.hosts.count == 2 else { return connection.release() }
        dials.hosts[1].close()
        await clock.pending(Self.backoff[0])
        var running = local.held.withLock { $0.status }
        running.backendState = .running
        local.push(.status(running))
        #expect(await until { dials.hosts.count == 3 }, "a Running status didn't redial the waiting link")
        connection.release()
        switcher.set(false)
    }

    @Test func theBoxsNodeComingAfterRunningRedialsAWaitingLink() async throws {
        let root = netScratch()
        defer { try? FileManager.default.removeItem(at: root) }
        let defaults = suite()
        let secrets = MemorySecrets()
        let identity = try MacIdentity.loadOrCreate(secrets: secrets, defaults: defaults)
        let box = FakeNetBox(root: root)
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
        connection.sleep = VirtualClock().sleep
        let (switcher, settled) = netSwitch(defaults, root: root, directory: directory, connections: { [connection] }) {
            fakeEnv(.missing(.absent), sidecar: own, box: box, root: root, defaults: defaults, calls: EnvCalls(), secrets: secrets)
        }
        connection.router = switcher
        switcher.set(true)
        #expect(await arrives(settled) { $0 == "chose" })
        connection.retain()
        #expect(await holds { connection.isOnline && connection.route == .net })
        #expect(switcher.state == .sidecar)
        switcher.set(false)
        box.cut(0)
        #expect(await holds { !connection.isOnline })
        own.held.withLock { $0.status.peers = [] }
        switcher.set(true)
        #expect(await arrives(settled) { $0 == "chose" })
        #expect(await holds { switcher.status?.backendState == .running && switcher.status?.peers.isEmpty == true })
        #expect(!connection.isOnline)
        own.addBox(key: box.nodeKey)
        let line = #"{"Version":"1.104.7","ErrMessage":null,"LoginFinished":null,"State":null,"Prefs":null,"PeersChanged":[{"ID":1,"StableID":"n1","Name":"box-1.tail.ts.net.","Key":"\#(box.nodeKey)"}]}"#
        #expect(BusNotify.mayCarry(Array(line.utf8)))
        for event in try JSONDecoder().decode(BusNotify.self, from: Data(line.utf8)).events { own.push(event) }
        #expect(await holds { connection.isOnline && connection.route == .net }, "the box's node came and its link still waited")
        #expect(box.dialled == [.tailnet, .tailnet])
        connection.release()
        switcher.set(false)
    }

    @Test func aBoxsNodeBackOnlineByItsIdAloneRedialsAtOnce() async throws {
        let root = netScratch()
        defer { try? FileManager.default.removeItem(at: root) }
        let defaults = suite()
        let local = FakeTailnet()
        let peer = #"{"PublicKey":"nodekey:peer","TailscaleIPs":["100.64.0.2"],"Online":false,"UserID":7,"NodeID":12}"#
        local.held.withLock { $0.status.peers = [try! JSONDecoder().decode(TailnetStatus.Peer.self, from: Data(peer.utf8))] }
        let directory = NodeDirectory(defaults: defaults)
        directory.upsert(.init(device: UUID(), name: "box-1", ssh: "peer-box", nodeKey: "nodekey:peer", identityKey: Data([1])))
        let clock = VirtualClock()
        let dials = Dials()
        let mine = Box<[HostConnection]>([])
        let (switcher, settled) = netSwitch(defaults, root: root, directory: directory, connections: { mine.value }) {
            fakeEnv(.state(.running), local: local, root: root, defaults: defaults, calls: EnvCalls())
        }
        switcher.set(true)
        #expect(await arrives(settled) { $0 == "chose" })
        let connection = link("peer-box", router: FakeRouter(), dials: dials, clock: clock, root: root)
        connection.router = switcher
        mine.value = [connection]
        let up = links(connection)
        connection.retain()
        #expect(await holds { switcher.status?.peers.count == 1 })
        try #require(await arrives(dials.made))
        let first = try #require(dials.hosts.first)
        await welcome112(first)
        #expect(await arrives(up) { $0 })
        first.close()
        #expect(await arrives(up) { !$0 })
        await clock.pending(Self.backoff[0])
        let line = #"{"Version":"1.104.7","PeerChangedPatch":[{"NodeID":12,"Online":true}]}"#
        let events = try JSONDecoder().decode(BusNotify.self, from: Data(line.utf8)).events
        #expect(events == [.peer(nodeID: 12, key: nil, online: true)])
        for event in events { local.push(event) }
        #expect(await arrives(dials.made), "the box's node came back and its link still waited")
        #expect(switcher.status?.peers.first?.online == true)
        connection.release()
        switcher.set(false)
    }

    @Test func aTailnetStillStartingIsHeardRunningWithNothingOpen() async throws {
        let root = netScratch()
        defer { try? FileManager.default.removeItem(at: root) }
        let defaults = suite()
        let own = FakeTailnet(.starting)
        let (switcher, settled) = netSwitch(defaults, root: root) {
            fakeEnv(.missing(.absent), sidecar: own, root: root, defaults: defaults, calls: EnvCalls())
        }
        switcher.set(true)
        #expect(await arrives(settled) { $0 == "chose" })
        #expect(await holds { switcher.status?.backendState == .starting })
        #expect(own.buses == 1 && switcher.busHeld, "nothing held the bus while it started")
        own.held.withLock { $0.status.backendState = .running }
        own.push(.state(.running))
        #expect(await holds { switcher.status?.backendState == .running })
        #expect(await holds { !switcher.busHeld })
        #expect(own.buses == 0)
        switcher.set(false)
    }

    @Test func anEnrolledBoxIsReachedOverSSHWithThisMacsProofKoreNetOnOrOff() async throws {
        let root = netScratch()
        defer { try? FileManager.default.removeItem(at: root) }
        let defaults = suite()
        let secrets = MemorySecrets()
        let identity = try MacIdentity.loadOrCreate(secrets: secrets, defaults: defaults)
        let box = FakeNetBox(root: root)
        try box.allow(mac: identity.device, key: identity.signer.publicKey)
        let calls = EnvCalls()
        let env = fakeEnv(.state(.stopped), local: FakeTailnet(), box: box, root: root, defaults: defaults, calls: calls, secrets: secrets)
        try DeviceBook(url: env.support.appendingPathComponent("net/devices.json")).update { $0 = [box.pinned] }
        let directory = NodeDirectory(defaults: defaults)
        directory.upsert(.init(device: box.device, name: "box-1", ssh: "proof-box", nodeKey: box.nodeKey, identityKey: box.identity.publicKey, enrolled: true))
        let (switcher, _) = netSwitch(defaults, root: root, directory: directory) { env }
        let dials = Dials()
        let connection = link("proof-box", router: FakeRouter(), dials: dials, clock: VirtualClock(), root: root)
        connection.router = switcher
        let up = links(connection)
        connection.retain()
        #expect(await up.next())
        #expect(connection.route == .ssh(alias: "proof-box", grant: HostConnection.defaultGrant))
        #expect(box.dialled == [.ssh] && dials.hosts.isEmpty && calls.held.withLock { $0.upgrades } == 1)
        #expect(switcher.state == .off && switcher.tailnet == nil && calls.held.withLock { $0.installed } == 0)
        connection.release()
        let other = link("grant-box", router: FakeRouter(), dials: dials, clock: VirtualClock(), root: root)
        other.router = switcher
        other.retain()
        _ = await dials.next()
        other.release()
    }

    @Test func aPathChangeBetweenWorkingNetworksIsDebouncedIntoOneRedial() async throws {
        let clock = VirtualClock()
        let fired = Feed<Int>()
        let changes = PathChanges(wait: .seconds(1)) { fired.send(1) }
        changes.sleep = clock.sleep
        func path(_ satisfied: Bool, _ names: String...) -> PathChanges.Path { .init(satisfied: satisfied, interfaces: Set(names)) }
        changes.observe(path(true, "en0", "gw 192.168.1.1"))
        changes.observe(path(true, "en0", "gw 192.168.1.1"))
        #expect(clock.waiting == 0)
        changes.observe(path(true, "en0", "gw 10.0.0.1"))
        changes.observe(path(true, "en0", "gw 10.0.0.254"))
        await clock.pending(.seconds(1))
        clock.advance(.seconds(1))
        await fired.next()
        #expect(changes.fired == 1)
        changes.observe(path(true, "en7", "gw 10.0.0.254"))
        await clock.pending(.seconds(1))
        clock.advance(.seconds(1))
        await fired.next()
        changes.observe(path(false))
        changes.observe(path(false, "en0"))
        await clock.pending(.seconds(1))
        clock.advance(.seconds(1))
        await fired.next()
        #expect(changes.fired == 3)
        changes.observe(path(true, "en0", "gw 10.0.0.1"))
        await clock.pending(.seconds(1))
        clock.advance(.milliseconds(500))
        #expect(changes.fired == 3)
        clock.advance(.milliseconds(500))
        await fired.next()
        #expect(changes.fired == 4)
    }

    @Test(arguments: ["claude", "codex"])
    func usagePulledOnLinkUpIsCountedOnce(provider: String) async throws {
        let root = netScratch()
        defer { try? FileManager.default.removeItem(at: root) }
        let alias = "usage-\(provider)"
        let clock = VirtualClock()
        let dials = Dials()
        let connection = link(alias, router: FakeRouter(), dials: dials, clock: clock, root: root)
        let pulled = Feed<ForwardedRequest>()
        let old = HostConnection.usageSink
        HostConnection.usageSink = { request in if request.chat.hasPrefix(alias + "/") { pulled.send(request) } else { await old(request) } }
        defer { HostConnection.usageSink = old }
        let up = links(connection)
        connection.retain()
        let first = await dials.next()
        await welcome112(first)
        let ask = await first.take("usage.since")
        #expect(ask["cursor"] == nil)
        func line(_ n: Int, _ id: String) -> [String: Any] {
            ["n": n, "at": 1_800_000_000_000, "chat": "c1", "provider": provider, "id": id, "model": provider == "codex" ? "gpt-5" : "claude-haiku-4-5",
             "input": 100, "output": 50, "cacheRead": 10, "cacheWrite5m": 0, "cacheWrite1h": 0]
        }
        first.send(json: ["t": "usage.page", "id": try #require(ask["id"]), "lines": [line(1, "r1"), line(2, "r2")], "cursor": 2, "more": false])
        let requests = [await pulled.next(), await pulled.next()]
        let support = root.appendingPathComponent("support")
        let usage = KoreUsage(paths: UsagePaths(support: support, caches: nil, claudeProjects: root, codexSessions: root))
        var live = try #require(requests.first)
        live.units /= 2
        await usage.forwarded(live)
        for request in requests { await usage.forwarded(request) }
        let kept = try JSONDecoder().decode([ForwardedRequest].self, from: Data(contentsOf: support.appendingPathComponent("forwarded.json")))
        #expect(kept.count == 2 && Set(kept.map(\.chat)) == [alias + "/c1"] && kept.allSatisfy { $0.units > 0 && $0.cli == provider })
        #expect(await up.next())
        first.close()
        #expect(await up.next() == false)
        await clock.pending(Self.backoff[0])
        clock.advance(Self.backoff[0])
        let second = await dials.next()
        await welcome112(second)
        let next = await second.take("usage.since")
        #expect(next["cursor"] as? Int == 2)
        connection.release()
    }
}
