import Foundation
import HostClient
import KoreNet
import LinkProtocol
import Synchronization
@testable import Tailnet
import Testing

/// Owner design 2026-12-05: "the existence of a window should be the actuator for the connection
/// request if it ever fails". A link a window (or a need) holds dials again on the backoff; one
/// only keepers hold (a kept sync, the Devices popup) stays up while it can, and once it drops
/// nothing dials it for nobody: no backoff, no parked retry, no tailnet event. A window opening,
/// or a need (a command, a sync's run, an Arsenal call, a phone's ask), dials it at once. Both
/// routes; the clock is the test's own.
@MainActor
@Suite("box links: a window dials, nobody doesn't", .serialized, .timeLimit(.minutes(1)))
struct WindowDialTests {
    /// Steps no other wait uses.
    static let backoff: [Duration] = [.seconds(3), .seconds(7)]

    func link(_ alias: String, dials: Dials, clock: VirtualClock, root: URL, router: FakeRouter? = nil) -> HostConnection {
        let connection = HostConnection(alias: alias, cache: HostCache(alias: alias, root: root.appendingPathComponent("hosts"))) {
            let (client, host) = FakeHost.pair()
            dials.hosts.append(host)
            dials.made.send(dials.hosts.count - 1)
            return client
        }
        connection.router = router ?? FakeRouter()
        connection.sleep = clock.sleep
        connection.backoff = Self.backoff
        connection.parkedRetry = .seconds(120)
        return connection
    }

    /// Lets queued work run: what would dial has had its chance.
    func settle() async { for _ in 0..<20 { await Task.yield() } }

    /// Since `from` (a count of the clock's asks), no redial wait was asked: no backoff step, no
    /// parked retry (the link's other waits, its handshake and stable marks, aren't dials).
    func noRedialAsked(_ clock: VirtualClock, since from: Int) async -> Bool {
        await settle()
        return clock.asked.dropFirst(from).allSatisfy { !Self.backoff.contains($0) && $0 != .seconds(120) }
    }

    @Test func overSSHAKeptLinkThatDropsWaitsForAWindowWhichDialsAtOnce() async throws {
        let root = netScratch()
        defer { try? FileManager.default.removeItem(at: root) }
        let clock = VirtualClock()
        let dials = Dials()
        let connection = link("kept-ssh", dials: dials, clock: clock, root: root)
        let up = links(connection)
        connection.retain(.keep)
        await welcome112(await dials.next())
        #expect(await up.next())
        #expect(!connection.wanted && !connection.waitsForNeed)
        // It drops with no window: nothing waits to dial it, ever.
        let before = clock.asked.count
        dials.hosts[0].close()
        #expect(await up.next() == false)
        #expect(connection.waitsForNeed && connection.phase == .offline && connection.trying == nil)
        #expect(await noRedialAsked(clock, since: before))
        clock.advance(.seconds(3600))
        connection.peerOnline()
        connection.probe("wake")
        await settle()
        #expect(dials.hosts.count == 1 && !connection.dialing)
        // A window opens: it dials at once (no wait first), as a fresh connect.
        let asked = clock.asked.count
        connection.retain(.window)
        #expect(connection.phase == .connecting && !connection.waitsForNeed && connection.dialing)
        await welcome112(await dials.next())
        #expect(await up.next())
        #expect(await noRedialAsked(clock, since: asked))
        connection.release(.window)
        connection.release(.keep)
    }

    @Test func overKoreNetAKeptLinkThatDropsWaitsForAWindowWhichDialsAtOnce() async throws {
        let root = netScratch()
        defer { try? FileManager.default.removeItem(at: root) }
        let (box, mac, book) = try pairedBox(root)
        let clock = VirtualClock()
        let router = FakeRouter()
        router.make = { netTransport(to: box, mac: mac, book: book) }
        let dials = Dials()
        let connection = link("kept-net", dials: dials, clock: clock, root: root, router: router)
        let up = links(connection)
        connection.retain(.keep)
        #expect(await up.next())
        #expect(connection.route == .net && box.count == 1)
        // The tailnet link goes: no KoreNet dial, no SSH dial, and the box coming online on the
        // tailnet isn't a reason to dial it for nobody.
        let before = clock.asked.count
        box.cut(0)
        #expect(await up.next() == false)
        #expect(connection.waitsForNeed)
        #expect(await noRedialAsked(clock, since: before))
        connection.peerOnline()
        clock.advance(.seconds(3600))
        await settle()
        #expect(box.count == 1 && dials.hosts.isEmpty && router.asked == 1)
        // A window opens: KoreNet dials at once.
        connection.retain(.window)
        #expect(await up.next())
        #expect(connection.route == .net && box.count == 2 && dials.hosts.isEmpty)
        connection.release(.window)
        connection.release(.keep)
    }

    /// The last window closing stops the backoff; a need (a command) dials at once.
    @Test func theLastWindowClosingStopsTheTryingAndACommandDials() async throws {
        let root = netScratch()
        defer { try? FileManager.default.removeItem(at: root) }
        let clock = VirtualClock()
        let dials = Dials()
        let connection = link("closing", dials: dials, clock: clock, root: root)
        connection.retain(.keep)
        connection.retain(.window)
        // The box doesn't answer: the window's backoff waits.
        (await dials.next()).close()
        #expect(await clock.pending(Self.backoff[0]))
        #expect(connection.wanted && !connection.waitsForNeed)
        connection.release(.window)
        #expect(connection.waitsForNeed)
        // Its backoff wait was called off (nothing else waits on a link that never came up).
        #expect(await until { clock.waiting == 0 })
        clock.advance(.seconds(3600))
        await settle()
        #expect(dials.hosts.count == 1)
        // A command needs the box: it dials now.
        let asked = Task { await connection.command { HostWire.foldersList(id: $0) } }
        let host = await dials.next()
        #expect(dials.hosts.count == 2 && !connection.waitsForNeed)
        await welcome112(host)
        let sent = await host.take("cmd")
        #expect((sent["cmd"] as? [String: Any])?["type"] as? String == "folders.list")
        connection.release(.keep)
        _ = await asked.value
    }

    /// A need while a window's backoff waits skips the wait; released, the window keeps trying.
    @Test func aNeedSkipsTheWaitAndTheWindowKeepsTrying() async throws {
        let root = netScratch()
        defer { try? FileManager.default.removeItem(at: root) }
        let clock = VirtualClock()
        let dials = Dials()
        let connection = link("needed", dials: dials, clock: clock, root: root)
        connection.retain(.window)
        (await dials.next()).close()
        #expect(await clock.pending(Self.backoff[0]))
        connection.retain(.need)
        (await dials.next()).close()
        #expect(dials.hosts.count == 2)
        connection.release(.need)
        // Still the window's: on the backoff, from its first step.
        #expect(await clock.pending(Self.backoff[0]))
        clock.advance(Self.backoff[0])
        _ = await dials.next()
        #expect(dials.hosts.count == 3 && !connection.waitsForNeed)
        connection.release(.window)
    }

    /// A window opening tells KoreNet (its helper, waiting to start again, starts now).
    @Test func aWindowOpeningIsTold() async throws {
        let root = netScratch()
        defer { try? FileManager.default.removeItem(at: root) }
        let dials = Dials()
        let connection = link("told", dials: dials, clock: VirtualClock(), root: root)
        var told: [String] = []
        let before = HostConnection.windowOpened
        HostConnection.windowOpened = { told.append($0.alias) }
        defer { HostConnection.windowOpened = before }
        connection.retain(.keep)
        connection.retain(.need)
        #expect(told.isEmpty)
        connection.retain(.window)
        #expect(told == ["told"])
        connection.release(.window)
        connection.release(.need)
        connection.release(.keep)
    }

    /// Devices: a box whose link went with no window says so, whatever its last listing said.
    @Test func devicesSayOfflineReconnectsWhenOpened() {
        var box = BoxFacts(key: "mybox", name: "mybox")
        box.listed = .ready
        box.entry = NodeDirectory.Entry(device: UUID(), name: "mybox", ssh: "mybox", nodeKey: "nodekey:box", identityKey: Data([1]), enrolled: true)
        let net = NetFacts(on: true, state: .sidecar, status: nil)
        let row = { (box: BoxFacts) in
            DevicesPicture.make(net: net, macName: "MacBook", boxes: [box], phones: [], addUntil: nil, refusals: [], signingIn: false, nudge: false, now: Date())
                .devices[0]
        }
        #expect(row(box).status == .connected && !row(box).waitsForOpen)
        box.waitsForOpen = true
        #expect(row(box).status == .offline && row(box).waitsForOpen)
        #expect(DevicesWords.detail(row(box), now: Date()) == "offline · reconnects when opened")
        #expect(DevicesWords.waitsForOpen == "offline · reconnects when opened")
    }

    /// ssh starts off the main thread: a start that fails ends the link with why, never throws
    /// on the caller's thread.
    @Test func sshStartsOffTheMainThread() async throws {
        let transport = SSHTransport(executable: "/nonexistent/ssh", arguments: [])
        try transport.start()
        var ended: String?
        for await event in transport.events {
            if case .closed(let why) = event { ended = why }
        }
        #expect(ended?.hasPrefix("couldn't start ssh") == true)
    }
}
