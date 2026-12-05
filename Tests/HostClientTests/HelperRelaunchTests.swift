import Foundation
import HostClient
import Synchronization
import Tailnet
import Testing

/// Kore's own `kore-tailnet` ended by itself while KoreNet was on (2026-12-04: a SIGTERM; Kore
/// 0.3.11 never started it again, so no phone reached the Mac and a box's link went SSH →
/// KoreNet → SSH every 30 s). Started again on a virtual clock, said in Devices when it keeps
/// stopping, and no link moves to KoreNet while it's gone.
@MainActor
@Suite("korenet: Kore's own helper ends by itself", .serialized, .timeLimit(.minutes(1)))
struct HelperRelaunchTests {
    /// The switch's waits as asked, run when the test says.
    @MainActor
    final class Waits {
        var asked: [(seconds: TimeInterval, work: @MainActor () -> Void)] = []
        var last: TimeInterval? { asked.last?.seconds }

        /// Runs the last wait of `seconds` asked for.
        func run(_ seconds: TimeInterval) {
            guard let at = asked.lastIndex(where: { $0.seconds == seconds }) else {
                Issue.record("no wait of \(seconds)s")
                return
            }
            asked.remove(at: at).work()
        }
    }

    struct Rig {
        let net: KoreNetSwitch
        let settled: Feed<String>
        let exits: SidecarExits
        let calls: EnvCalls
        let waits: Waits
        let root: URL
        let own: GoneTailnet
    }

    func rig(directory: NodeDirectory? = nil, defaults: UserDefaults = suite(), peers: [TailnetStatus.Peer] = []) async -> Rig {
        let root = netScratch()
        let calls = EnvCalls()
        let exits = SidecarExits()
        let own = GoneTailnet(FakeTailnet(peers: peers))
        let (net, settled) = netSwitch(defaults, root: root, directory: directory) {
            var env = fakeEnv(.missing(.absent), sidecar: own.fake, root: root, defaults: defaults, calls: calls)
            let made = env.sidecar
            env.sidecar = { key in
                let (_, stop) = try made(key)
                return (own, stop)
            }
            env.sidecarExits = exits
            return env
        }
        let waits = Waits()
        net.schedule = { seconds, work in
            waits.asked.append((seconds, work))
            return {}
        }
        net.set(true)
        await settled.next { $0 == "chose" }
        #expect(net.state == .sidecar)
        return Rig(net: net, settled: settled, exits: exits, calls: calls, waits: waits, root: root, own: own)
    }

    /// Waits for `condition`, which no observation tells (yielding; the bound ends only a wait
    /// that never would).
    func soon(_ what: String, _ condition: () -> Bool) async {
        let end = ContinuousClock.now + .seconds(20)
        while !condition(), ContinuousClock.now < end { try? await Task.sleep(for: .milliseconds(2)) }
        #expect(condition(), "\(what)")
    }

    var sidecars: (EnvCalls) -> Int { { $0.held.withLock { $0.sidecars } } }

    @Test func anEndedHelperStartsAgainAfter1Then2Then5AndKeepsStoppingIsSaid() async throws {
        let rig = await rig()
        defer { try? FileManager.default.removeItem(at: rig.root) }
        for (end, wait) in KoreNetSwitch.helperRestartWaits.prefix(3).enumerated() {
            rig.exits.fire("signal 15")
            await rig.settled.next { $0 == "helper ended" }
            await rig.calls.stopped.next()
            #expect(rig.net.state == .choosing && rig.net.tailnet == nil)
            #expect(rig.waits.last == wait)
            #expect(rig.net.helperKeepsStopping == (end + 1 >= KoreNetSwitch.helperStopsShown))
            rig.waits.run(wait)
            await rig.settled.next { $0 == "chose" }
            #expect(rig.net.state == .sidecar && sidecars(rig.calls) == end + 2)
        }
        // Said in Devices: one line, with Restart.
        #expect(rig.net.facts.helperStops)
        let picture = DevicesPicture.make(
            net: rig.net.facts, macName: "MacBook", boxes: [], phones: [], addUntil: nil, refusals: [], signingIn: false, nudge: false, now: Date())
        #expect(picture.helperStops)
        // Up a minute: its ends start over, and the line goes.
        rig.waits.run(KoreNetSwitch.helperSteady)
        #expect(!rig.net.helperKeepsStopping)
        rig.exits.fire("exit 1")
        await rig.settled.next { $0 == "helper ended" }
        #expect(rig.waits.last == KoreNetSwitch.helperRestartWaits[0])
        rig.net.set(false)
        #expect(rig.net.state == .off)
    }

    /// The steps stop at 30 s: it's started again for as long as KoreNet is on.
    @Test func theWaitsStopGrowingAt30Seconds() async throws {
        let rig = await rig()
        defer { try? FileManager.default.removeItem(at: rig.root) }
        var seen: [TimeInterval] = []
        for _ in 0..<7 {
            rig.exits.fire("signal 9")
            await rig.settled.next { $0 == "helper ended" }
            let wait = try #require(rig.waits.last)
            seen.append(wait)
            rig.waits.run(wait)
            await rig.settled.next { $0 == "chose" }
        }
        #expect(seen == [1, 2, 5, 10, 30, 30, 30])
        rig.net.set(false)
    }

    /// Restart starts it now, its steps from the first, and the line goes.
    @Test func restartStartsItNow() async throws {
        let rig = await rig()
        defer { try? FileManager.default.removeItem(at: rig.root) }
        for wait in KoreNetSwitch.helperRestartWaits.prefix(2) {
            rig.exits.fire("signal 15")
            await rig.settled.next { $0 == "helper ended" }
            rig.waits.run(wait)
            await rig.settled.next { $0 == "chose" }
        }
        rig.exits.fire("signal 15")
        await rig.settled.next { $0 == "helper ended" }
        #expect(rig.net.helperKeepsStopping && rig.waits.last == 5)
        rig.net.restartHelper()
        #expect(!rig.net.helperKeepsStopping && rig.waits.last == 0)
        rig.waits.run(0)
        await rig.settled.next { $0 == "chose" }
        #expect(rig.net.state == .sidecar && sidecars(rig.calls) == 4)
        rig.net.set(false)
    }

    /// A box's window opening (owner 2026-12-05): a helper waiting to start again starts now, its
    /// steps kept; with none waiting it's nothing.
    @Test func aWindowOpeningStartsAWaitingHelperNow() async throws {
        let rig = await rig()
        defer { try? FileManager.default.removeItem(at: rig.root) }
        rig.net.helperNow()
        #expect(rig.waits.asked.isEmpty)
        for wait in KoreNetSwitch.helperRestartWaits.prefix(2) {
            rig.exits.fire("signal 15")
            await rig.settled.next { $0 == "helper ended" }
            rig.waits.run(wait)
            await rig.settled.next { $0 == "chose" }
        }
        rig.exits.fire("signal 15")
        await rig.settled.next { $0 == "helper ended" }
        #expect(rig.waits.last == 5)
        rig.net.helperNow()
        #expect(rig.waits.last == 0 && rig.net.helperKeepsStopping)
        rig.waits.run(0)
        await rig.settled.next { $0 == "chose" }
        #expect(rig.net.state == .sidecar && sidecars(rig.calls) == 4)
        rig.net.set(false)
    }

    /// Off, an end is nothing: no start, no wait.
    @Test func offAnEndStartsNothing() async throws {
        let rig = await rig()
        defer { try? FileManager.default.removeItem(at: rig.root) }
        rig.net.set(false)
        rig.exits.fire("signal 15")
        try await Task.sleep(for: .milliseconds(50))
        #expect(rig.waits.asked.isEmpty && rig.net.state == .off && sidecars(rig.calls) == 1)
    }

    /// No box link leaves SSH for KoreNet while the helper is gone, nor while the tailnet doesn't
    /// answer; it can once it's back.
    @Test func noLinkMovesToKoreNetWhileTheHelperIsGone() async throws {
        let defaults = suite()
        let directory = NodeDirectory(defaults: defaults)
        let root0 = netScratch()
        defer { try? FileManager.default.removeItem(at: root0) }
        let box = FakeNetBox(root: root0)
        var entry = NodeDirectory.Entry(device: box.device, name: "box-1", ssh: "gone-box", nodeKey: box.nodeKey, identityKey: box.identity.publicKey)
        entry.enrolled = true
        directory.upsert(entry)
        let json = #"{"PublicKey":"\#(box.nodeKey)","TailscaleIPs":["100.64.0.20"],"Online":true,"UserID":7,"HostName":"box-1","OS":"linux"}"#
        let peers = [try JSONDecoder().decode(TailnetStatus.Peer.self, from: Data(json.utf8))]
        let rig = await rig(directory: directory, defaults: defaults, peers: peers)
        defer { try? FileManager.default.removeItem(at: rig.root) }
        try rig.net.book(try #require(rig.net.env)).update { $0 = [box.pinned] }
        let connection = HostConnection(alias: "gone-box", cache: HostCache(alias: "gone-box", root: rig.root)) { FakeHost.pair().client }
        await Observed.until { rig.net.status?.backendState == .running }
        #expect(rig.net.canDial(connection))
        // The helper killed: nothing to move to.
        rig.exits.fire("signal 15")
        await rig.settled.next { $0 == "helper ended" }
        #expect(!rig.net.canDial(connection) && rig.net.transport(for: connection) == nil)
        rig.waits.run(1)
        await rig.settled.next { $0 == "chose" }
        await Observed.until { rig.net.status?.backendState == .running }
        #expect(rig.net.canDial(connection))
        // Not answering (its socket gone, no end heard): a read says so, and links stay on SSH.
        rig.own.gone.withLock { $0 = true }
        rig.net.readStatus()
        await soon("links held on SSH") { !rig.net.canDial(connection) }
        rig.own.gone.withLock { $0 = false }
        rig.net.readStatus()
        await soon("links may move again") { rig.net.canDial(connection) }
        rig.net.set(false)
    }
}

/// A tailnet whose helper can be gone: its questions fail as a closed socket's do.
final class GoneTailnet: Tailnet {
    let fake: FakeTailnet
    let gone = Mutex(false)

    init(_ fake: FakeTailnet) { self.fake = fake }

    private func check() throws { if gone.withLock({ $0 }) { throw TailnetError.sidecar("closed") } }
    func status() throws -> TailnetStatus { try check(); return try fake.status() }
    func whois(_ address: String) throws -> TailnetWhoIs { try check(); return try fake.whois(address) }
    func events() -> AsyncStream<TailnetEvent> { fake.events() }
    func listen(port: UInt16) throws -> [TailnetListenSocket] { try check(); return try fake.listen(port: port) }
    func dial(_ address: String, port: UInt16) throws -> Int32 { try check(); return try fake.dial(address, port: port) }
}

/// The helper's end as the system says it: told unless the end was ours.
@Suite("kore-tailnet's end")
struct HelperEndTests {
    func ended(_ script: String, planned: Bool = false) async throws -> String? {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = ["-c", script]
        let mark = NetSidecar.Planned()
        let heard = Mutex<String?>(nil)
        let done = DispatchSemaphore(value: 0)
        NetSidecar.watch(process, planned: mark, exited: { how in heard.withLock { $0 = how } })
        let told = process.terminationHandler
        process.terminationHandler = { told?($0); done.signal() }
        try process.run()
        if planned {
            _ = mark.stop()
            process.terminate()
        }
        let wait: @Sendable () -> Void = { _ = done.wait(timeout: .now() + 5) }
        await Task.detached { wait() }.value
        return heard.withLock { $0 }
    }

    @Test func killedOrFailedIsToldWithHow() async throws {
        #expect(try await ended("kill -TERM $$") == "signal 15")
        #expect(try await ended("exit 3") == "exit 3")
    }

    @Test func stoppedByUsIsNotTold() async throws {
        #expect(try await ended("sleep 5", planned: true) == nil)
    }
}
