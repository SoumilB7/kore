import Foundation
import KoreHostSys
import KoreTrust

/// Kore's own tailnet: the `kore-tailnet` program (tsnet, Go) beside Kore.app or kore-host, used
/// when installed Tailscale is absent or signed out. It serves a Unix socket (0600, in a 0700
/// folder); each request is its own connection, and the server must be this user.
///
/// Wire (version 1), both ways: `u32 big-endian length | JSON`, at most `maxMessage` bytes. A
/// message carrying a descriptor sends it as SCM_RIGHTS with its 4 length bytes, alone in that
/// `sendmsg`. The server keeps its copy of a sent descriptor open until the client has it (macOS
/// can deliver a dead one otherwise): a dial's until the client closes that connection, a
/// listen's until the client acks it. Requests, one per connection:
/// - `{"v":1,"op":"start","key":"<base64, 32 bytes>"}` → `{"ok":true}`: the node comes up with its
///   state sealed under `key` (never argv or env). That connection is the owner: the program ends
///   when it closes. A key that doesn't open the saved state is refused and the program ends.
/// - `{"v":1,"op":"stop"}` → `{"ok":true}` once the node is down, then the program ends.
/// - `{"v":1,"op":"status"}` → `{"ok":true,"status":<LocalAPI status>}` (`AuthURL` while NeedsLogin)
/// - `{"v":1,"op":"whois","addr":"<ip>"}` → `{"ok":true,"whois":<LocalAPI whois>}`
/// - `{"v":1,"op":"watch","mask":49154}` → `{"notify":<IPN bus message>}` until either side closes
/// - `{"v":1,"op":"listen","port":<n>}` → `{"ok":true}`, then per accepted connection
///   `{"conn":{"remote":"<ip>:<port>"}}` + its descriptor, which the client acks with
///   `{"v":1,"op":"ack"}`
/// - `{"v":1,"op":"dial","addr":"<ip>","port":<n>}` → `{"ok":true}` + the connection's descriptor
/// - `{"v":1,"op":"logout"}` → `{"ok":true}` once the node signed out (it stays up, NeedsLogin)
/// Any refusal: `{"ok":false,"error":"<why>"}`; a client of another uid gets "not this user".
/// Before `start` every other request is refused with "not started". The program prints
/// `ready` on stdout once its socket listens (`tools/kore-tailnet`).
package final class TailnetSidecar: Tailnet {
    package static let version = 1
    package static let maxMessage = 16 << 20

    package let path: String
    /// How long a question (status, whois, dial, listen, stop) waits for its answer, in
    /// milliseconds: a wedged helper is an error, never a caller held for good.
    package let answerWait: Int

    package init(path: String, answerWait: Int = 5000) {
        self.path = path
        self.answerWait = answerWait
    }

    /// Brings the node up with its state key. The returned connection keeps it up: closing it
    /// ends the program.
    package func start(key: Data) throws -> Int32 {
        let fd = try Self.open(path)
        // The node's state opens and its first contact starts: longer than a question takes.
        Sockets.setReadTimeout(fd, milliseconds: Self.startWait)
        do {
            try SidecarWire.send(fd, Self.request(["op": .string("start"), "key": .string(key.base64EncodedString())]))
            let reply = try Self.reply(fd).0
            guard reply.ok == true else { throw TailnetError.sidecar(reply.error ?? "start refused") }
            // The owner connection then stays quiet until the program ends.
            Sockets.setReadTimeout(fd, seconds: 0)
            return fd
        } catch {
            Sockets.closeFD(fd)
            throw error
        }
    }

    /// Signs the node out (its key expires on the control plane; an ephemeral node is deleted
    /// there). The program keeps running, waiting for a sign-in.
    package func logout() throws {
        _ = try ask(["op": .string("logout")])
    }

    /// Takes the node down and ends the program.
    package func stop() throws {
        _ = try ask(["op": .string("stop")])
    }

    package func status() throws -> TailnetStatus {
        let (reply, _) = try ask(["op": .string("status")])
        guard let status = reply.status else { throw TailnetError.sidecar("no status") }
        return status
    }

    package func whois(_ address: String) throws -> TailnetWhoIs {
        let (reply, _) = try ask(["op": .string("whois"), "addr": .string(address)])
        guard let whois = reply.whois else { throw TailnetError.sidecar("no whois") }
        return whois
    }

    package func events() -> AsyncStream<TailnetEvent> {
        let path = path
        return AsyncStream { continuation in
            let hold = BusHold()
            continuation.onTermination = { _ in hold.end() }
            Thread.detachNewThread {
                defer { continuation.finish() }
                do {
                    let fd = try Self.open(path)
                    guard hold.take(fd) else { return }
                    defer { hold.release() }
                    try SidecarWire.send(fd, Self.request(["op": .string("watch"), "mask": .int(Int64(BusNotify.mask))]))
                    while true {
                        let (data, extra) = try SidecarWire.receive(fd)
                        if let extra { Sockets.closeFD(extra) }
                        guard let data else { return }
                        let reply = try SidecarWire.decode(data)
                        if let error = reply.error { throw TailnetError.sidecar(error) }
                        for event in reply.notify?.events ?? [] { continuation.yield(event) }
                    }
                } catch {
                    if !hold.ended { continuation.yield(.error("\(error)")) }
                }
            }
        }
    }

    package func listen(port: UInt16) throws -> [TailnetListenSocket] {
        let fd = try Self.open(path)
        Sockets.setReadTimeout(fd, milliseconds: answerWait)
        do {
            try SidecarWire.send(fd, Self.request(["op": .string("listen"), "port": .int(Int64(port))]))
            let reply = try Self.reply(fd).0
            guard reply.ok == true else { throw TailnetError.sidecar(reply.error ?? "listen refused") }
            // Handed-off connections come whenever a peer dials: no deadline from here.
            Sockets.setReadTimeout(fd, seconds: 0)
            return [.handoff(fd)]
        } catch {
            Sockets.closeFD(fd)
            throw error
        }
    }

    package func dial(_ address: String, port: UInt16) throws -> Int32 {
        guard let ip = IPAddress(address), ip.isTailnet else { throw TailnetError.notTailnet(address) }
        let (_, fd) = try ask(["op": .string("dial"), "addr": .string(ip.description), "port": .int(Int64(port))])
        guard let fd else { throw TailnetError.sidecar("dial gave no connection") }
        // Made in Go, without SO_NOSIGPIPE; it can't be set once the peer has gone.
        guard Sockets.noSigPipe(fd) else {
            Sockets.closeFD(fd)
            throw SocketError.closed
        }
        return fd
    }

    /// One request on its own connection: the reply and any descriptor it carried.
    private func ask(_ fields: [String: JSONValue]) throws -> (SidecarWire.Reply, Int32?) {
        let fd = try Self.open(path)
        defer { Sockets.closeFD(fd) }
        Sockets.setReadTimeout(fd, milliseconds: answerWait)
        try SidecarWire.send(fd, Self.request(fields))
        let (reply, passed) = try Self.reply(fd)
        guard reply.ok == true else {
            if let passed { Sockets.closeFD(passed) }
            throw TailnetError.sidecar(reply.error ?? "refused")
        }
        return (reply, passed)
    }

    private static func reply(_ fd: Int32) throws -> (SidecarWire.Reply, Int32?) {
        let (data, passed) = try SidecarWire.receive(fd)
        guard let data else {
            if let passed { Sockets.closeFD(passed) }
            throw TailnetError.sidecar("closed")
        }
        do {
            return (try SidecarWire.decode(data), passed)
        } catch {
            if let passed { Sockets.closeFD(passed) }
            throw error
        }
    }

    /// How long `start` waits for the node, in milliseconds.
    package static let startWait = 30_000

    fileprivate static func request(_ fields: [String: JSONValue]) throws -> Data {
        var all = fields
        all["v"] = .int(Int64(version))
        return try JSONEncoder().encode(all)
    }

    /// A connection to the sidecar's socket, refused unless the server is this user.
    private static func open(_ path: String) throws -> Int32 {
        let fd = try Sockets.connectUnix(path)
        guard Sockets.peerIsUser(fd) else {
            Sockets.closeFD(fd)
            throw SocketError.notThisUser
        }
        return fd
    }
}

/// The sidecar's message framing, both ends (tests play the Go side with it).
package enum SidecarWire {
    package struct Reply: Decodable {
        package var ok: Bool?
        package var error: String?
        package var status: TailnetStatus?
        package var whois: TailnetWhoIs?
        var notify: BusNotify?
        package var conn: Conn?

        package struct Conn: Decodable, Sendable {
            package var remote: String
        }
    }

    package static func decode(_ data: Data) throws -> Reply {
        do {
            return try JSONDecoder().decode(Reply.self, from: data)
        } catch {
            throw TailnetError.sidecar("bad message")
        }
    }

    /// One message, `attach` (when given) riding with its length bytes.
    package static func send(_ fd: Int32, _ body: Data, attach: Int32? = nil) throws {
        guard body.count <= TailnetSidecar.maxMessage else { throw TailnetError.sidecar("message too big") }
        var header = UInt32(body.count).bigEndian
        let sent = withUnsafeBytes(of: &header) { kore_send_fd(fd, $0.baseAddress, 4, attach ?? -1) }
        guard sent > 0 else { throw SocketError.failed("sendmsg", errno) }
        if sent < 4 { try Sockets.writeAll(fd, withUnsafeBytes(of: &header) { Data($0[sent...]) }) }
        try Sockets.writeAll(fd, body)
    }

    /// One message and the descriptor that came with it; nil data at a clean end.
    package static func receive(_ fd: Int32) throws -> (Data?, Int32?) {
        var header = [UInt8](repeating: 0, count: 4)
        var got = 0
        var passed: Int32?
        while got < 4 {
            var incoming: Int32 = -1
            let n = header.withUnsafeMutableBytes { kore_recv_fd(fd, $0.baseAddress! + got, 4 - got, &incoming) }
            if incoming >= 0 {
                if passed == nil { passed = incoming } else { Sockets.closeFD(incoming) }
            }
            if n < 0 {
                let code = errno
                if let passed { Sockets.closeFD(passed) }
                // A read timeout (SO_RCVTIMEO) ran out.
                if code == EAGAIN || code == EWOULDBLOCK { throw SocketError.timedOut }
                throw SocketError.failed("recvmsg", code)
            }
            if n == 0 {
                if let passed { Sockets.closeFD(passed) }
                if got == 0 { return (nil, nil) }
                throw SocketError.closed
            }
            got += n
        }
        let length = Int(header.reduce(UInt32(0)) { $0 << 8 | UInt32($1) })
        guard length <= TailnetSidecar.maxMessage else {
            if let passed { Sockets.closeFD(passed) }
            throw TailnetError.sidecar("message too big")
        }
        var body = Data(capacity: length)
        while body.count < length {
            let more: [UInt8]
            do {
                more = try Sockets.read(fd, max: min(64 << 10, length - body.count))
            } catch {
                if let passed { Sockets.closeFD(passed) }
                throw error
            }
            guard !more.isEmpty else {
                if let passed { Sockets.closeFD(passed) }
                throw SocketError.closed
            }
            body.append(contentsOf: more)
        }
        return (body, passed)
    }
}

extension TailnetListenSocket {
    /// The next connection: `accept` on a TCP socket, the next handed-off descriptor on the
    /// sidecar's. Its peer's address for WhoIs comes with it.
    package func accept() throws -> (fd: Int32, remote: String?) {
        switch self {
        case .tcp(let listener):
            let fd = Sockets.accept(listener)
            guard fd >= 0 else { throw SocketError.failed("accept", errno) }
            return (fd, Sockets.peerAddress(fd)?.description)
        case .handoff(let socket):
            while true {
                let (data, passed) = try SidecarWire.receive(socket)
                guard let data else { throw SocketError.closed }
                let reply: SidecarWire.Reply
                do {
                    reply = try SidecarWire.decode(data)
                } catch {
                    if let passed { Sockets.closeFD(passed) }
                    throw error
                }
                guard let passed else { continue }
                // The server holds its copy until this ack.
                try? SidecarWire.send(socket, TailnetSidecar.request(["op": .string("ack")]))
                // Made in Go, without SO_NOSIGPIPE; one whose peer has already gone is nothing.
                guard let conn = reply.conn, Sockets.noSigPipe(passed) else {
                    Sockets.closeFD(passed)
                    continue
                }
                // Only the address: WhoIs takes it without the port.
                let remote = conn.remote.hasPrefix("[")
                    ? String(conn.remote.dropFirst().prefix { $0 != "]" })
                    : String(conn.remote.split(separator: ":").first ?? "")
                return (passed, remote)
            }
        }
    }
}
