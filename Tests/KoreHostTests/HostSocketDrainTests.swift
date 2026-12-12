import Foundation
import Tailnet
import Testing

@testable import KoreHost

@MainActor
@Suite("host socket drain", .timeLimit(.minutes(1)))
struct HostSocketDrainTests {
    @Test func aSendThatEmptiesAFullQueueSaysDrained() async throws {
        let (mine, peer) = try Sockets.pair()
        let socket = HostSocket(fd: mine)
        var drained = 0
        socket.drained = { drained += 1 }
        socket.send(Data(repeating: 7, count: 2 * HostSocket.lowWater))
        #expect(socket.backlog >= HostSocket.lowWater)
        _ = fcntl(peer, F_SETFL, fcntl(peer, F_GETFL) | O_NONBLOCK)
        var chunk = [UInt8](repeating: 0, count: 64 * 1024)
        while socket.backlog > 0 {
            while read(peer, &chunk, chunk.count) > 0 {}
            socket.send(Data("event".utf8))
        }
        let end = ContinuousClock.now + .seconds(5)
        while drained == 0, ContinuousClock.now < end { await Task.yield() }
        #expect(drained == 1)
        socket.close()
        Sockets.closeFD(peer)
    }
}
