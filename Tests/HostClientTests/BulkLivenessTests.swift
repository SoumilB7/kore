import Foundation
import HostClient
import LinkProtocol
import Testing

/// A box whose copies are moving bytes is alive: on a slow uplink a copy's bytes queue ahead of
/// the link's own frames and a probe's answer comes late, which is no reason to drop the link
/// (2026-12-05: "probe unanswered" mid-copy at 10:28:49, and the copies under way lost).
@MainActor
@Suite("box link under a copy", .serialized, .timeLimit(.minutes(1)))
struct BulkLivenessTests {
    @Test func aProbeUnansweredWhileBytesMoveIsAskedAgainNotDropped() async throws {
        let clock = VirtualClock()
        var hosts: [FakeHost] = []
        let connection = HostConnection(alias: "bulk-box", cache: HostCache(alias: "bulk-box", root: Fixture.scratch())) {
            let (client, host) = FakeHost.pair()
            hosts.append(host)
            return client
        }
        connection.sleep = clock.sleep
        connection.probeWait = .seconds(5)
        connection.retain(.window)
        defer { connection.release(.window) }
        #expect(await until { hosts.count == 1 })
        _ = await hosts[0].handshake(windows: [], chats: [])
        #expect(await until { connection.isOnline })
        // A copy's bytes moving; the box says nothing to the probe.
        connection.bulkMoved()
        connection.probe("test")
        #expect(await clock.pending(.seconds(5)))
        clock.advance(.seconds(5))
        // Asked again, waiting twice as long: still linked.
        #expect(await clock.pending(.seconds(10)))
        #expect(connection.isOnline && connection.probes == 2)
        // No bytes for a while: an unanswered probe ends it, as before.
        connection.bulkAlive = .zero
        clock.advance(.seconds(10))
        #expect(await until { !connection.isOnline })
    }

    /// 2026-12-08 (the owner: "even after a small bandwidth issue the connection … drops"): a
    /// network change's probe met a few seconds' silence and dropped a link the box never cut.
    /// It's asked again, each wait twice the last; only silence through all of them ends it.
    @Test func aNetworkChangesProbeUnansweredIsAskedAgainBeforeTheLinkDrops() async throws {
        let clock = VirtualClock()
        var hosts: [FakeHost] = []
        let connection = HostConnection(alias: "dip-box", cache: HostCache(alias: "dip-box", root: Fixture.scratch())) {
            let (client, host) = FakeHost.pair()
            hosts.append(host)
            return client
        }
        connection.sleep = clock.sleep
        connection.probeWait = .seconds(5)
        connection.retain(.window)
        defer { connection.release(.window) }
        #expect(await until { hosts.count == 1 })
        _ = await hosts[0].handshake(windows: [], chats: [])
        #expect(await until { connection.isOnline })
        // A dip: nothing for 5 s, then 10 s; still linked, asked each time.
        let twenties = clock.asked.filter { $0 == .seconds(20) }.count
        connection.probe("network")
        #expect(await clock.pending(.seconds(5)))
        clock.advance(.seconds(5))
        #expect(await until(5) { connection.probes == 2 || !connection.isOnline })
        #expect(connection.isOnline, "dropped on one unanswered network probe")
        #expect(await clock.pending(.seconds(10)))
        clock.advance(.seconds(10))
        #expect(await until(5) { connection.probes == 3 || !connection.isOnline })
        #expect(connection.isOnline && connection.probes == 3, "probes \(connection.probes)")
        #expect(await until(5) { clock.asked.filter { $0 == .seconds(20) }.count == twenties + 1 })
        // Silent through every ask: dead, and dropped.
        clock.advance(.seconds(20))
        #expect(await until { !connection.isOnline })
    }

    /// Edge Cases 0.3.13b (2): with a window showing the box, a network change's dead link falls
    /// back within 20 s: one re-ask (5 + 10 s), not the 35 s that blocked the on-screen check.
    @Test func onScreenANetworkChangesDeadLinkDropsWithin20s() async throws {
        let clock = VirtualClock()
        var hosts: [FakeHost] = []
        let connection = HostConnection(alias: "shown-box", cache: HostCache(alias: "shown-box", root: Fixture.scratch())) {
            let (client, host) = FakeHost.pair()
            hosts.append(host)
            return client
        }
        connection.sleep = clock.sleep
        connection.probeWait = .seconds(5)
        connection.retain(.window)
        defer { connection.release(.window) }
        // Shown before it's up: no probe of its own, the beat starts with the link.
        connection.onScreen("window", true)
        #expect(await until { hosts.count == 1 })
        _ = await hosts[0].handshake(windows: [], chats: [])
        #expect(await until { connection.isOnline })
        connection.probe("network")
        #expect(await clock.pending(.seconds(5)))
        clock.advance(.seconds(5))
        #expect(await until(5) { connection.probes == 2 || !connection.isOnline })
        #expect(await clock.pending(.seconds(10)))
        clock.advance(.seconds(10))
        #expect(await until(5) { !connection.isOnline }, "still linked 15 s into a dead link on screen")
        connection.onScreen("window", false)
    }
}
