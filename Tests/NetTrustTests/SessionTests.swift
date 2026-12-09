import Foundation
import KoreHostSys
@testable import KoreNet
import KoreTrust
import Tailnet
import Testing
#if canImport(Darwin)
import Darwin
#endif

/// A Mac (client) and a box (server) over an in-memory socketpair, each with its own device book
/// in a scratch folder and a hand-turned clock.
final class Pairing {
    let folder: URL
    let macKey = SoftwareIdentity()
    let boxKey = SoftwareIdentity()
    let mac: DeviceRecord
    let box: DeviceRecord
    let macBook: DeviceBook
    let boxBook: DeviceBook
    let clock = FakeClock()
    let tickets = ResumeTickets()

    init(macAbilities: Ability = .run, boxKnowsMac: Bool = true) throws {
        folder = try TestKit.scratch("session")
        mac = TestKit.record(kind: .mac, abilities: macAbilities, key: macKey, nodeKeys: ["nodekey:mac"], owner: true)
        box = TestKit.record(kind: .box, abilities: .run, key: boxKey, nodeKeys: ["nodekey:box"])
        macBook = DeviceBook(url: folder.appendingPathComponent("mac/devices.json"))
        boxBook = DeviceBook(url: folder.appendingPathComponent("box/devices.json"))
        try macBook.update { $0 = [self.box] }
        if boxKnowsMac { try boxBook.update { $0 = [self.mac] } }
    }

    deinit { try? FileManager.default.removeItem(at: folder) }

    func server(fd: Int32, sawNodeKey: String = "nodekey:mac", sawUser: Int64? = 7) -> NetSession {
        let local = NetLocal(device: box.id, kind: .box, nodeKey: "nodekey:box", signer: boxKey)
        let setup = NetSession.Server(local: local, route: .tailnet, peer: NetPeerFacts(nodeKey: sawNodeKey, userId: sawUser), book: boxBook, tickets: tickets)
        return NetSession(fd: fd, role: .server(setup), clock: clock.function)
    }

    func client(fd: Int32, ownNodeKey: String = "nodekey:mac", service: String = "link", resume: NetControl.Resume? = nil) -> NetSession {
        let local = NetLocal(device: mac.id, kind: .mac, nodeKey: ownNodeKey, signer: macKey)
        let setup = NetSession.Client(local: local, route: .tailnet, peer: NetPeerFacts(nodeKey: "nodekey:box", userId: 7), book: macBook, server: box.id, service: service, resume: resume)
        return NetSession(fd: fd, role: .client(setup), clock: clock.function)
    }

    /// Both ends of a fresh pair, the server's challenge sent.
    func connect(sawNodeKey: String = "nodekey:mac", sawUser: Int64? = 7, ownNodeKey: String = "nodekey:mac", service: String = "link",
                 resume: NetControl.Resume? = nil) throws -> (client: NetSession, server: NetSession) {
        let (a, b) = try Sockets.pair()
        let s = server(fd: b, sawNodeKey: sawNodeKey, sawUser: sawUser)
        let c = client(fd: a, ownNodeKey: ownNodeKey, service: service, resume: resume)
        s.start()
        _ = Self.run(c, s)
        return (c, s)
    }

    /// Pumps both until two rounds pass with nothing received or waiting (or `rounds` run out);
    /// what each received.
    @discardableResult
    static func run(_ c: NetSession, _ s: NetSession, rounds: Int = 400) -> (client: [NetMessage], server: [NetMessage]) {
        var got: ([NetMessage], [NetMessage]) = ([], [])
        var idle = 0
        for _ in 0..<rounds {
            let a = c.pump(), b = s.pump()
            got.0 += a
            got.1 += b
            idle = a.isEmpty && b.isEmpty && !c.wantsWrite && !s.wantsWrite ? idle + 1 : 0
            if idle >= 2 { break }
        }
        return got
    }
}

extension NetSession.State {
    var peer: NetPeer? {
        if case .established(let p) = self { return p }
        return nil
    }
}

@Suite("net session")
struct SessionTests {
    @Test func handshakeProvesBothSides() throws {
        let p = try Pairing()
        let (c, s) = try p.connect()
        let atBox = try #require(s.state.peer)
        let atMac = try #require(c.state.peer)
        #expect(atBox.record.id == p.mac.id && atBox.abilities == [.read, .ask, .run] && atBox.service == "link")
        #expect(atMac.record.id == p.box.id && atMac.abilities == atBox.abilities)
        #expect(atMac.ticket == atBox.ticket && atMac.ticket.count == ResumeTickets.size)
        #expect(!atBox.resumed && s.deadline == nil && c.deadline == nil)
    }

    /// An ended session's number may be another socket's by then: nothing reaches it through this one.
    @Test func anEndedSessionHasNoDescriptor() throws {
        let p = try Pairing()
        let (c, s) = try p.connect()
        #expect(c.descriptor >= 0 && s.descriptor >= 0)
        c.close("done")
        Pairing.run(c, s)
        #expect(c.descriptor == -1 && s.descriptor == -1)
    }

    @Test func messagesFlowAndCreditComesBack() throws {
        let p = try Pairing()
        let (c, s) = try p.connect()
        let before = c.credit
        try c.send(Data("cmd".utf8), queue: .interactive, stream: 1)
        try c.send(Data(count: 200_000), queue: .stream, stream: 2)
        try s.send(Data("result".utf8), queue: .interactive, stream: 1)
        let got = Pairing.run(c, s)
        #expect(got.server.map(\.stream) == [1, 2])
        #expect(got.server[1].payload.count == 200_000)
        #expect(got.client == [NetMessage(queue: .interactive, stream: 1, payload: Data("result".utf8))])
        #expect(c.credit == before)
        #expect(throws: NetSessionError.controlStream) { try c.send(Data(), queue: .interactive, stream: 0) }
    }

    /// Over a real socket: a 1 MiB stream message is under way when a command is queued; the
    /// command arrives first.
    @Test func interactiveOvertakesOverTheSocket() throws {
        let p = try Pairing()
        let (c, s) = try p.connect()
        try c.send(Data(repeating: 3, count: 1 << 20), queue: .stream, stream: 5)
        #expect(c.wantsWrite)
        try c.send(Data("stop".utf8), queue: .interactive, stream: 6)
        let got = Pairing.run(c, s, rounds: 2000)
        #expect(got.server.map(\.stream) == [6, 5])
        #expect(got.server.last?.payload == Data(repeating: 3, count: 1 << 20))
    }

    @Test func aMITMNodeKeyFailsTheProof() throws {
        let p = try Pairing()
        // The box's WhoIs of the caller sees another node than the Mac's own Status.
        let (c, s) = try p.connect(sawNodeKey: "nodekey:mitm")
        // A proof that fails says no more than an unknown device does.
        #expect(s.state == .closed(NetControl.Reason.unknown))
        #expect(c.state == .closed("bye unknown"))
    }

    @Test func anUnknownDeviceGetsByeUnknown() throws {
        let p = try Pairing(boxKnowsMac: false)
        let (c, s) = try p.connect()
        #expect(s.state == .closed(NetControl.Reason.unknown))
        #expect(c.state == .closed("bye unknown"))
    }

    @Test func tooLittleAbilityIsRefusedByThePolicyTable() throws {
        let p = try Pairing(macAbilities: [.read, .ask])
        let (_, s) = try p.connect()
        #expect(s.state == .closed(NetControl.Reason.refused))
    }

    @Test func anUnknownServiceIsRefused() throws {
        let p = try Pairing()
        let (_, s) = try p.connect(service: "shell")
        #expect(s.state == .closed(NetControl.Reason.service))
    }

    @Test func aRotatedNodeKeyIsKeptAfterTheProof() throws {
        let p = try Pairing()
        let (_, s) = try p.connect(sawNodeKey: "nodekey:mac2", ownNodeKey: "nodekey:mac2")
        #expect(s.state.peer != nil)
        #expect(try p.boxBook.record(p.mac.id)?.nodeKeys == ["nodekey:mac", "nodekey:mac2"])
        // From another Tailscale user, the same proof keeps nothing and opens nothing.
        let q = try Pairing()
        let (_, t) = try q.connect(sawNodeKey: "nodekey:mac2", sawUser: 8, ownNodeKey: "nodekey:mac2")
        #expect(t.state == .closed(NetControl.Reason.proof))
        #expect(try q.boxBook.record(q.mac.id)?.nodeKeys == ["nodekey:mac"])
    }

    @Test func resumeTicketsAreSingleUseAndCursorsFollowTheWelcome() throws {
        let p = try Pairing()
        let first = try p.connect().client.state.peer!.ticket
        let cursors: [String: JSONValue] = ["chat.events": .object(["log": .string("c-1"), "s": .int(42)])]
        let (c, s) = try p.connect(resume: .init(ticket: first, cursors: cursors))
        #expect(s.state.peer!.resumed && s.cursors == cursors)
        // The service's own messages come after, untouched.
        try c.send(Data("cmd".utf8), queue: .interactive, stream: 1)
        #expect(Pairing.run(c, s).server.map(\.stream) == [1])
        let third = try p.connect(resume: .init(ticket: first, cursors: cursors))
        #expect(!third.server.state.peer!.resumed && third.server.cursors == cursors)
        // No cursors, no message.
        #expect(try p.connect().server.cursors == nil)
    }

    /// The hello is the one pre-auth frame: with a ticket it stays far under 4 KiB, whatever the
    /// client's cursors.
    @Test func helloStaysSmall() throws {
        let hello = NetControl.hello(.init(
            service: "link", device: UUID(), nonce: Data(count: 32), sig: Data(count: 72), credit: NetSession.initialCredit,
            ticket: Data(count: ResumeTickets.size)))
        let frame = NetFrame(queue: .interactive, stream: 0, payload: try hello.encoded()).encoded
        #expect(frame.count < 512)
    }
}

/// What a server takes before the hello is verified: one control frame ≤ 4 KiB within 10 s.
@Suite("pre-auth limits")
struct PreAuthTests {
    func server() throws -> (Pairing, NetSession, Int32) {
        let p = try Pairing()
        let (raw, b) = try Sockets.pair()
        let s = p.server(fd: b)
        s.start()
        _ = s.pump()
        return (p, s, raw)
    }

    /// KoreNet carries Kore's traffic only (owner, 0.3.10b): a hello replayed from another
    /// connection (its proof over that one's challenge) and one signed by a key that isn't the
    /// device's are refused; before the proof the server says nothing but its challenge.
    @Test func aReplayedOrWronglySignedHelloIsRefusedAndNothingComesBeforeTheProof() throws {
        let p = try Pairing()
        /// A server's challenge, read off its raw end.
        func challenged() throws -> (NetSession, Int32, [UInt8]) {
            let (raw, b) = try Sockets.pair()
            let s = p.server(fd: b)
            s.start()
            _ = s.pump()
            return (s, raw, try Sockets.read(raw, max: 65536))
        }
        /// The hello a client (this Mac's, or one signing with `signer`) answers `challenge` with.
        func hello(to challenge: [UInt8], signer: SoftwareIdentity? = nil) throws -> [UInt8] {
            let (x, y) = try Sockets.pair()
            defer { Sockets.closeFD(y) }
            let c: NetSession
            if let signer {
                let local = NetLocal(device: p.mac.id, kind: .mac, nodeKey: "nodekey:mac", signer: signer)
                let setup = NetSession.Client(local: local, route: .tailnet, peer: NetPeerFacts(nodeKey: "nodekey:box", userId: 7), book: p.macBook, server: p.box.id, service: "link")
                c = NetSession(fd: x, role: .client(setup), clock: p.clock.function)
            } else {
                c = p.client(fd: x)
            }
            c.start()
            try Sockets.writeAll(y, Data(challenge))
            for _ in 0..<20 { _ = c.pump() }
            return try Sockets.read(y, max: 65536)
        }
        func said(_ raw: Int32) -> String { String(decoding: (try? Sockets.read(raw, max: 65536)) ?? [], as: UTF8.self) }

        // The first connection's hello, answered as it should be: proven.
        let (first, raw1, challenge1) = try challenged()
        defer { Sockets.closeFD(raw1) }
        let answer = try hello(to: challenge1)
        try Sockets.writeAll(raw1, Data(answer))
        for _ in 0..<5 { _ = first.pump() }
        #expect(first.state.peer != nil, "\(first.state)")
        // Replayed on a second connection: its challenge differs, the proof fails, no welcome; a
        // bad proof says `bye unknown`, as an unknown device does (nothing told before proof).
        let (second, raw2, _) = try challenged()
        defer { Sockets.closeFD(raw2) }
        try Sockets.writeAll(raw2, Data(answer))
        for _ in 0..<5 { _ = second.pump() }
        #expect(second.state == .closed(NetControl.Reason.unknown), "\(second.state)")
        #expect(!said(raw2).contains("welcome"))
        // The device's id with another key's signature: refused the same way.
        let (third, raw3, challenge3) = try challenged()
        defer { Sockets.closeFD(raw3) }
        try Sockets.writeAll(raw3, Data(try hello(to: challenge3, signer: SoftwareIdentity())))
        for _ in 0..<5 { _ = third.pump() }
        #expect(third.state == .closed(NetControl.Reason.unknown), "\(third.state)")
        #expect(!said(raw3).contains("welcome"))
    }

    /// What came off the server's raw end until it closed: each frame's control `t` (or its size).
    private func heard(_ raw: Int32) -> [String] {
        var bytes: [UInt8] = []
        for _ in 0..<50 {
            guard let got = try? Sockets.read(raw, max: 65536), !got.isEmpty else { break }
            bytes += got
        }
        var said: [String] = [], at = 0
        while bytes.count - at >= NetFrame.headerSize {
            let length = bytes[at..<at + 4].reduce(0) { $0 << 8 | Int($1) }
            guard bytes.count - at - NetFrame.headerSize >= length else { break }
            let payload = Data(bytes[(at + NetFrame.headerSize)..<(at + NetFrame.headerSize + length)])
            said.append(((try? JSONSerialization.jsonObject(with: payload)) as? [String: Any])?["t"] as? String ?? "\(length) bytes")
            at += NetFrame.headerSize + length
        }
        if at < bytes.count { said.append("\(bytes.count - at) stray bytes") }
        return said
    }

    /// A client that isn't Kore (raw bytes, HTTP, a TLS hello, a frame past the 4 KiB a hello may
    /// be, or silence past the window) hears the challenge and then the close: no `bye`, no reason.
    @Test func aStrangerHearsTheChallengeAndNothingMore() throws {
        var tls = Data([0x16, 3, 1, 0, 47, 1, 0, 0, 43, 3, 3]) + Data(count: 32)
        tls += Data([0, 0, 2, 0x13, 0x01, 1, 0, 0, 0])
        let strangers: [(String, Data?)] = [
            ("garbage", Data((0..<64).map { UInt8(truncatingIfNeeded: $0 &* 37 &+ 11) })),
            ("http", Data("GET / HTTP/1.1\r\nHost: x\r\n\r\n".utf8)),
            ("tls", tls),
            ("frame5000", NetFrame(queue: .interactive, stream: 0, payload: Data(count: 4990)).encoded),
            ("silence", nil),
        ]
        for (name, bytes) in strangers {
            let (p, s, raw) = try server()
            defer { Sockets.closeFD(raw) }
            if let bytes {
                try? Sockets.writeAll(raw, bytes)
            } else {
                p.clock.advance(NetSession.preAuthWindow)
            }
            for _ in 0..<5 { _ = s.pump() }
            let closed = if case .closed = s.state { true } else { false }
            #expect(closed, "\(name): \(s.state)")
            #expect(heard(raw) == ["challenge"], "\(name)")
        }
    }

    @Test func aFrameOverFourKiBEndsIt() throws {
        let (_, s, raw) = try server()
        defer { Sockets.closeFD(raw) }
        try Sockets.writeAll(raw, NetFrame(queue: .interactive, stream: 0, payload: Data(count: 5000)).encoded.prefix(4096))
        _ = s.pump()
        #expect(s.state == .closed(NetControl.Reason.limit))
    }

    @Test func silenceEndsItAtTenSeconds() throws {
        let (p, s, raw) = try server()
        defer { Sockets.closeFD(raw) }
        #expect(NetSession.preAuthWindow == 10)
        p.clock.advance(9.9)
        _ = s.pump()
        #expect(s.state == .handshaking)
        p.clock.advance(0.1)
        _ = s.pump()
        #expect(s.state == .closed(NetControl.Reason.timeout))
    }

    /// The owner's phone on mobile data was refused for time three times in five minutes
    /// (mybox, 2026-12-06): a hello that came within the window is answered however late the
    /// server reads it, and a slow path has 10 s, not 2.
    @Test func aHelloThatCameInTimeIsAnsweredWhenReadLate() throws {
        let p = try Pairing()
        let (a, b) = try Sockets.pair()
        let s = p.server(fd: b)
        let c = p.client(fd: a)
        s.start()
        // A slow way: the hello comes at 9 s.
        p.clock.advance(9)
        for _ in 0..<4 { _ = c.pump() }
        #expect(c.state == .handshaking)
        // The server gets to it after its deadline (its thread was busy).
        p.clock.advance(5)
        _ = s.pump()
        #expect(s.state.peer?.record.id == p.mac.id)
        _ = Pairing.run(c, s)
        #expect(c.state.peer?.record.id == p.box.id)
    }

    @Test func aDataFrameBeforeTheHelloEndsIt() throws {
        let (_, s, raw) = try server()
        defer { Sockets.closeFD(raw) }
        try Sockets.writeAll(raw, NetFrame(queue: .interactive, stream: 1, payload: Data("x".utf8)).encoded)
        _ = s.pump()
        #expect(s.state == .closed(NetControl.Reason.limit))
    }

    @Test func aControlMessageOtherThanHelloEndsIt() throws {
        let (_, s, raw) = try server()
        defer { Sockets.closeFD(raw) }
        try Sockets.writeAll(raw, NetFrame(queue: .interactive, stream: 0, payload: Data("{\"t\":\"credit\",\"n\":1}".utf8)).encoded)
        _ = s.pump()
        #expect(s.state == .closed(NetControl.Reason.protocolError))
    }

    @Test func threeConnectionsPerMinutePerSource() {
        let clock = FakeClock()
        let limiter = PreAuthLimiter(clock: clock.function)
        #expect((0..<3).allSatisfy { _ in limiter.admit("100.64.0.9") })
        #expect(!limiter.admit("100.64.0.9"))
        #expect(limiter.admit("100.64.0.10"))
        clock.advance(60)
        #expect(limiter.admit("100.64.0.9"))
    }

    /// What it gives back is bounded a minute per source (Edge Cases NG-1): a probe always, a
    /// known node's timeout once, a proven link thirty times.
    @Test func whatItGivesBackIsBounded() {
        let clock = FakeClock()
        let limiter = PreAuthLimiter(clock: clock.function)
        let a = "100.64.0.9"
        for _ in 0..<10 { #expect(limiter.admit(a) && limiter.refund(a, .probe)) }
        #expect(limiter.admit(a) && limiter.refund(a, .slow))
        #expect(limiter.admit(a) && !limiter.refund(a, .slow))
        for _ in 0..<PreAuthLimiter.provenPerMinute { #expect(limiter.admit(a) && limiter.refund(a, .proven)) }
        #expect(limiter.admit(a) && !limiter.refund(a, .proven))
        #expect(limiter.admit(a))
        #expect(!limiter.admit(a))
        #expect(limiter.admit("100.64.0.10") && limiter.refund("100.64.0.10", .slow))
        clock.advance(60)
        #expect(limiter.admit(a) && limiter.refund(a, .slow))
    }

    @Test func aClientGivesUpAfterTwentySeconds() throws {
        let p = try Pairing()
        let (a, raw) = try Sockets.pair()
        defer { Sockets.closeFD(raw) }
        let c = p.client(fd: a)
        p.clock.advance(19.9)
        _ = c.pump()
        #expect(c.state == .handshaking)
        p.clock.advance(0.1)
        _ = c.pump()
        #expect(c.state == .closed(NetControl.Reason.timeout))
    }
}

@Suite("paths and listener")
struct PathsListenerTests {
    @Test func tailnetFirstThenSSH() {
        #expect(NetPaths.ordered([.ssh, .tailnet]) == [.tailnet, .ssh])
        #expect(NetPaths.ordered([.ssh]) == [.ssh])
        #expect(NetPaths.replaces(incoming: .tailnet, existing: .ssh))
        #expect(!NetPaths.replaces(incoming: .ssh, existing: .tailnet))
        #expect(NetPaths.replaces(incoming: .tailnet, existing: .tailnet))
        var backoff = NetPaths.Backoff()
        #expect((0..<8).map { _ in backoff.next() } == [1, 2, 5, 10, 30, 60, 60, 60])
        backoff.reset()
        #expect(backoff.next() == 1)
        #expect(ServiceTable.v1.entries.keys.sorted() == ["link", "pipe"])
    }

    @Test(arguments: ["0.0.0.0", "::", "::0", "0:0:0:0:0:0:0:0", "", "*", "0000::"])
    func wildcardsAreRefused(_ address: String) {
        #expect(throws: SocketError.wildcard(address)) { try NetListener(addresses: [address], port: 0) }
        #expect(throws: SocketError.wildcard(address)) { try Sockets.listenTCP(address, port: 0) }
    }

    @Test func netPortComesFromTheEnvironmentOnlyWhenItIsAPort() {
        #expect(NetListener.configured(["KORE_NET_PORT": "47571"]) == 47571)
        for bad in ["", "0", "-1", "65536", "port"] { #expect(NetListener.configured(["KORE_NET_PORT": bad]) == NetListener.port) }
        #expect(NetListener.configured([:]) == NetListener.port)
    }

    @Test func onlyGivenAndAllowedAddressesBind() throws {
        #expect(throws: SocketError.wildcard("")) { try NetListener(addresses: [], port: 0) }
        #expect(throws: SocketError.badAddress("127.0.0.1")) { try NetListener(addresses: ["127.0.0.1"], port: 0, allowed: ["100.64.0.1"]) }
        #expect(throws: SocketError.badAddress("mybox")) { try NetListener(addresses: ["mybox"], port: 0) }
        let listener = try NetListener(addresses: ["127.0.0.1"], port: 0, allowed: ["127.0.0.1"])
        defer { listener.close() }
        #expect(listener.sockets.count == 1)
        let port = try #require(Sockets.localPort(listener.sockets[0].fd))
        // It holds the address given, not the wildcard.
        var storage = sockaddr_in()
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        _ = withUnsafeMutablePointer(to: &storage) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(listener.sockets[0].fd, $0, &length) } }
        #expect(storage.sin_addr.s_addr == inet_addr("127.0.0.1"))
        #expect(port > 0)
    }

    @Test func acceptedConnectionsPassTheLimiter() throws {
        let clock = FakeClock()
        let listener = try NetListener(addresses: ["127.0.0.1"], port: 0, limiter: PreAuthLimiter(clock: clock.function))
        defer { listener.close() }
        let port = try #require(Sockets.localPort(listener.sockets[0].fd))
        var admitted = 0
        var dialled: [Int32] = []
        for _ in 0..<4 {
            dialled.append(try Sockets.connectTCP(IPAddress("127.0.0.1")!, port: port))
            if let (fd, remote) = try listener.accept(on: listener.sockets[0]) {
                #expect(remote == "127.0.0.1")
                Sockets.closeFD(fd)
                admitted += 1
            }
        }
        for fd in dialled { Sockets.closeFD(fd) }
        #expect(admitted == 3)
    }

    /// A TCP session gets TCP_NODELAY and TCP_NOTSENT_LOWAT 16 KiB.
    @Test func tcpSessionsAreTuned() throws {
        let listener = try Sockets.listenTCP("127.0.0.1", port: 0)
        defer { Sockets.closeFD(listener) }
        let dialled = try Sockets.connectTCP(IPAddress("127.0.0.1")!, port: Sockets.localPort(listener)!)
        let accepted = Sockets.accept(listener)
        defer { Sockets.closeFD(accepted) }
        let p = try Pairing()
        let session = p.client(fd: dialled)
        #expect(kore_tcp_notsent_lowat(dialled) == Int32(NetSession.notSentLowWater))
        var nodelay: Int32 = 0
        var size = socklen_t(MemoryLayout<Int32>.size)
        getsockopt(dialled, Int32(IPPROTO_TCP), TCP_NODELAY, &nodelay, &size)
        #expect(nodelay != 0)
        session.close("done")
    }
}
