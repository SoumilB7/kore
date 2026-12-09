import Foundation
import Synchronization
import HostClient
import LinkProtocol
import Testing

/// The reconnect waits on a box that comes up and dies again: a link that dies within seconds of
/// opening keeps backing off; only one that stayed up `stableAfter` dials again from the shortest.
/// Time is the test's own (`VirtualClock`): how long a link stayed up is what the clock was moved,
/// not how fast a busy machine ran.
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

    /// Dial `n` answers, comes up and stays up `up` on the clock, then the box goes.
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
        // The second drop waits the next step (5 s), not the first again.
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
        // The first dial, one at 5 ms, then `triesAtLongest` at 10 ms: then nothing.
        let tries = 2 + HostConnection.triesAtLongest
        #expect(await until { connection.parked })
        #expect(dials.hosts.count == tries)
        try await Task.sleep(for: .milliseconds(60))
        #expect(dials.hosts.count == tries)
        // A wake (or a network change) dials it again.
        connection.probe("wake")
        #expect(await until { dials.hosts.count == tries + 1 })
        connection.release()
    }

    /// 0.3.10b (the owner: mybox sat 1.5 h after a timed-out hello at its reboot): parked, a link
    /// still held is tried again every `parkedRetry`, never left waiting for an event alone. Those
    /// tries are quiet: the card keeps "Can't reach" through each, never flickering back to
    /// "Reconnecting" (each one cleared `gaveUp` while its dial was out once).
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
        // The first dial, one after 3 s, then `triesAtLongest` after 7 s each: parked.
        for wait in [3] + Array(repeating: 7, count: HostConnection.triesAtLongest) {
            #expect(await clock.pending(.seconds(wait)))
            clock.advance(.seconds(wait))
        }
        let tries = 2 + HostConnection.triesAtLongest
        #expect(await clock.pending(connection.parkedRetry))
        #expect(connection.parked && connection.gaveUp && dials.hosts.count == tries)
        // No event: a dial after each `parkedRetry`, and "Can't reach" holds through it.
        for retry in 1...2 {
            let changed = Mutex(false)
            withObservationTracking { _ = connection.gaveUp } onChange: { changed.withLock { $0 = true } }
            clock.advance(connection.parkedRetry)
            #expect(await until { dials.hosts.count == tries + retry })
            #expect(await clock.pending(connection.parkedRetry))
            #expect(!changed.withLock { $0 }, "retry \(retry) said Reconnecting")
            #expect(connection.gaveUp && connection.parked)
        }
        // Released: its next try is called off (nothing waits on the clock), and none comes.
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
        // Up past `stableAfter`: the wait starts again from the shortest.
        await clock.pending(.milliseconds(30))
        clock.advance(.milliseconds(30))
        #expect(await until(30) { dials.hosts.count == 3 })
        #expect(clock.asked.filter { $0 == .milliseconds(30) || $0 == .seconds(5) } == [.milliseconds(30), .milliseconds(30)])
        connection.release()
    }

    /// 2026-12-08 (the owner: "even after the wi-fi is back it takes … five to ten minutes"): the
    /// Mac woke on Wi-Fi with IPv6 only, each change of it dialled and failed, and when IPv4 came
    /// back its change bought one dial, before the tailnet node was up, then 120 s parked
    /// (`giveUpDials` used up by the flapping). A network change starts the trying afresh: the
    /// node up a moment later is reached on the backoff's first step.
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
        // The network flapping (a burst, as 12:15–12:17 that day): each change dials at once (the
        // backoff's first wait cut short), and fails; the failures before never park the next.
        let burst = 8
        for n in 1...burst {
            #expect(await until(5) { dials.hosts.count == n && clock.waiting > 0 && !connection.dialing }, "dial \(n) failed with no wait after it")
            if n < burst { connection.networkChanged() }
        }
        // IPv4 back: its change's dial fails too (the tailnet node isn't up yet), and then a quick
        // try (at most `quickWait`), not a parked 120 s.
        let before = clock.asked.count
        connection.networkChanged()
        #expect(await until(5) { dials.hosts.count == burst + 1 })
        #expect(await until(5) { clock.asked.dropFirst(before).contains { $0 <= HostConnection.quickWait || $0 == connection.parkedRetry } })
        #expect(!clock.asked.dropFirst(before).contains(connection.parkedRetry), "parked after one dial on the network back")
        #expect(!connection.parked)
        // The node comes up: the next quick try reaches it, within seconds.
        node.up = true
        clock.advance(HostConnection.quickWait)
        #expect(await until(5) { dials.hosts.count == burst + 2 })
        guard dials.hosts.count == burst + 2 else { return connection.release(.window) }
        _ = await dials.hosts.last!.handshake(windows: [], chats: [])
        #expect(await until(5) { connection.isOnline })
        connection.release(.window)
    }

    /// Edge Cases 0.3.13b (1): Wi-Fi flapping for ten minutes, the box really down. Every change
    /// reset the counters and started a minute of quick dials, so it was dialled every few seconds
    /// for as long as the flapping lasted. Now counters reset at most once per 2 min and quick dials
    /// are capped at 24 per 10 min: the normal backoff and parking take over.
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
        #expect(await until(5) { dials.hosts.count == 1 && clock.waiting > 0 })
        // A change every 10 s for 10 min; time moves a second at a time, each dial's failure in.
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

    /// Arsenal 0.3.13 (c11, 5 times): the box's node came online, its first dial was refused (its
    /// listener not up yet), and with the fresh start spent minutes before (a status read woke the
    /// parked link) the link parked 120 s on "Can't reach". A box online always gets a few short
    /// tries (2, 5, 10 s), counted in the quick dials' cap: the listener up 3 s later is reached.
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
        // Down a while: tried through the backoff (and any short tries), then parked.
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
        // A status read wakes it (the box listed online, its kore-host not listening): the fresh
        // start is spent, and it parks again.
        connection.peerOnline()
        #expect(await parkedAfterFailures())
        // The box's node comes online for real: its first dial is refused, its listener is up 3 s on.
        let before = dials.hosts.count
        connection.peerOnline()
        #expect(await until(5) { dials.hosts.count == before + 1 && clock.waiting > 0 && !connection.dialing })
        #expect(!connection.parked, "parked 120 s after a box-online dial was refused")
        var waited = Duration.zero
        var linked = false
        while waited < .seconds(12), !linked {
            clock.advance(.seconds(1))
            waited += .seconds(1)
            if waited == .seconds(3) { box.listening = true }
            if dials.hosts.count > before + 1, let host = dials.hosts.last, !host.closed {
                _ = await host.handshake(windows: [], chats: [])
                linked = await until(5) { connection.isOnline }
            }
            _ = await until(1) { clock.waiting > 0 && !connection.dialing }
        }
        #expect(linked, "not linked \(waited) after the box came online")
        connection.release(.window)
    }
}

