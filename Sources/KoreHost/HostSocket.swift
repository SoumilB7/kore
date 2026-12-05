import Foundation
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#elseif canImport(Musl)
import Musl
#endif
import LinkProtocol
import Tailnet

#if canImport(Glibc)
private let streamType = Int32(SOCK_STREAM.rawValue)
#else
private let streamType = SOCK_STREAM
#endif

/// The Unix socket the host listens on: its folder 0700, the socket 0600, made before the
/// service says it's ready. Woken only by a connecting client.
@MainActor
package final class HostListener {
    package let path: URL
    private let fd: Int32
    private let source: DispatchSourceRead

    /// `accepted`: a connected client whose peer is this user.
    package init(path: URL, accepted: @escaping @MainActor (HostSocket) -> Void) throws {
        self.path = path
        try HostPaths.privateFolder(path.deletingLastPathComponent())
        unlink(path.path)
        let fd = socket(AF_UNIX, streamType, 0)
        guard fd >= 0 else { throw HostSocketError.failed("socket") }
        guard Self.bind(fd, path.path) == 0, chmod(path.path, 0o600) == 0, listen(fd, 8) == 0 else {
            close(fd)
            throw HostSocketError.failed("bind \(path.path)")
        }
        self.fd = fd
        source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: .main)
        source.setEventHandler {
            MainActor.assumeIsolated {
                let client = accept(fd, nil, nil)
                guard client >= 0 else { return }
                // No SO_NOSIGPIPE once its peer has gone (`Sockets.noSigPipe`): closed, not used.
                guard Self.peerIsUser(client), Sockets.noSigPipe(client) else {
                    close(client)
                    return
                }
                accepted(HostSocket(fd: client))
            }
        }
        source.resume()
    }

    package func stop() {
        let fd = fd
        source.setCancelHandler { close(fd) }
        source.cancel()
        unlink(path.path)
    }

    static func bind(_ fd: Int32, _ path: String) -> Int32 {
        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        let bytes = Array(path.utf8)
        guard bytes.count < MemoryLayout.size(ofValue: address.sun_path) else { return -1 }
        withUnsafeMutableBytes(of: &address.sun_path) { raw in
            raw.copyBytes(from: bytes)
            raw[bytes.count] = 0
        }
        return withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Glue.bind(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
        }
    }

    /// The peer's uid is this user's: getpeereid on macOS, SO_PEERCRED on Linux.
    static func peerProcess(_ fd: Int32) -> Int32 {
        #if canImport(Darwin)
        // LOCAL_PEERPID (2) at SOL_LOCAL (0).
        var pid: Int32 = 0
        var length = socklen_t(MemoryLayout<Int32>.size)
        return getsockopt(fd, 0, 2, &pid, &length) == 0 ? pid : 0
        #else
        var cred: (pid: Int32, uid: UInt32, gid: UInt32) = (0, 0, 0)
        var length = socklen_t(MemoryLayout.size(ofValue: cred))
        return getsockopt(fd, SOL_SOCKET, 17, &cred, &length) == 0 ? cred.pid : 0
        #endif
    }

    static func peerIsUser(_ fd: Int32) -> Bool {
        #if canImport(Darwin)
        var uid = uid_t(0), gid = gid_t(0)
        guard getpeereid(fd, &uid, &gid) == 0 else { return false }
        return uid == getuid()
        #else
        // struct ucred { pid_t pid; uid_t uid; gid_t gid; }, SO_PEERCRED being 17 on Linux.
        var cred: (pid: Int32, uid: UInt32, gid: UInt32) = (0, 0, 0)
        var length = socklen_t(MemoryLayout.size(ofValue: cred))
        guard getsockopt(fd, SOL_SOCKET, 17, &cred, &length) == 0 else { return false }
        return cred.uid == getuid()
        #endif
    }

    /// A client's connection to a path: what `attach` and tests use.
    package static func connect(to path: String) throws -> HostSocket {
        let fd = socket(AF_UNIX, streamType, 0)
        guard fd >= 0 else { throw HostSocketError.failed("socket") }
        // Before connecting: it can't be set once a peer that answered has gone.
        Sockets.noSigPipe(fd)
        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        let bytes = Array(path.utf8)
        guard bytes.count < MemoryLayout.size(ofValue: address.sun_path) else { throw HostSocketError.failed("path too long") }
        withUnsafeMutableBytes(of: &address.sun_path) { raw in
            raw.copyBytes(from: bytes)
            raw[bytes.count] = 0
        }
        let done = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Glue.connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
        }
        guard done == 0 else {
            close(fd)
            throw HostSocketError.failed("connect \(path)")
        }
        return HostSocket(fd: fd)
    }
}

/// The C calls whose names the types above shadow.
private enum Glue {
    static func bind(_ fd: Int32, _ address: UnsafePointer<sockaddr>, _ length: socklen_t) -> Int32 {
        #if canImport(Darwin)
        Darwin.bind(fd, address, length)
        #elseif canImport(Glibc)
        Glibc.bind(fd, address, length)
        #else
        Musl.bind(fd, address, length)
        #endif
    }

    static func connect(_ fd: Int32, _ address: UnsafePointer<sockaddr>, _ length: socklen_t) -> Int32 {
        #if canImport(Darwin)
        Darwin.connect(fd, address, length)
        #elseif canImport(Glibc)
        Glibc.connect(fd, address, length)
        #else
        Musl.connect(fd, address, length)
        #endif
    }
}

package enum HostSocketError: Error, CustomStringConvertible {
    case failed(String)
    package var description: String {
        switch self {
        case .failed(let what): "kore-host: \(what) failed (\(String(cString: strerror(errno))))"
        }
    }
}

/// What a client's link runs over: the box's Unix socket (`attach`, link 1.x frames) or a KoreNet
/// session (`HostNet`, link 2.0 frames). Whole messages in and out; `backlog` is what waits for
/// the peer, `drained` says it fell below `HostSocket.lowWater`.
@MainActor
package protocol LinkWire: AnyObject {
    var drained: (@MainActor () -> Void)? { get set }
    var backlog: Int { get }
    func start(max: Int, frame: @escaping @MainActor (Data) -> Void, ended: @escaping @MainActor () -> Void)
    @discardableResult func send(_ payload: Data) -> Bool
    func close()
}

extension LinkWire {
    package func send(_ message: LinkMessage) {
        guard let data = try? message.encoded() else { return }
        send(data)
    }
}

extension HostSocket: LinkWire {}

/// One connected socket: whole frames in, whole frames out. Reads are woken by the socket;
/// writes never block: what the peer hasn't taken yet waits in this socket's own queue, drained
/// as the peer reads. A peer that falls `outboundCap` behind is dropped (a client catches up by
/// seq when it's back). Nothing runs while it's quiet.
@MainActor
package final class HostSocket {
    package let fd: Int32
    /// The process at the other end when it connected (a Unix socket's peer), 0 when unknown.
    package let peerPid: Int32
    /// What `fd` is open on: a number something else closed and the system gave out again is
    /// never read or written as this socket (a blocking read there would hold the main thread).
    private let identity: Sockets.Identity?
    private var source: DispatchSourceRead?
    private var writer: DispatchSourceWrite?
    private var buffer = Data()
    /// Bytes written but not yet taken by the peer.
    private var pending = Data()
    private var ended: (@MainActor () -> Void)?
    private(set) var closed = false
    /// The queue drained below `lowWater`: a client paging a catch-up sends its next part.
    package var drained: (@MainActor () -> Void)?
    private let cue = DrainCue()

    package static let outboundCap = 8 * 1024 * 1024
    package static let lowWater = 256 * 1024

    init(fd: Int32) {
        self.fd = fd
        identity = Sockets.identity(fd)
        peerPid = HostListener.peerProcess(fd)
        _ = fcntl(fd, F_SETFL, fcntl(fd, F_GETFL) | O_NONBLOCK)
        #if canImport(Darwin)
        var on: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
        #endif
    }

    /// Bytes waiting for the peer.
    package var backlog: Int { pending.count }

    /// `frame`: each whole frame read (at most `max`); `ended`: the peer went, sent too much, or
    /// fell too far behind.
    package func start(max: Int, frame: @escaping @MainActor (Data) -> Void, ended: @escaping @MainActor () -> Void) {
        self.ended = ended
        // Its source watches a copy of the descriptor, closed by its cancel handler: the socket's
        // own closes at once (`close`), and a new connection given that number is never the one
        // this source still watches while its cancel is under way.
        let watched = dup(fd)
        guard watched >= 0 else { return end() }
        let source = DispatchSource.makeReadSource(fileDescriptor: watched, queue: .main)
        source.setCancelHandler { _ = Glue2.close(watched) }
        source.setEventHandler { [weak self] in
            MainActor.assumeIsolated {
                // A read queued as it closed: its number may be another socket's by now.
                guard let self, !self.closed else { return }
                guard self.ours else { return self.lost() }
                var chunk = [UInt8](repeating: 0, count: 64 * 1024)
                let count = read(self.fd, &chunk, chunk.count)
                if count < 0, errno == EAGAIN || errno == EWOULDBLOCK || errno == EINTR { return }
                guard count > 0 else { return self.end() }
                self.buffer.append(contentsOf: chunk[0..<count])
                do {
                    for payload in try LinkFrame.take(&self.buffer, max: max) {
                        guard !self.closed else { return }
                        frame(payload)
                    }
                } catch {
                    self.end()
                }
            }
        }
        self.source = source
        source.resume()
    }

    /// Queues one frame; false once the socket is gone.
    @discardableResult
    package func send(_ payload: Data) -> Bool {
        guard !closed else { return false }
        pending.append(LinkFrame.frame(payload))
        flush()
        guard pending.count <= Self.outboundCap else {
            end()
            return false
        }
        cue.sent(backlog: pending.count) { [weak self] in
            guard let self, !self.closed else { return }
            self.drained?()
        }
        return !closed
    }

    /// Writes what the peer takes now; the rest waits for it to be writable again.
    private func flush() {
        guard closed || pending.isEmpty || ours else { return lost() }
        while !pending.isEmpty, !closed {
            let written = pending.withUnsafeBytes { raw in write(fd, raw.baseAddress!, raw.count) }
            if written > 0 {
                pending.dropFront(written)
                continue
            }
            if written < 0, errno == EINTR { continue }
            if written < 0, errno == EAGAIN || errno == EWOULDBLOCK { break }
            return end()
        }
        if pending.isEmpty {
            writer?.cancel()
            writer = nil
        } else if writer == nil {
            let watched = dup(fd)
            guard watched >= 0 else { return end() }
            let writer = DispatchSource.makeWriteSource(fileDescriptor: watched, queue: .main)
            writer.setCancelHandler { _ = Glue2.close(watched) }
            writer.setEventHandler { [weak self] in
                MainActor.assumeIsolated {
                    guard let self, !self.closed else { return }
                    self.flush()
                    guard !self.closed, self.pending.count < Self.lowWater else { return }
                    self.cue.said()
                    self.drained?()
                }
            }
            self.writer = writer
            writer.resume()
        }
    }

    /// This side is done: what's queued (its `bye`) still goes, and the client reads to its end
    /// (`SocketEnd`), while nothing more reaches the link.
    package func close() { close(ending: true) }

    private func close(ending: Bool) {
        guard !closed else { return }
        closed = true
        source?.cancel()
        source = nil
        writer?.cancel()
        writer = nil
        let owed = pending
        pending = Data()
        // A number no longer this socket's is someone else's to close.
        guard ours else { return }
        if ending { SocketEnd.start(copying: fd, owed: owed) }
        _ = Glue2.close(fd)
    }

    private var ours: Bool { identity != nil && Sockets.identity(fd) == identity }

    /// Its descriptor was closed under it (somewhere else): it ends without touching it again.
    private func lost() {
        guard !closed else { return }
        HostJournal.note("socket fd lost", [:])
        closed = true
        source?.cancel()
        source = nil
        writer?.cancel()
        writer = nil
        pending = Data()
        ended?()
    }

    /// The peer went, sent too much, or fell too far behind: closed now.
    private func end() {
        guard !closed else { return }
        close(ending: false)
        ended?()
    }
}

private enum Glue2 {
    static func close(_ fd: Int32) -> Int32 {
        #if canImport(Darwin)
        Darwin.close(fd)
        #elseif canImport(Glibc)
        Glibc.close(fd)
        #else
        Musl.close(fd)
        #endif
    }
}
