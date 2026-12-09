import Darwin
import Foundation
import Testing

import Tailnet

// macOS refuses SO_NOSIGPIPE on a socket whose peer has already gone.
@Suite("writes to a gone peer")
struct SigPipeTests {
    private static func noSigPipe(_ fd: Int32) -> Bool {
        var on: Int32 = 0
        var size = socklen_t(MemoryLayout<Int32>.size)
        return getsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &on, &size) == 0 && on != 0
    }

    @Test func acceptPassesOverAConnectionWhosePeerLeft() throws {
        let folder = try TestKit.scratch("pipe")
        defer { try? FileManager.default.removeItem(at: folder) }
        let path = folder.appendingPathComponent("n.sock").path
        let listener = try Sockets.listenUnix(path, backlog: 4)
        defer { Sockets.closeFD(listener) }
        _ = fcntl(listener, F_SETFL, fcntl(listener, F_GETFL) | O_NONBLOCK)
        Sockets.closeFD(try Sockets.connectUnix(path))
        let live = try Sockets.connectUnix(path)
        let taken = Sockets.accept(listener)
        #expect(taken >= 0)
        defer { Sockets.closeFD(taken) }
        #expect(Self.noSigPipe(taken), "the connection taken has no SO_NOSIGPIPE: its peer had gone")
        #expect(Sockets.accept(listener) < 0, "nothing else waiting")
        Sockets.closeFD(live)
        #expect(throws: SocketError.closed) { try Sockets.writeAll(taken, Data(repeating: 7, count: 1 << 16)) }
    }

    @Test func aConnectionMadeHereHasItFromTheStart() throws {
        let folder = try TestKit.scratch("pipe")
        defer { try? FileManager.default.removeItem(at: folder) }
        let path = folder.appendingPathComponent("n.sock").path
        let listener = try Sockets.listenUnix(path, backlog: 4)
        defer { Sockets.closeFD(listener) }
        let dialled = try Sockets.connectUnix(path)
        defer { Sockets.closeFD(dialled) }
        let taken = Sockets.accept(listener)
        #expect(Self.noSigPipe(dialled))
        Sockets.closeFD(taken)
        #expect(throws: SocketError.closed) { try Sockets.writeAll(dialled, Data(repeating: 7, count: 1 << 16)) }
    }
}
