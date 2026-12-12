import Foundation
import Synchronization
import HostClient
import LinkProtocol
import Testing

@MainActor
@Suite(.serialized)
struct ReconnectBackoffTests {
    final class Dials { var hosts: [FakeHost] = [] }

    func connection(_ dials: Dials, _ clock: VirtualClock, stable: Duration) -> HostConnection {
        let connection = HostConnection(alias: "mybox", cache: HostCache(alias: "mybox", root: Fixture.scratch())) {
            let (client, host) = FakeHost.pair()
            dials.hosts.append(host)
            return client
        }
        connection.backoff = [.milliseconds(30), .seconds(5)]
        connection.stableAfter = stable
        connection.sleep = clock.sleep
        return connection
    }

    func upThenGone(_ dials: Dials, _ connection: HostConnection, _ clock: VirtualClock, _ n: Int, up: Duration = .zero) async {
        #expect(await until(30) { dials.hosts.count == n })
        _ = await dials.hosts[n - 1].handshake(windows: [], chats: [])
        #expect(await until(30) { connection.isOnline })
        if up > .zero {
            await clock.pending(connection.stableAfter)
            clock.advance(up)
        }
        dials.hosts[n - 1].close()
        #expect(await until(30) { connection.phase == .offline })
    }

    @Test func aLinkThatDiesAtOnceKeepsBackingOff() async throws {
        let dials = Dials()
        let clock = VirtualClock()
        let connection = connection(dials, clock, stable: .seconds(30))
        connection.retain()
        await upThenGone(dials, connection, clock, 1)
        await clock.pending(.milliseconds(30))
        clock.advance(.milliseconds(30))
        await upThenGone(dials, connection, clock, 2)
        await clock.pending(.seconds(5))
        #expect(clock.asked.filter { $0 == .milliseconds(30) || $0 == .seconds(5) } == [.milliseconds(30), .seconds(5)])
        clock.advance(.seconds(4))
        #expect(dials.hosts.count == 2)
        connection.release()
    }

    @Test func anUnreachableBoxStopsDiallingAfterTheLongestWaitsUntilAnEvent() async throws {
        let dials = Dials()
        let connection = HostConnection(alias: "mybox", cache: HostCache(alias: "mybox", root: Fixture.scratch())) {
            let (client, host) = FakeHost.pair()
            dials.hosts.append(host)
            host.close()
            return client
        }
        connection.backoff = [.milliseconds(5), .milliseconds(10)]
        connection.retain()
        let tries = 2 + HostConnection.triesAtLongest
        #expect(await until { connection.parked })
        #expect(dials.hosts.count == tries)
        try await Task.sleep(for: .milliseconds(60))
        #expect(dials.hosts.count == tries)
        connection.probe("wake")
        #expect(await until { dials.hosts.count == tries + 1 })
        connection.release()
    }

    @Test func aParkedLinkIsTriedAgainByItself() async throws {
        let dials = Dials()
        let clock = VirtualClock()
        let connection = HostConnection(alias: "mybox", cache: HostCache(alias: "mybox", root: Fixture.scratch())) {
            let (client, host) = FakeHost.pair()
            dials.hosts.append(host)
            host.close()
            return client
        }
        connection.backoff = [.seconds(3), .seconds(7)]
        connection.parkedRetry = .seconds(120)
        connection.sleep = clock.sleep
        connection.retain()
        for wait in [3] + Array(repeating: 7, count: HostConnection.triesAtLongest) {
            #expect(await clock.pending(.seconds(wait)))
            clock.advance(.seconds(wait))
        }
        let tries = 2 + HostConnection.triesAtLongest
        #expect(await clock.pending(connection.parkedRetry))
        #expect(connection.parked && connection.gaveUp && dials.hosts.count == tries)
        for retry in 1...2 {
            let changed = Mutex(false)
            withObservationTracking { _ = connection.gaveUp } onChange: { changed.withLock { $0 = true } }
            clock.advance(connection.parkedRetry)
            #expect(await until { dials.hosts.count == tries + retry })
            #expect(await clock.pending(connection.parkedRetry))
            #expect(!changed.withLock { $0 }, "retry \(retry) said Reconnecting")
            #expect(connection.gaveUp && connection.parked)
        }
        connection.release()
        let after = dials.hosts.count
        #expect(await until { clock.waiting == 0 }, "a released link still waits to dial")
        clock.advance(connection.parkedRetry * 5)
        #expect(dials.hosts.count == after, "a released link kept dialling")
    }

    @Test func aLinkThatStayedUpDialsAgainFromTheShortestWait() async throws {
        let dials = Dials()
        let clock = VirtualClock()
        let connection = connection(dials, clock, stable: .milliseconds(100))
        connection.retain()
        await upThenGone(dials, connection, clock, 1, up: .milliseconds(100))
        await clock.pending(.milliseconds(30))
        clock.advance(.milliseconds(30))
        await upThenGone(dials, connection, clock, 2, up: .milliseconds(300))
        await clock.pending(.milliseconds(30))
        clock.advance(.milliseconds(30))
        #expect(await until(30) { dials.hosts.count == 3 })
        #expect(clock.asked.filter { $0 == .milliseconds(30) || $0 == .seconds(5) } == [.milliseconds(30), .milliseconds(30)])
        connection.release()
    }

    @Test func aNetworkChangeStartsAfreshSoANodeUpLaterIsReachedInSeconds() async throws {
        final class Node { var up = false }
        let dials = Dials()
        let node = Node()
        let clock = VirtualClock()
        let connection = HostConnection(alias: "netback", cache: HostCache(alias: "netback", root: Fixture.scratch())) {
            let (client, host) = FakeHost.pair()
            dials.hosts.append(host)
            if !node.up { host.close() }
            return client
        }
        connection.backoff = [.seconds(1), .seconds(2), .seconds(5)]
        connection.parkedRetry = .seconds(120)
        connection.sleep = clock.sleep
        connection.retain(.window)
        let burst = 8
        for n in 1...burst {
            #expect(await until { dials.hosts.count == n && clock.waiting > 0 && !connection.dialing }, "dial \(n) failed with no wait after it")
            if n < burst { connection.networkChanged() }
        }
        let before = clock.asked.count
        connection.networkChanged()
        #expect(await until { dials.hosts.count == burst + 1 })
        #expect(await until { clock.asked.dropFirst(before).contains { $0 <= HostConnection.quickWait || $0 == connection.parkedRetry } })
        #expect(!clock.asked.dropFirst(before).contains(connection.parkedRetry), "parked after one dial on the network back")
        #expect(!connection.parked)
        node.up = true
        clock.advance(HostConnection.quickWait)
        #expect(await until { dials.hosts.count == burst + 2 })
        guard dials.hosts.count == burst + 2 else { return connection.release(.window) }
        _ = await dials.hosts.last!.handshake(windows: [], chats: [])
        #expect(await until { connection.isOnline })
        connection.release(.window)
    }

    @Test func aFlappingNetworkWithTheBoxDownDialsABoundedNumberOfTimes() async throws {
        let dials = Dials()
        let clock = VirtualClock()
        let connection = HostConnection(alias: "flapbox", cache: HostCache(alias: "flapbox", root: Fixture.scratch())) {
            let (client, host) = FakeHost.pair()
            dials.hosts.append(host)
            host.close()
            return client
        }
        connection.backoff = [.seconds(1), .seconds(2), .seconds(5), .seconds(10), .seconds(30), .seconds(60)]
        connection.parkedRetry = .seconds(120)
        connection.sleep = clock.sleep
        connection.retain(.window)
        #expect(await until { dials.hosts.count == 1 && clock.waiting > 0 })
        for _ in 0..<60 {
            connection.networkChanged()
            for _ in 0..<10 {
                clock.advance(.seconds(1))
                _ = await until(2) { clock.waiting > 0 && !connection.dialing }
            }
        }
        #expect(dials.hosts.count <= 45, "\(dials.hosts.count) dials in 10 min of flapping")
        connection.release(.window)
    }

    @Test func aBoxOnlineWhoseFirstDialIsRefusedIsTriedAgainWithinSeconds() async throws {
        final class Box { var listening = false }
        let dials = Dials()
        let box = Box()
        let clock = VirtualClock()
        let connection = HostConnection(alias: "onlinebox", cache: HostCache(alias: "onlinebox", root: Fixture.scratch())) {
            let (client, host) = FakeHost.pair()
            dials.hosts.append(host)
            if !box.listening { host.close() }
            return client
        }
        connection.backoff = [.seconds(1), .seconds(2)]
        connection.parkedRetry = .seconds(120)
        connection.sleep = clock.sleep
        connection.retain(.window)
        func parkedAfterFailures() async -> Bool {
            for _ in 0..<30 {
                if connection.parked { return true }
                _ = await until(2) { clock.waiting > 0 && !connection.dialing }
                if connection.parked { return true }
                clock.advance(.seconds(2))
            }
            return connection.parked
        }
        #expect(await parkedAfterFailures())
        connection.peerOnline()
        #expect(await parkedAfterFailures())
        let before = dials.hosts.count
        connection.peerOnline()
        #expect(await until { dials.hosts.count == before + 1 && clock.waiting > 0 && !connection.dialing })
        #expect(!connection.parked, "parked 120 s after a box-online dial was refused")
        var waited = Duration.zero
        var linked = false
        while waited < .seconds(12), !linked {
            clock.advance(.seconds(1))
            waited += .seconds(1)
            if waited == .seconds(3) { box.listening = true }
            if dials.hosts.count > before + 1, let host = dials.hosts.last, !host.closed {
                _ = await host.handshake(windows: [], chats: [])
                linked = await until { connection.isOnline }
            }
            _ = await until(1) { clock.waiting > 0 && !connection.dialing }
        }
        #expect(linked, "not linked \(waited) after the box came online")
        connection.release(.window)
    }
}
