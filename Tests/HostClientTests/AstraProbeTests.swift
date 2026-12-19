import Foundation
import HostClient
import LinkProtocol
import Testing

@MainActor
@Suite("astra: a silent box shows itself", .serialized, .timeLimit(.minutes(1)))
struct AstraProbeTests {
    func online(_ alias: String, _ clock: VirtualClock) async -> HostConnection {
        var hosts: [FakeHost] = []
        let connection = HostConnection(alias: alias, cache: HostCache(alias: alias, root: Fixture.scratch())) {
            let (client, host) = FakeHost.pair()
            hosts.append(host)
            return client
        }
        connection.sleep = clock.sleep
        connection.probeWait = .seconds(5)
        connection.retain(.window)
        _ = await until { hosts.count == 1 }
        _ = await hosts[0].handshake(windows: [], chats: [])
        _ = await until { connection.isOnline }
        return connection
    }

    @Test func bytesMovingKeepASilentBoxForSecondsNotMinutes() async throws {
        let clock = VirtualClock()
        let connection = await online("astra-f078", clock)
        defer { connection.release(.window) }
        connection.bulkMoved()
        connection.probe("test")
        for (n, wait) in [5, 10].enumerated() {
            #expect(await clock.pending(.seconds(wait)))
            connection.bulkMoved()
            clock.advance(.seconds(wait))
            #expect(await until { connection.probes == n + 2 || !connection.isOnline })
            #expect(connection.isOnline)
        }
        #expect(await clock.pending(.seconds(20)))
        connection.bulkMoved()
        clock.advance(.seconds(20))
        #expect(await until { !connection.isOnline }, "still connected after 35 s of silence while bytes moved")
        #expect(connection.probes == 3)
    }

    @Test func aNetworkChangeDuringTheOnScreenCheckGetsItsRetry() async throws {
        let clock = VirtualClock()
        let connection = await online("astra-f078b", clock)
        defer { connection.release(.window) }
        connection.onScreen("window", true)
        #expect(await clock.pending(.seconds(5)))
        connection.networkChanged()
        clock.advance(.seconds(5))
        #expect(await until { connection.probes == 2 || !connection.isOnline })
        #expect(connection.isOnline, "dropped on the first check after a network change")
        #expect(await clock.pending(.seconds(10)))
        clock.advance(.seconds(10))
        #expect(await until { !connection.isOnline })
    }
}
