import Foundation
import KoreHostSys
import KoreTrust
import Tailnet

/// This device as a session sees it.
package struct NetLocal: Sendable {
    package var device: UUID
    package var kind: NodeKind
    /// This node's key from its own Status (`"ssh"` on the SSH route).
    package var nodeKey: String
    package var signer: any IdentitySigner

    package init(device: UUID, kind: NodeKind, nodeKey: String, signer: any IdentitySigner) {
        self.device = device
        self.kind = kind
        self.nodeKey = nodeKey
        self.signer = signer
    }

    /// The key `peer` holds for this device (`PeerSigner`, mid-handover); `signer` otherwise.
    package func signer(for peer: UUID) -> any IdentitySigner { (signer as? any PeerSigner)?.signer(for: peer) ?? signer }
}

/// The peer as this side's own WhoIs saw it, never as the peer says.
package struct NetPeerFacts: Sendable, Equatable {
    package var nodeKey: String
    package var userId: Int64?
    package var tags: [String]
    /// What Kore's app capability in its WhoIs grants it (tagged peers capped at read+ask).
    package var cap: Ability?

    package init(nodeKey: String, userId: Int64?, tags: [String] = [], cap: Ability? = nil) {
        self.nodeKey = nodeKey
        self.userId = userId
        self.tags = tags
        self.cap = cap
    }

    package static let ssh = NetPeerFacts(nodeKey: Binding.Route.sshNodeKey, userId: nil)
}

/// The other end once the handshake holds.
package struct NetPeer: Equatable, Sendable {
    package var record: DeviceRecord
    /// What it may do here (server side), or what the server says this side may do (client).
    package var abilities: Ability
    package var service: String
    package var resumed: Bool
    /// The ticket for the next session's resume (client side: keep it; server side: the one issued).
    package var ticket: Data
    /// Client side: the server's device book rev, as its welcome said (an owner Mac's catch-up).
    package var devicesRev: Int? = nil

    package init(record: DeviceRecord, abilities: Ability, service: String, resumed: Bool, ticket: Data, devicesRev: Int? = nil) {
        self.record = record
        self.abilities = abilities
        self.service = service
        self.resumed = resumed
        self.ticket = ticket
        self.devicesRev = devicesRev
    }
}

enum NetSessionError: Error, Equatable {
    case notEstablished
    case controlStream
    case streamOnOtherQueue
    case tooLong
}

/// One link 2.0 connection (phase 18 §1): challenge → hello → welcome with identity proofs over
/// the binding (the hello carries only a resume ticket; the cursors follow as the client's first
/// message after the welcome), then messages both ways through the two-queue scheduler under
/// stream credit. Single-threaded and non-blocking: the owner calls `pump()` when the descriptor is readable or
/// writable (or its deadline passes). Every write waits for the socket to say it's writable, which
/// with `TCP_NOTSENT_LOWAT` keeps the kernel's unsent bytes small on macOS too (spike 0e), so a
/// late interactive frame isn't stuck behind a deep send buffer.
package final class NetSession {
    package struct Server {
        package var local: NetLocal
        package var route: Binding.Route
        package var peer: NetPeerFacts
        package var book: DeviceBook
        package var services = ServiceTable.v1
        package var tickets: ResumeTickets
        package var credit = NetSession.initialCredit
        /// A hello from a device the book doesn't hold: refused (`bye unknown` unless said
        /// otherwise), or checked against a record made from its enroll, kept only once its proof
        /// holds (`commit`; false refuses).
        package var stranger: ((NetControl.Hello) -> Stranger)?
        /// A hello from a device the book holds whose proof fails its record but holds for the
        /// key its enroll names (a Mac that made a new identity key): the record with that key,
        /// kept only once its proof holds (`commit`), or nil to refuse as unknown. Only over SSH,
        /// where the box vouches for the grant it came in on; nil (every other route) never.
        package var rekey: ((NetControl.Hello, DeviceRecord) -> Stranger?)?
        /// This node's own Tailscale user: a device enrolled over SSH takes its first node key only
        /// from a WhoIs of this user.
        package var ownUser: Int64?
        /// What the welcome tells this peer of the devices here (a Mac's to a phone: its own
        /// record, then its boxes); nil sends none.
        package var directory: ((DeviceRecord) -> [DeviceRecord]?)?
        /// A paused device is welcomed (after its proof) for the service to park, instead of
        /// `bye paused`: a Mac's phone then hears at once when it's brought online.
        package var admitPaused = false

        package init(local: NetLocal, route: Binding.Route, peer: NetPeerFacts, book: DeviceBook, tickets: ResumeTickets) {
            self.local = local
            self.route = route
            self.peer = peer
            self.book = book
            self.tickets = tickets
        }
    }

    package struct Client {
        package var local: NetLocal
        package var route: Binding.Route
        package var peer: NetPeerFacts
        package var book: DeviceBook
        /// The device this side dialled: the challenge must name it.
        package var server: UUID
        package var service: String
        package var resume: NetControl.Resume?
        package var credit = NetSession.initialCredit
        /// Who this device is, for a server without its record (a box being claimed, the Add
        /// device window, the SSH upgrade).
        package var enroll: NetControl.Enroll?
        /// This device's own Tailscale user (its Status): a server pinned over SSH takes its first
        /// node key only from a WhoIs of this user, after its proof.
        package var ownUser: Int64?
        /// 0.3.13, a link: the box's CLIs' hash this side holds, said in the hello (`NetControl.Hello`).
        package var clisHash: String?
        /// 0.3.13: the "/" lists this side holds by hash; nil: it says nothing (every list comes).
        package var commandLists: [String]?
        /// A box's claim, first contact: the server isn't in the book yet, so its challenge's
        /// device and identity key are only learned (`learned`); the hello goes with `enroll`, and
        /// the box answers `bye claim` (or `unknown`). Never a welcome: nothing is trusted here.
        package var learn = false
        /// Another of the owner's Macs, first contact (its Add device window is open): it isn't in
        /// the book yet, so its challenge's device and identity key are taken for this session
        /// only, with the node key from this side's own WhoIs. The hello goes with `enroll`; the
        /// welcome (once its owner Allowed) must prove that key. The caller pins it after
        /// (`pinned`); nothing is written to the book here.
        package var pinFirst = false
        /// How long the handshake may take (a first contact waits for the other's Allow card).
        package var window = NetSession.clientWindow
        /// 0.3.14, a link client: said in the hello (`NetControl.Hello.linkCaps`). Set only by a
        /// client that reads what it asks for (deflated frames: `LinkZip`).
        package var linkCaps: [String]?
        /// 0.3.14, a link client: its place in the box's revisions (`NetControl.Hello.linkEpoch`).
        package var linkEpoch: String?
        package var linkRev: Int?

        package init(local: NetLocal, route: Binding.Route, peer: NetPeerFacts, book: DeviceBook, server: UUID, service: String, resume: NetControl.Resume? = nil) {
            self.local = local
            self.route = route
            self.peer = peer
            self.book = book
            self.server = server
            self.service = service
            self.resume = resume
        }
    }

    package enum Role {
        case server(Server)
        case client(Client)
        /// Established on another process's side and handed over with its descriptor
        /// (`handedOver`): no handshake here, the peer as that side proved it.
        case handedOver
    }

    /// What a server makes of a hello from a device it has no record of.
    package enum Stranger: Sendable {
        case refuse(String)
        case enroll(DeviceRecord, commit: @Sendable (VerifiedPeer) -> Bool)
        /// Kept waiting for the owner's answer (the Mac's Allow card) for at most `seconds`, once
        /// its proof by the record's key held: `admit` with the record kept, or `refuse`.
        case hold(DeviceRecord, seconds: TimeInterval)
    }

    package enum State: Equatable {
        case handshaking
        case established(NetPeer)
        /// Ended: the reason this side gave or the peer's `bye`.
        case closed(String)
    }

    static let initialCredit = 512 << 10
    static let maxCredit = 64 << 20
    static let notSentLowWater = 16 << 10
    /// How long a server waits for the hello: the challenge's way out and the hello's way back
    /// over a relayed mobile path, with the phone's signing between (2 s refused the owner's
    /// phone on mobile data three times, 2026-12-06).
    package static let preAuthWindow: TimeInterval = 10
    /// How long a client waits for the welcome (as the SSH route's 20 s handshake).
    package static let clientWindow: TimeInterval = 20

    package private(set) var state = State.handshaking {
        didSet { if case .established(let peer) = state { established = peer } }
    }
    /// The peer once the session was established; kept after it closes, so a welcome read with
    /// the close in one go still says who it was (as the phone's `NetClientSession.established`).
    package private(set) var established: NetPeer?
    /// Server side: the cursors the client sent in its first message after the welcome.
    package private(set) var cursors: [String: JSONValue]?
    /// Server side: the hello as it came (who asked, for the journal and the pending list).
    package private(set) var hello: NetControl.Hello?
    /// The peer once its proof held.
    package private(set) var verified: VerifiedPeer?
    /// Server side: a node key the handshake kept for the peer (rotation), for the journal.
    package private(set) var nodeKeyAppend: DeviceBook.NodeKeyAppend?
    /// A learning client (`Client.learn`): the device and identity key the challenge named.
    package private(set) var learned: (device: UUID, identityKey: Data)?
    /// A learning client the box welcomed (it trusts this side already: allowed there): what it
    /// learned is the box's, to be pinned and proved by the next dial. The session still ends here.
    package private(set) var welcomedWhileLearning = false
    /// Server side: the device came in through its enroll (a record made now).
    package private(set) var enrolled = false
    /// Server side: a stranger's proven hello waiting for the owner (`Stranger.hold`).
    package var awaitingAllow: Bool { held != nil }
    /// The record a held stranger waits with.
    package var heldRecord: DeviceRecord? { held?.record }
    private var held: (server: Server, hello: NetControl.Hello, binding: Binding, record: DeviceRecord, peer: VerifiedPeer)?
    /// When the handshake gives up; nil once established.
    package private(set) var deadline: Date?
    /// Client side: the directory the welcome carried (a Mac's, to a phone).
    package private(set) var directory: [DeviceRecord]?
    /// The binding digest B once established: what a phone's raises sign over.
    package private(set) var bindingDigest: Data?
    /// The `n` of the last `pong` heard (a probe's answer), and of the last `ping` sent.
    package private(set) var lastPong: Int?
    private(set) var lastPing = 0

    private let fd: Int32
    private let role: Role
    private let clock: () -> Date
    private let random: (Int) -> Data
    private var decoder = NetFrameDecoder(preAuth: true)
    private var scheduler = NetScheduler(credit: 0)
    private var out = Data()
    private var nonceS = Data()
    private var binding: Binding?
    private var serverRecord: DeviceRecord?
    /// Server side: nothing has come since the welcome, so a `resume` may still.
    private var awaitingFirst = false

    /// Takes `fd` (a connected stream socket): made non-blocking, and for TCP, `TCP_NODELAY` and
    /// `TCP_NOTSENT_LOWAT` 16 KiB.
    package init(fd: Int32, role: Role, clock: @escaping () -> Date = { Date() }, random: @escaping (Int) -> Data = { secureRandom($0) }) {
        self.fd = fd
        self.role = role
        self.clock = clock
        self.random = random
        Sockets.setNonBlocking(fd)
        _ = kore_tcp_tune(fd, Int32(Self.notSentLowWater))
        switch role {
        case .server: deadline = clock().addingTimeInterval(Self.preAuthWindow)
        case .client(let client): deadline = clock().addingTimeInterval(client.window)
        case .handedOver: deadline = nil
        }
    }

    /// A session another process established and handed over (`detach`): `fd` as it left it,
    /// with the stream credit the peer had granted it. The peer is the one that side proved.
    package convenience init(handedOver fd: Int32, peer: NetPeer, credit: Int, clock: @escaping () -> Date = { Date() }) {
        self.init(fd: fd, role: .handedOver, clock: clock)
        decoder.preAuth = false
        scheduler.grant(credit)
        state = .established(peer)
    }

    /// Lets go of the descriptor without a `bye`, for another process to carry on
    /// (`init(handedOver:)`): only once established, nothing waiting to go, nothing half read.
    /// Its stream credit goes with it; this session is closed after.
    package func detach() -> (fd: Int32, credit: Int)? {
        guard case .established = state, out.isEmpty, scheduler.isEmpty, decoder.pending == 0, decoder.partialBytes == 0 else { return nil }
        let credit = scheduler.credit
        state = .closed("handed over")
        held = nil
        deadline = nil
        return (fd, credit)
    }

    deinit {
        if case .closed = state {} else { Sockets.closeFD(fd) }
    }

    /// Whether this side ended it by handing the descriptor over.
    var handedOff: Bool { state == .closed("handed over") }

    /// The server's challenge goes out; a client waits for it.
    package func start() {
        guard case .server(let server) = role, nonceS.isEmpty else { return }
        nonceS = random(Binding.nonceSize)
        let key = server.route == .tailnet ? server.local.signer.publicKey : nil
        control(.challenge(.init(route: server.route.rawValue, device: server.local.device, nonce: nonceS, identityKey: key)))
        flush()
    }

    /// Reads what's there, answers the handshake, writes what the socket takes; the messages
    /// that arrived for the service above.
    /// `reading` false: only writes what waits, nothing read (a receiver whose own output is
    /// full takes no more off the socket, and so gives no more credit back).
    package func pump(reading: Bool = true) -> [NetMessage] {
        guard !isClosed else { return [] }
        guard reading else {
            flush()
            return []
        }
        var inbox: [NetMessage] = []
        reading: while !isClosed {
            let bytes: [UInt8]
            do {
                bytes = try Sockets.read(fd, max: 64 << 10)
            } catch SocketError.timedOut {
                break reading
            } catch {
                end("closed")
                break reading
            }
            heard &+= bytes.count
            guard !bytes.isEmpty else {
                end("closed")
                break reading
            }
            let messages: [NetMessage]
            do {
                messages = try decoder.feed(Data(bytes))
            } catch {
                fail(NetControl.Reason.limit)
                break reading
            }
            for message in messages where !isClosed {
                if message.stream == NetFrame.controlStream {
                    handleControl(message.payload)
                } else if case .established = state {
                    awaitingFirst = false
                    inbox.append(message)
                } else {
                    fail(NetControl.Reason.protocolError)
                }
            }
        }
        // The deadline after the read: a hello that came in time is answered however late this
        // side got to it (a busy main thread).
        if let deadline, !isClosed, clock() >= deadline {
            fail(NetControl.Reason.timeout)
            return []
        }
        if case .established = state {
            let owed = decoder.takeStreamBytes()
            if owed > 0 { control(.credit(owed)) }
        }
        flush()
        return inbox
    }

    /// Queues a message for the service above; `stream` is any non-zero lane, kept on one queue
    /// while it has messages waiting.
    package func send(_ payload: Data, queue: NetFrame.Queue, stream: UInt32) throws {
        guard case .established = state else { throw NetSessionError.notEstablished }
        guard stream != NetFrame.controlStream else { throw NetSessionError.controlStream }
        guard payload.count <= NetFrame.maxMessage else { throw NetSessionError.tooLong }
        guard !scheduler.busy(stream, otherThan: queue) else { throw NetSessionError.streamOnOtherQueue }
        scheduler.enqueue(payload, queue: queue, stream: stream)
        flush()
    }

    /// Bytes read off the socket so far (whether a silent peer is still there).
    package private(set) var heard = 0

    /// Whether frames are waiting for the socket to take them.
    package var wantsWrite: Bool { !out.isEmpty || !scheduler.isEmpty }

    /// Something can go on the socket now. A write source or a poll for POLLOUT follows this, not
    /// `wantsWrite`: stream frames waiting for the peer's credit can't go, and a writable socket
    /// asked about them anyway wakes at once, again and again (2026-12-05: `kore pipe` at 90% CPU
    /// moving 2.7 MB/s). Credit comes on a read, which looks again.
    package var canWrite: Bool { !out.isEmpty || scheduler.canSend }

    /// Stream-queue bytes the peer will still take from this side.
    package var credit: Int { scheduler.credit }

    /// Bytes waiting to go: queued messages and the frame part the socket hasn't taken.
    package var backlog: Int { out.count + scheduler.queuedBytes.values.reduce(0, +) }

    /// The descriptor, for the owner's read and write sources; -1 once ended (its number may be
    /// another socket's by then).
    package var descriptor: Int32 { isClosed ? -1 : fd }

    /// Says `bye` (as far as the socket takes it) and ends.
    package func close(_ reason: String) { fail(reason) }

    /// Server side: established, and nothing has come since the welcome yet, so the client's
    /// cursors (`resume`) may still be on their way.
    package var awaitingCursors: Bool {
        guard case .established = state, case .server = role else { return false }
        return awaitingFirst
    }

    /// An on-demand probe (`{"t":"ping","n":…}` on the interactive queue): its `n`. The peer's
    /// `pong` sets `lastPong`.
    @discardableResult
    package func ping() -> Int? {
        guard case .established = state else { return nil }
        lastPing += 1
        control(.ping(lastPing))
        flush()
        return lastPing
    }

    private var isClosed: Bool {
        if case .closed = state { return true }
        return false
    }

    /// Writes whole frames while the socket says it's writable, one check per write.
    private func flush() {
        while !isClosed {
            if out.isEmpty {
                guard let frame = scheduler.next() else { return }
                out = frame.encoded
            }
            guard Sockets.wait(fd, write: true, timeoutMs: 0) else { return }
            let n: Int
            do {
                n = try out.withUnsafeBytes { try Sockets.writeSome(fd, $0) }
            } catch {
                end("closed")
                return
            }
            guard n > 0 else { return }
            out.dropFront(n)
        }
    }

    private func control(_ message: NetControl) {
        guard let bytes = try? message.encoded() else { return }
        scheduler.enqueue(bytes, queue: .interactive, stream: NetFrame.controlStream)
    }

    /// A hello was read off this server's connection: past that, a refusal says its reason.
    private var heardHello = false

    /// This side is a server that has read no hello yet: its peer is told nothing but the challenge.
    private var strangerOnly: Bool {
        guard case .server = role, case .handshaking = state else { return false }
        return !heardHello
    }

    /// This side ends it (no `bye` to a stranger, `strangerOnly`): `bye` goes after the interactive queue, and what the socket hasn't
    /// taken yet goes with the descriptor to `SocketEnd`, so a peer still writing gets it and
    /// reads to its end.
    private func fail(_ reason: String) {
        guard !isClosed else { return }
        // A server that hasn't read a hello says nothing past its challenge: a client that isn't
        // Kore (raw bytes, HTTP, TLS, a frame over the pre-auth cap, silence) hears no reason,
        // only the close. One whose hello it read is told why (`unknown`, `paused`, `version`).
        if !strangerOnly { control(.bye(reason)) }
        // What the socket takes now (most often all of it); the rest is owed.
        flush()
        var owed = out
        out = Data()
        while let frame = scheduler.next(), frame.queue == .interactive { owed.append(frame.encoded) }
        end(reason, owed: owed)
    }

    /// Ended: by the peer (it went, or said `bye`), or by this side with what's `owed` it.
    private func end(_ reason: String, owed: Data? = nil) {
        guard !isClosed else { return }
        state = .closed(reason)
        held = nil
        deadline = nil
        if let owed { SocketEnd.start(fd, owed: owed) } else { Sockets.closeFD(fd) }
    }

    private func handleControl(_ payload: Data) {
        guard let message = try? NetControl.decode(payload) else { return fail(NetControl.Reason.protocolError) }
        if case .bye(let reason) = message { return end("bye \(reason)") }
        switch (state, role, message) {
        case (.handshaking, .server(let server), .hello(let hello)):
            serverHello(server, hello)
        case (.handshaking, .client(let client), .challenge(let challenge)) where binding == nil:
            clientChallenge(client, challenge)
        case (.handshaking, .client(let client), .welcome(let welcome)) where binding != nil:
            clientWelcome(client, welcome)
        case (.established, .server, .resume(let held)) where awaitingFirst:
            awaitingFirst = false
            cursors = held
        case (.established, _, .credit(let n)):
            awaitingFirst = false
            scheduler.grant(n)
        case (.established, _, .ping(let n)):
            // A client with cursors sends them first: a ping before them means it has none.
            awaitingFirst = false
            control(.pong(n))
        case (.established, _, .pong(let n)):
            lastPong = n
        default:
            fail(NetControl.Reason.protocolError)
        }
    }

    private func serverHello(_ server: Server, _ hello: NetControl.Hello) {
        heardHello = true
        self.hello = hello
        guard hello.v == NetControl.version else { return fail(NetControl.Reason.version) }
        guard server.services[hello.service] != nil else { return fail(NetControl.Reason.service) }
        // Proof first: an unknown device, a bad proof and a paused device all look the same
        // (`bye unknown`) to a peer that hasn't proven itself.
        guard let binding = try? Binding(
            route: server.route.rawValue, nonceS: nonceS, nonceC: hello.nonce, deviceC: hello.device, deviceS: server.local.device,
            nodeKeyC: server.peer.nodeKey, nodeKeyS: server.local.nodeKey)
        else { return fail(NetControl.Reason.unknown) }
        // A book that can't be read now isn't "unknown" (a phone would show itself denied): try again.
        let known: DeviceRecord?
        do {
            known = try server.book.record(hello.device)
        } catch {
            return fail(NetControl.Reason.limit)
        }
        var commit: (@Sendable (VerifiedPeer) -> Bool)?
        let record: DeviceRecord
        let peer: VerifiedPeer
        if let known, let proven = IdentityProof.verify(hello.sig, binding: binding, side: .client, record: known) {
            guard !known.isPaused || server.admitPaused else { return fail(NetControl.Reason.paused) }
            record = known
            peer = proven
        } else if let known {
            // Its record's key doesn't prove it. Over SSH a Mac with a new identity key may take
            // it in its own record: its hello signed with the key its enroll names, the box's
            // check of its grant, then the proof against the record made with it.
            guard server.route == .ssh, let rekey = server.rekey, let enroll = hello.enroll, enroll.identityKey != known.identityKey,
                IdentityProof.verify(hello.sig, over: binding.digest, key: enroll.identityKey),
                case .enroll(let made, let keep)? = rekey(hello, known), made.id == known.id, made.identityKey == enroll.identityKey,
                let proven = IdentityProof.verify(hello.sig, binding: binding, side: .client, record: made)
            else { return fail(NetControl.Reason.unknown) }
            guard !known.isPaused || server.admitPaused else { return fail(NetControl.Reason.paused) }
            record = made
            peer = proven
            commit = keep
        } else {
            // A stranger's enroll names its key: the hello must be signed with it before
            // anything is noted about it.
            if let enroll = hello.enroll, !IdentityProof.verify(hello.sig, over: binding.digest, key: enroll.identityKey) {
                return fail(NetControl.Reason.unknown)
            }
            switch server.stranger?(hello) ?? .refuse(NetControl.Reason.unknown) {
            case .refuse(let reason): return fail(reason)
            case .hold(let made, let seconds):
                guard made.id == hello.device, let proven = IdentityProof.verify(hello.sig, binding: binding, side: .client, record: made) else {
                    return fail(NetControl.Reason.unknown)
                }
                held = (server, hello, binding, made, proven)
                verified = proven
                deadline = clock().addingTimeInterval(seconds)
                return
            case .enroll(let made, let keep):
                guard made.id == hello.device, let proven = IdentityProof.verify(hello.sig, binding: binding, side: .client, record: made) else {
                    return fail(NetControl.Reason.unknown)
                }
                record = made
                peer = proven
                commit = keep
            }
        }
        welcome(server, hello, binding: binding, record: record, peer: peer, commit: commit)
    }

    /// The owner's answer to a held stranger: `record` (as kept, with its abilities) is welcomed;
    /// nil refuses with `reason`.
    package func admit(_ record: DeviceRecord?, reason: String = NetControl.Reason.refused) {
        guard let held, case .handshaking = state else { return }
        self.held = nil
        guard let record, record.id == held.record.id, record.identityKey == held.record.identityKey else {
            fail(reason)
            return
        }
        enrolled = true
        welcome(held.server, held.hello, binding: held.binding, record: record, peer: held.peer, commit: { _ in true })
        flush()
    }

    private func welcome(
        _ server: Server, _ hello: NetControl.Hello, binding: Binding, record: DeviceRecord, peer: VerifiedPeer,
        commit: (@Sendable (VerifiedPeer) -> Bool)?
    ) {
        guard let entry = server.services[hello.service] else { return fail(NetControl.Reason.service) }
        let request = PolicyTable.Request(
            pair: .init(record.kind, server.local.kind), service: entry.policy, queue: entry.queue,
            path: PolicyTable.Path(rawValue: server.route.rawValue)!, abilities: record.abilities)
        guard case .allow(_, let granted) = PolicyTable.decide(request) else { return fail(NetControl.Reason.refused) }
        guard (1...Self.maxCredit).contains(hello.credit) else { return fail(NetControl.Reason.protocolError) }
        if let commit {
            guard commit(peer) else { return fail(NetControl.Reason.refused) }
            enrolled = true
        } else {
            guard adopt(peer, record: record, route: server.route, facts: server.peer, book: server.book, ownUser: server.ownUser) else {
                return fail(NetControl.Reason.proof)
            }
        }
        verified = peer
        guard let sig = try? IdentityProof.sign(binding, with: server.local.signer(for: record.id)) else { return fail(NetControl.Reason.proof) }
        let resumed = hello.ticket.map { server.tickets.redeem($0, for: record.id) } ?? false
        let ticket = server.tickets.issue(for: record.id)
        scheduler.grant(hello.credit)
        let rev = (try? server.book.read().rev) ?? 0
        // The digest every raise on this session signs over.
        bindingDigest = binding.digest
        control(.welcome(.init(
            sig: sig, credit: server.credit, ticket: ticket, resumed: resumed, abilities: granted, devicesRev: rev,
            directory: server.directory?(record))))
        self.binding = binding
        decoder.preAuth = false
        deadline = nil
        awaitingFirst = true
        state = .established(NetPeer(record: record, abilities: granted, service: hello.service, resumed: resumed, ticket: ticket))
    }

    private func clientChallenge(_ client: Client, _ challenge: NetControl.Challenge) {
        guard challenge.v == NetControl.version else { return fail(NetControl.Reason.version) }
        guard challenge.route == client.route.rawValue, client.learn || client.pinFirst || challenge.device == client.server else {
            return fail(NetControl.Reason.proof)
        }
        var record: DeviceRecord?
        if client.pinFirst {
            // Never over SSH, never without saying who this side is, and never a device the book
            // already holds under another key.
            guard client.route == .tailnet, client.enroll != nil, let key = challenge.identityKey, !key.isEmpty,
                  challenge.device != client.local.device
            else { return fail(NetControl.Reason.proof) }
            if let held = try? client.book.record(challenge.device), held.identityKey != key { return fail(NetControl.Reason.proof) }
            learned = (challenge.device, key)
            record = DeviceRecord(
                id: challenge.device, name: "Mac", kind: .mac, abilities: [.read, .ask, .run], owner: true, identityKey: key,
                nodeKeys: [client.peer.nodeKey], userId: client.peer.userId, tags: client.peer.tags, fqdn: "", added: clock())
        } else if client.learn {
            guard client.route == .tailnet, client.enroll != nil, let key = challenge.identityKey, !key.isEmpty else { return fail(NetControl.Reason.proof) }
            learned = (challenge.device, key)
        } else {
            // A book that can't be read now isn't a server this side never knew: try again.
            let read: DeviceRecord??
            do { read = try client.book.record(client.server) } catch { read = nil }
            guard let found = read else { return fail(NetControl.Reason.limit) }
            guard let pinned = found else { return fail(NetControl.Reason.unknown) }
            record = pinned
        }
        let nonceC = random(Binding.nonceSize)
        guard let binding = try? Binding(
            route: client.route.rawValue, nonceS: challenge.nonce, nonceC: nonceC, deviceC: client.local.device, deviceS: challenge.device,
            nodeKeyC: client.local.nodeKey, nodeKeyS: client.peer.nodeKey),
              let sig = try? IdentityProof.sign(binding, with: client.local.signer(for: challenge.device))
        else { return fail(NetControl.Reason.proof) }
        self.binding = binding
        serverRecord = record
        control(.hello(.init(
            service: client.service, device: client.local.device, nonce: nonceC, sig: sig, credit: client.credit, ticket: client.resume?.ticket,
            enroll: client.enroll, clisHash: client.clisHash, commandLists: client.commandLists, linkCaps: client.linkCaps,
            linkEpoch: client.linkEpoch, linkRev: client.linkRev)))
        // The welcome and the service's first messages may come in one read: past the challenge
        // the client reads whole frames (the server it dialled is the one its book pins, and the
        // welcome's proof decides within `clientWindow`). A learning client trusts nothing: it
        // stays on pre-auth frames for the box's one `bye`.
        decoder.preAuth = client.learn
        if client.learn {
            decoder.expectAnotherPreAuthFrame()
            // A box that trusts this Mac already welcomes it, and its service's frames follow at
            // once (E1, mybox: they ended the session as "limit" before the welcome was read).
            decoder.holdAfterOne = true
        }
    }

    private func clientWelcome(_ client: Client, _ welcome: NetControl.Welcome) {
        if client.learn, learned != nil { welcomedWhileLearning = true }
        guard let binding, let record = serverRecord else { return fail(NetControl.Reason.protocolError) }
        guard welcome.v == NetControl.version else { return fail(NetControl.Reason.version) }
        guard let peer = IdentityProof.verify(welcome.sig, binding: binding, side: .server, record: record),
              adopt(peer, record: record, route: client.route, facts: client.peer, book: client.book, ownUser: client.ownUser)
        else { return fail(NetControl.Reason.proof) }
        verified = peer
        guard (1...Self.maxCredit).contains(welcome.credit) else { return fail(NetControl.Reason.protocolError) }
        scheduler.grant(welcome.credit)
        decoder.preAuth = false
        deadline = nil
        bindingDigest = binding.digest
        directory = welcome.directory
        state = .established(
            NetPeer(
                record: record, abilities: welcome.abilities, service: client.service, resumed: welcome.resumed, ticket: welcome.ticket,
                devicesRev: welcome.devicesRev))
        if let cursors = client.resume?.cursors, !cursors.isEmpty { control(.resume(cursors)) }
    }

    /// The peer's node key is one its record holds, or (rotation) it's kept now: a valid proof
    /// and a same-user WhoIs. The SSH route has no node keys to check.
    private func adopt(_ peer: VerifiedPeer, record: DeviceRecord, route: Binding.Route, facts: NetPeerFacts, book: DeviceBook, ownUser: Int64?) -> Bool {
        if route == .ssh { return facts.nodeKey == Binding.Route.sshNodeKey }
        if record.nodeKeys.contains(peer.nodeKey) { return true }
        guard let outcome = try? book.appendNodeKey(peer, whoisUserId: facts.userId, whoisTags: facts.tags, ownUser: ownUser, cap: facts.cap) else {
            return false
        }
        nodeKeyAppend = outcome
        return true
    }
}
