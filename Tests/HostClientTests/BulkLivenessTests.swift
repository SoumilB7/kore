import Foundation
import HostClient
import LinkProtocol
import Testing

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
        connection.bulkMoved()
        connection.probe("test")
        #expect(await clock.pending(.seconds(5)))
        clock.advance(.seconds(5))
        #expect(await clock.pending(.seconds(10)))
        #expect(connection.isOnline && connection.probes == 2)
        connection.bulkAlive = .zero
        clock.advance(.seconds(10))
        #expect(await until { !connection.isOnline })
    }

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
        let twenties = clock.asked.filter { $0 == .seconds(20) }.count
        connection.probe("network")
        #expect(await clock.pending(.seconds(5)))
        clock.advance(.seconds(5))
        #expect(await until { connection.probes == 2 || !connection.isOnline })
        #expect(connection.isOnline, "dropped on one unanswered network probe")
        #expect(await clock.pending(.seconds(10)))
        clock.advance(.seconds(10))
        #expect(await until { connection.probes == 3 || !connection.isOnline })
        #expect(connection.isOnline && connection.probes == 3, "probes \(connection.probes)")
        #expect(await until { clock.asked.filter { $0 == .seconds(20) }.count == twenties + 1 })
        clock.advance(.seconds(20))
        #expect(await until { !connection.isOnline })
    }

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
        connection.onScreen("window", true)
        #expect(await until { hosts.count == 1 })
        _ = await hosts[0].handshake(windows: [], chats: [])
        #expect(await until { connection.isOnline })
        connection.probe("network")
        #expect(await clock.pending(.seconds(5)))
        clock.advance(.seconds(5))
        #expect(await until { connection.probes == 2 || !connection.isOnline })
        #expect(await clock.pending(.seconds(10)))
        clock.advance(.seconds(10))
        #expect(await until { !connection.isOnline }, "still linked 15 s into a dead link on screen")
        connection.onScreen("window", false)
    }
}
