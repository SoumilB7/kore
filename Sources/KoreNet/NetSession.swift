import Foundation
import KoreHostSys
import KoreTrust
import Tailnet

package struct NetLocal: Sendable {
    package var device: UUID
    package var kind: NodeKind
    package var nodeKey: String
    package var signer: any IdentitySigner

    package init(device: UUID, kind: NodeKind, nodeKey: String, signer: any IdentitySigner) {
        self.device = device
        self.kind = kind
        self.nodeKey = nodeKey
        self.signer = signer
    }

    package func signer(for peer: UUID) -> any IdentitySigner { (signer as? any PeerSigner)?.signer(for: peer) ?? signer }
}

package struct NetPeerFacts: Sendable, Equatable {
    package var nodeKey: String
    package var userId: Int64?
    package var tags: [String]
    package var cap: Ability?

    package init(nodeKey: String, userId: Int64?, tags: [String] = [], cap: Ability? = nil) {
        self.nodeKey = nodeKey
        self.userId = userId
        self.tags = tags
        self.cap = cap
    }

    package static let ssh = NetPeerFacts(nodeKey: Binding.Route.sshNodeKey, userId: nil)
}

package struct NetPeer: Equatable, Sendable {
    package var record: DeviceRecord
    package var abilities: Ability
    package var service: String
    package var resumed: Bool
    package var ticket: Data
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

package final class NetSession {
    package struct Server {
        package var local: NetLocal
        package var route: Binding.Route
        package var peer: NetPeerFacts
        package var book: DeviceBook
        package var services = ServiceTable.v1
        package var tickets: ResumeTickets
        package var credit = NetSession.initialCredit
        package var stranger: ((NetControl.Hello) -> Stranger)?
        package var rekey: ((NetControl.Hello, DeviceRecord) -> Stranger?)?
        package var ownUser: Int64?
        package var directory: ((DeviceRecord) -> [DeviceRecord]?)?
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
        package var server: UUID
        package var service: String
        package var resume: NetControl.Resume?
        package var credit = NetSession.initialCredit
        package var enroll: NetControl.Enroll?
        package var ownUser: Int64?
        package var clisHash: String?
        package var commandLists: [String]?
        package var learn = false
        package var pinFirst = false
        package var window = NetSession.clientWindow
        package var linkCaps: [String]?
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
        case handedOver
    }

    package enum Stranger: Sendable {
        case refuse(String)
        case enroll(DeviceRecord, commit: @Sendable (VerifiedPeer) -> Bool)
        case hold(DeviceRecord, seconds: TimeInterval)
    }

    package enum State: Equatable {
        case handshaking
        case established(NetPeer)
        case closed(String)
    }

    static let initialCredit = 512 << 10
    static let maxCredit = 64 << 20
    static let notSentLowWater = 16 << 10
    package static let preAuthWindow: TimeInterval = 10
    package static let clientWindow: TimeInterval = 20

    package private(set) var state = State.handshaking {
        didSet { if case .established(let peer) = state { established = peer } }
    }
    package private(set) var established: NetPeer?
    package private(set) var cursors: [String: JSONValue]?
    package private(set) var hello: NetControl.Hello?
    package private(set) var verified: VerifiedPeer?
    package private(set) var nodeKeyAppend: DeviceBook.NodeKeyAppend?
    package private(set) var learned: (device: UUID, identityKey: Data)?
    package private(set) var welcomedWhileLearning = false
    package private(set) var enrolled = false
    package var awaitingAllow: Bool { held != nil }
    package var heldRecord: DeviceRecord? { held?.record }
    private var held: (server: Server, hello: NetControl.Hello, binding: Binding, record: DeviceRecord, peer: VerifiedPeer)?
    package private(set) var deadline: Date?
    package private(set) var directory: [DeviceRecord]?
    package private(set) var bindingDigest: Data?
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
    private var awaitingFirst = false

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

    package convenience init(handedOver fd: Int32, peer: NetPeer, credit: Int, clock: @escaping () -> Date = { Date() }) {
        self.init(fd: fd, role: .handedOver, clock: clock)
        decoder.preAuth = false
        scheduler.grant(credit)
        state = .established(peer)
    }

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

    var handedOff: Bool { state == .closed("handed over") }

    package func start() {
        guard case .server(let server) = role, nonceS.isEmpty else { return }
        nonceS = random(Binding.nonceSize)
        let key = server.route == .tailnet ? server.local.signer.publicKey : nil
        control(.challenge(.init(route: server.route.rawValue, device: server.local.device, nonce: nonceS, identityKey: key)))
        flush()
    }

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

    package func send(_ payload: Data, queue: NetFrame.Queue, stream: UInt32) throws {
        guard case .established = state else { throw NetSessionError.notEstablished }
        guard stream != NetFrame.controlStream else { throw NetSessionError.controlStream }
        guard payload.count <= NetFrame.maxMessage else { throw NetSessionError.tooLong }
        guard !scheduler.busy(stream, otherThan: queue) else { throw NetSessionError.streamOnOtherQueue }
        scheduler.enqueue(payload, queue: queue, stream: stream)
        flush()
    }

    package private(set) var heard = 0

    package var wantsWrite: Bool { !out.isEmpty || !scheduler.isEmpty }

    package var canWrite: Bool { !out.isEmpty || scheduler.canSend }

    package var credit: Int { scheduler.credit }

    package var backlog: Int { out.count + scheduler.queuedBytes.values.reduce(0, +) }

    package var descriptor: Int32 { isClosed ? -1 : fd }

    package func close(_ reason: String) { fail(reason) }

    package var awaitingCursors: Bool {
        guard case .established = state, case .server = role else { return false }
        return awaitingFirst
    }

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

    private var heardHello = false

    private var strangerOnly: Bool {
        guard case .server = role, case .handshaking = state else { return false }
        return !heardHello
    }

    private func fail(_ reason: String) {
        guard !isClosed else { return }
        if !strangerOnly { control(.bye(reason)) }
        flush()
        var owed = out
        out = Data()
        while let frame = scheduler.next(), frame.queue == .interactive { owed.append(frame.encoded) }
        end(reason, owed: owed)
    }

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
        guard let binding = try? Binding(
            route: server.route.rawValue, nonceS: nonceS, nonceC: hello.nonce, deviceC: hello.device, deviceS: server.local.device,
            nodeKeyC: server.peer.nodeKey, nodeKeyS: server.local.nodeKey)
        else { return fail(NetControl.Reason.unknown) }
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
        decoder.preAuth = client.learn
        if client.learn {
            decoder.expectAnotherPreAuthFrame()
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
