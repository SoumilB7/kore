import Foundation
import Tailnet
import Testing

@testable import KoreHost

/// A terminal paused for a link that fell behind reads on once the link has caught up, even when
/// what caught it up was another message's own send (a chat event), not a writable event.
@MainActor
@Suite("host socket drain", .timeLimit(.minutes(1)))
struct HostSocketDrainTests {
    @Test func aSendThatEmptiesAFullQueueSaysDrained() async throws {
        let (mine, peer) = try Sockets.pair()
        let socket = HostSocket(fd: mine)
        var drained = 0
        socket.drained = { drained += 1 }
        // A flood the peer hasn't read yet: the queue is past `lowWater`, where a terminal pauses.
        socket.send(Data(repeating: 7, count: 2 * HostSocket.lowWater))
        #expect(socket.backlog >= HostSocket.lowWater)
        // The peer reads. The main queue never turns, so no writable event runs: each next small
        // message's own flush takes the queue down, until it's empty and its write watch is gone.
        _ = fcntl(peer, F_SETFL, fcntl(peer, F_GETFL) | O_NONBLOCK)
        var chunk = [UInt8](repeating: 0, count: 64 * 1024)
        while socket.backlog > 0 {
            while read(peer, &chunk, chunk.count) > 0 {}
            socket.send(Data("event".utf8))
        }
        // Before: nothing was left to say it, and the paused terminal waited for good.
        let end = ContinuousClock.now + .seconds(5)
        while drained == 0, ContinuousClock.now < end { await Task.yield() }
        #expect(drained == 1)
        socket.close()
        Sockets.closeFD(peer)
    }
}
