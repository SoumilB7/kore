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
}
