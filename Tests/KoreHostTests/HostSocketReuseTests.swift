import Foundation
import Tailnet
import Testing

@testable import KoreHost
@testable import LinkProtocol

@MainActor
@Suite("host socket reuse", .serialized, .timeLimit(.minutes(1)))
struct HostSocketReuseTests {
    @Test func aClosedLinksWatchNeverTakesTheNextConnectionsBytes() async throws {
        for _ in 0..<50 {
            let (old, oldPeer) = try Sockets.pair()
            var stolen = 0
            let first = HostSocket(fd: old)
            first.start(max: 1 << 20, frame: { _ in stolen += 1 }, ended: {})
            first.close()
            Sockets.closeFD(oldPeer)
            let (next, nextPeer) = try Sockets.pair()
            var got = 0
            let second = HostSocket(fd: next)
            second.start(max: 1 << 20, frame: { _ in got += 1 }, ended: {})
            let frame = LinkFrame.frame(Data("hello".utf8))
            for _ in 0..<3 { _ = frame.withUnsafeBytes { write(nextPeer, $0.baseAddress!, $0.count) } }
            let end = ContinuousClock.now + .seconds(30)
            while got < 3, ContinuousClock.now < end { await Task.yield() }
            #expect(got == 3 && stolen == 0, "got \(got), the closed one took \(stolen)")
            second.close()
            Sockets.closeFD(nextPeer)
        }
    }

    @Test func aNumberTakenOverIsNeverReadAsTheSocket() async throws {
        let (mine, peer) = try Sockets.pair()
        var ended = false
        var frames = 0
        let socket = HostSocket(fd: mine)
        socket.start(max: 1 << 20, frame: { _ in frames += 1 }, ended: { ended = true })
        var pipe: [Int32] = [-1, -1]
        #expect(Darwin.pipe(&pipe) == 0)
        #expect(dup2(pipe[0], mine) == mine)
        #expect(write(pipe[1], "p", 1) == 1)
        let frame = LinkFrame.frame(Data("hello".utf8))
        _ = frame.withUnsafeBytes { write(peer, $0.baseAddress!, $0.count) }
        let end = ContinuousClock.now + .seconds(30)
        while !ended, ContinuousClock.now < end { await Task.yield() }
        #expect(ended && frames == 0)
        var byte: UInt8 = 0
        #expect(read(pipe[0], &byte, 1) == 1 && byte == UInt8(ascii: "p"), "the pipe's byte is still there")
        for fd in [mine, pipe[0], pipe[1], peer] { Sockets.closeFD(fd) }
    }
}
