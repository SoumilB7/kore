import Foundation
import KoreHostSys
import KoreNet
import KoreTrust
import LinkProtocol
import Tailnet
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#elseif canImport(Musl)
import Musl
#endif

@MainActor
package final class HostNet {
    nonisolated package static let port = NetListener.port
    package static let interface = "tailscale0"
    package static let maxHandshakes = 16
    static let maxSSHHandshakes = 4
    static let maxSSHWaiting = 16
    private var sshWaiting: [Int32] = []

    func handshaking(_ route: Binding.Route) -> Int { handshakes.values.filter { $0.route == route }.count }

    unowned let host: HostDaemon
    package private(set) var tailnet: (any Tailnet)?
    package private(set) var userspace = false
    package let identity: BoxIdentity
    private let limiter: PreAuthLimiter
    private let tickets = ResumeTickets()
    package var port: UInt16

    package private(set) var bound: [String] = []
    private var listeners: [(fd: Int32, source: DispatchSourceRead)] = []
    private var handoffs: [Handoff] = []
    var firstListener: Int32? { listeners.first?.fd }

    private final class Handoff: @unchecked Sendable {
        let socket: TailnetListenSocket
        private let lock = NSLock()
        private var shut = false
        private var released = false
        init(_ socket: TailnetListenSocket) { self.socket = socket }
        var open: Bool { lock.withLock { !shut } }
        func close() {
            lock.withLock {
                guard !shut else { return }
                shut = true
                guard !released else { return }
                HostNet.handoffCalls(ObjectIdentifier(self), "shutdown")
                _ = shutdown(socket.fd, Int32(SHUT_RDWR))
            }
        }
        func release() {
            lock.withLock {
                guard !released else { return }
                released = true
                HostNet.handoffCalls(ObjectIdentifier(self), "close")
                Sockets.closeFD(socket.fd)
            }
        }
    }
    private var boundIndex: Int32 = 0
    var interfaceIndex: () -> Int32 = {
        #if os(Linux)
        kore_interface_index(HostNet.interface)
        #else
        0
        #endif
    }
    package private(set) var binds = 0
    package private(set) var selfNode: TailnetStatus.SelfNode?
    private(set) var bindProblem: String?
    private var netlink: (fd: Int32, source: DispatchSourceRead)?
    private var busWatch: Task<Void, Never>?
    package private(set) var choice: TailnetChooser.Choice?
    private var busRetry: (@MainActor () -> Void)?
    private var busTries = 0
    private var busGeneration = 0
    static let busBackoff: [TimeInterval] = [1, 2, 5, 10, 30, 60]
    package var later: @MainActor (TimeInterval, @escaping @MainActor @Sendable () -> Void) -> @MainActor () -> Void = { delay, work in
        let item = DispatchWorkItem { MainActor.assumeIsolated { work() } }
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: item)
        return { item.cancel() }
    }
    package var retrying: Bool { busRetry != nil }
    private var ssh: (fd: Int32, source: DispatchSourceRead)?
    private var handshakes: [ObjectIdentifier: Handshake] = [:]
    package private(set) var whoising = 0
    private var whoisingFrom: [String: Int] = [:]
    private var reading = false
    private var readAgain = false
    private var readWaiters: [CheckedContinuation<Void, Never>] = []
    private var joins = 0

    private final class Handshake {
        let session: NetSession
        let route: Binding.Route
        let facts: NetPeerFacts
        let remote: String?
        var read: DispatchSourceRead?
        var deadline: DispatchSourceTimer?
        var heard = false
        var quietEnd = false
        var watched: Int32 = -1

        func look() {
            guard !heard, !quietEnd, watched >= 0 else { return }
            var byte: UInt8 = 0
            let peeked = recv(watched, &byte, 1, Int32(MSG_PEEK | MSG_DONTWAIT))
            if peeked > 0 {
                heard = true
            } else if peeked == 0 || (errno != EAGAIN && errno != EWOULDBLOCK && errno != EINTR) {
                quietEnd = true
            }
        }
        init(session: NetSession, route: Binding.Route, facts: NetPeerFacts, remote: String?) {
            self.session = session
            self.route = route
            self.facts = facts
            self.remote = remote
        }
        func cancel() {
            watched = -1
            read?.cancel()
            read = nil
            deadline?.cancel()
            deadline = nil
        }
    }

    package init(host: HostDaemon, identity: BoxIdentity, port: UInt16 = HostNet.port, limiter: PreAuthLimiter = PreAuthLimiter()) {
        self.host = host
        self.identity = identity
        self.port = port
        self.limiter = limiter
    }

    package func start() { openSSH() }

    package func join(_ tailnet: any Tailnet, userspace: Bool = false, choice: TailnetChooser.Choice? = nil) {
        guard self.tailnet == nil else { return }
        joins += 1
        self.tailnet = tailnet
        self.userspace = userspace
        self.choice = choice
        watchInterfaces()
        rebind()
    }

    package func leave() {
        joins += 1
        closeListeners()
        bindProblem = nil
        try? FileManager.default.removeItem(at: host.paths.netState)
        netlink?.source.cancel()
        netlink = nil
        stopWaiting()
        tailnet = nil
        userspace = false
        selfNode = nil
        choice = nil
        for (key, shake) in handshakes where shake.route == .tailnet {
            shake.cancel()
            shake.session.close(NetControl.Reason.off)
            handshakes[key] = nil
        }
    }

    package var listening: Bool { !listeners.isEmpty || !handoffs.isEmpty }

    package func unavailable(_ why: String) {
        bindProblem = why
        writeState(BoxTailnet.unavailablePrefix + why)
    }

    package func choosing() { writeState("not listening: choosing a tailnet") }
    package var watching: Bool { netlink != nil || busWatch != nil || busRetry != nil }

    package func stop() {
        leave()
        ssh?.source.cancel()
        ssh = nil
        for fd in sshWaiting { close(fd) }
        sshWaiting = []
        unlink(host.paths.netSocket.path)
        for shake in handshakes.values {
            shake.cancel()
            shake.session.close(NetControl.Reason.off)
        }
        handshakes = [:]
    }

    nonisolated package static func addresses(_ status: TailnetStatus) throws -> [String] {
        guard status.backendState == .running, let me = status.selfNode, !me.tailscaleIPs.isEmpty else { return [] }
        try NetListener.check(me.tailscaleIPs, allowed: Set(me.tailscaleIPs))
        return me.tailscaleIPs
    }

    // A tailscaled restart makes a new tailscale0: a socket bound to the old interface index hears nothing.
    nonisolated static func keeps(want: [String], bound: [String], listening: Bool, boundIndex: Int32, index: Int32) -> Bool {
        listening && want == bound && boundIndex == index
    }

    nonisolated(unsafe) package static var counting: @Sendable (Bool) -> Void = { _ in }
    nonisolated(unsafe) package static var handoffCalls: @Sendable (ObjectIdentifier, String) -> Void = { _, _ in }

    package func rebind() {
        guard let tailnet else { return closeListeners() }
        guard !reading else { return readAgain = true }
        reading = true
        let mine = joins
        let (userspace, had, listening, port) = (self.userspace, bound, !handoffs.isEmpty, self.port)
        let counting = Self.counting
        counting(true)
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            defer { DispatchQueue.main.async { counting(false) } }
            let read = Result { try tailnet.status() }
            var made: Result<[TailnetListenSocket], any Error>?
            if userspace, case .success(let status) = read, let want = try? Self.addresses(status), !want.isEmpty, !(listening && want == had) {
                made = Result { try tailnet.listen(port: port) }
            }
            let listened = made
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard let self else {
                        if case .success(let sockets)? = listened { for socket in sockets { Sockets.closeFD(socket.fd) } }
                        return
                    }
                    self.reading = false
                    if mine == self.joins, self.tailnet != nil {
                        self.apply(read, listened: listened)
                    } else if case .success(let sockets)? = listened {
                        for socket in sockets { Sockets.closeFD(socket.fd) }
                    }
                    if self.readAgain {
                        self.readAgain = false
                        if self.tailnet != nil { return self.rebind() }
                    }
                    let waiting = self.readWaiters
                    self.readWaiters = []
                    for waiter in waiting { waiter.resume() }
                }
            }
        }
    }

    package func settled() async {
        guard reading else { return }
        await withCheckedContinuation { readWaiters.append($0) }
    }

    private func apply(_ read: Result<TailnetStatus, any Error>, listened: Result<[TailnetListenSocket], any Error>? = nil) {
        func drop() { if case .success(let sockets)? = listened { for socket in sockets { Sockets.closeFD(socket.fd) } } }
        let status: TailnetStatus
        switch read {
        case .success(let got):
            status = got
        case .failure(let error):
            drop()
            if !bound.isEmpty { HostJournal.note("korenet closed", ["reason": "\(error)"]) }
            closeListeners()
            selfNode = nil
            noteProblem("Tailscale isn't answering (\(error))")
            if !userspace, choice == .installed, host.installedTailscaleWentDown() {
                choice = .stopped
                return
            }
            return waitForTailnet()
        }
        if userspace { host.ownStatus(status) }
        let before = selfNode?.publicKey
        selfNode = status.selfNode
        // Announce the node key only once the port accepts, or a Mac dials, fails and falls back to SSH.
        let keyChanged = selfNode?.publicKey != before && selfNode?.publicKey != nil
        let want: [String]
        do {
            want = try Self.addresses(status)
        } catch {
            drop()
            HostJournal.note("korenet refused", ["reason": "\(error)"])
            closeListeners()
            noteProblem("\(error)")
            return
        }
        if userspace { return applyUserspace(status, want: want, keyChanged: keyChanged, listened: listened) }
        if status.backendState == .running, let key = selfNode?.publicKey, key != host.installedNodeKey { host.installedNodeKey = key }
        if status.backendState == .running { host.ownStillListed(status) }
        noteChoice(TailnetChooser.choose(.state(status.backendState)))
        let index = interfaceIndex()
        if Self.keeps(want: want, bound: bound, listening: !listeners.isEmpty, boundIndex: boundIndex, index: index) {
            if keyChanged { host.netNodeChanged() }
            return stopWaiting()
        }
        closeListeners()
        guard !want.isEmpty else {
            noteProblem("Tailscale is \(status.backendState.rawValue)")
            return waitForTailnet()
        }
        #if os(Linux)
        let device: String? = index > 0 ? Self.interface : nil
        // Userspace Tailscale has no tun interface: its addresses can't be bound by this kernel.
        guard device != nil else {
            stopWaiting()
            return noteProblem("no \(Self.interface) interface")
        }
        #else
        let device: String? = nil
        #endif
        boundIndex = index
        var fds: [Int32] = []
        for address in want {
            var fd = device.map { kore_listen_on(address, port, $0, 16) } ?? kore_listen_on(address, port, nil, 16)
            if fd < 0, errno == EPERM, device != nil {
                fd = kore_listen_on(address, port, nil, 16)
                if fd >= 0 { HostJournal.note("korenet bound by address", ["address": address, "reason": "SO_BINDTODEVICE not permitted"]) }
            }
            guard fd >= 0 else {
                let code = errno
                for open in fds { close(open) }
                let why = code == EADDRINUSE ? "port \(port) in use" : String(cString: strerror(code))
                HostJournal.note("korenet bind failed", ["address": address, "port": "\(port)", "reason": why])
                return noteProblem(why)
            }
            fds.append(fd)
        }
        bindProblem = nil
        writeState("listening " + want.joined(separator: ",") + " port \(fds.first.flatMap(Sockets.localPort) ?? port)")
        bound = want
        binds += 1
        for fd in fds {
            let source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: .main)
            source.setEventHandler { [weak self] in MainActor.assumeIsolated { self?.acceptAll(fd) } }
            source.setCancelHandler { close(fd) }
            source.resume()
            listeners.append((fd, source))
        }
        host.netNodeChanged()
        stopWaiting()
        HostJournal.note("korenet listening", ["addresses": want.joined(separator: ","), "port": "\(port)"])
    }

    private func applyUserspace(_ status: TailnetStatus, want: [String], keyChanged: Bool, listened: Result<[TailnetListenSocket], any Error>?) {
        if !handoffs.isEmpty, want == bound, listened == nil {
            if keyChanged { host.netNodeChanged() }
            return
        }
        closeListeners()
        guard !want.isEmpty else {
            if case .success(let sockets)? = listened { for socket in sockets { Sockets.closeFD(socket.fd) } }
            return noteProblem("kore-tailnet is \(status.backendState.rawValue)")
        }
        let sockets: [TailnetListenSocket]
        switch listened {
        case .success(let made)?:
            sockets = made
        case .failure(let error)?:
            HostJournal.note("korenet listen failed", ["reason": "\(error)", "tailnet": "kore"])
            return noteProblem("\(error)")
        case nil:
            return rebind()
        }
        bindProblem = nil
        writeState("listening " + want.joined(separator: ",") + " port \(port) (kore-tailnet)")
        bound = want
        binds += 1
        for socket in sockets { serve(socket) }
        host.netNodeChanged()
        HostJournal.note("korenet listening", ["addresses": want.joined(separator: ","), "port": "\(port)", "tailnet": "kore"])
    }

    private func serve(_ socket: TailnetListenSocket) {
        let handoff = Handoff(socket)
        handoffs.append(handoff)
        Thread.detachNewThread { [weak self] in
            defer { handoff.release() }
            while handoff.open {
                guard let (fd, remote) = try? socket.accept() else {
                    DispatchQueue.main.async {
                        MainActor.assumeIsolated {
                            guard let self, handoff.open, self.handoffs.contains(where: { $0 === handoff }) else { return }
                            self.host.ownTailnetEnded()
                        }
                    }
                    return
                }
                DispatchQueue.main.async {
                    MainActor.assumeIsolated {
                        guard let self, handoff.open, self.handoffs.contains(where: { $0 === handoff }) else { return Sockets.closeFD(fd) }
                        self.admit(fd, remote: remote)
                    }
                }
            }
        }
    }

    private func noteProblem(_ why: String) {
        bindProblem = why
        writeState("not listening: " + why)
    }

    private func writeState(_ line: String) {
        try? HostPaths.privateFile(Data((line + "\n").utf8), to: host.paths.netState)
    }

    private func closeListeners() {
        for listener in listeners {
            listener.source.cancel()
        }
        listeners = []
        for handoff in handoffs { handoff.close() }
        handoffs = []
        bound = []
    }

    private func watchInterfaces() {
        if userspace { return watchBus() }
        #if os(Linux)
        let fd = kore_netlink_open()
        guard fd >= 0 else { return }
        let source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: .main)
        source.setEventHandler { [weak self] in
            MainActor.assumeIsolated {
                guard let self else { return }
                if kore_netlink_drain(fd, Self.interface, self.boundIndex) != 0 { self.rebind() }
            }
        }
        source.setCancelHandler { close(fd) }
        source.resume()
        netlink = (fd, source)
        #endif
    }

    private func waitForTailnet() {
        guard !userspace, tailnet != nil, busWatch == nil, busRetry == nil else { return }
        watchBus()
    }

    private func stopWaiting() {
        busGeneration += 1
        busWatch?.cancel()
        busWatch = nil
        busRetry?()
        busRetry = nil
        busTries = 0
    }

    private func watchBus() {
        guard let tailnet else { return }
        busGeneration += 1
        let mine = busGeneration
        let events = tailnet.events()
        busWatch = Task { [weak self] in
            for await event in events {
                guard let self else { return }
                switch event {
                case .state, .loginFinished: self.busTries = 0
                case .status where self.userspace && !self.listening: break
                default: continue
                }
                self.rebind()
            }
            self?.busEnded(mine)
        }
    }

    private func busEnded(_ generation: Int) {
        guard generation == busGeneration, !Task.isCancelled else { return }
        busWatch = nil
        guard !userspace, tailnet != nil, !listening else { return }
        let wait = Self.busBackoff[min(busTries, Self.busBackoff.count - 1)]
        busTries += 1
        busRetry = later(wait) { [weak self] in
            guard let self else { return }
            self.busRetry = nil
            guard self.tailnet != nil, !self.listening else { return }
            self.waitForTailnet()
        }
    }

    private func noteChoice(_ now: TailnetChooser.Choice) {
        guard now != choice else { return }
        let was = choice
        if let was { HostJournal.note("korenet choice", ["tailnet": "tailscale", "choice": "\(now)", "was": "\(was)"]) }
        choice = now
        if was == .installed, now == .stopped || now == .signedOut { host.installedTailscaleWentDown() }
    }

    private func acceptAll(_ listener: Int32) {
        while true {
            // Set close-on-exec at once: spawned gh, git and CLI children must never inherit the socket.
            let fd = Sockets.accept(listener)
            guard fd >= 0 else { return }
            admit(fd, remote: Sockets.peerAddress(fd)?.description)
        }
    }

    private func admit(_ fd: Int32, remote: String?) {
        guard handshaking(.tailnet) + whoising < Self.maxHandshakes, let remote,
            underway(from: remote) + whoisingFrom[remote, default: 0] < limiter.atOnce, limiter.admit(remote)
        else { return Sockets.closeFD(fd) }
        whoisThenGreet(fd, remote: remote)
    }

    private func whoisThenGreet(_ fd: Int32, remote: String) {
        guard let tailnet else { return Sockets.closeFD(fd) }
        whoising += 1
        whoisingFrom[remote, default: 0] += 1
        let mine = joins
        let counting = Self.counting
        counting(true)
        DispatchQueue.global(qos: .userInitiated).async {
            defer { DispatchQueue.main.async { counting(false) } }
            let who = try? tailnet.whois(remote)
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    self.whoising -= 1
                    let left = self.whoisingFrom[remote, default: 1] - 1
                    self.whoisingFrom[remote] = left > 0 ? left : nil
                    guard mine == self.joins, self.tailnet != nil else { return Sockets.closeFD(fd) }
                    guard let who else {
                        HostJournal.note("korenet refused", ["from": remote, "reason": "whois"])
                        return Sockets.closeFD(fd)
                    }
                    self.greet(fd, route: .tailnet, facts: Self.facts(who), whois: who, remote: remote)
                }
            }
        }
    }

    nonisolated static func facts(_ who: TailnetWhoIs) -> NetPeerFacts {
        NetPeerFacts(
            nodeKey: who.node.key, userId: who.userId, tags: who.node.tags, cap: AppCap.abilities(capMap: who.capMap, tagged: !who.node.tags.isEmpty))
    }

    package func greet(_ fd: Int32, route: Binding.Route, facts: NetPeerFacts, whois: TailnetWhoIs?, remote: String? = nil) {
        let nodeKey = route == .ssh ? Binding.Route.sshNodeKey : (selfNode?.publicKey ?? "")
        guard !nodeKey.isEmpty else { return Sockets.closeFD(fd) }
        if route == .tailnet {
            let mine = handshakes.values.filter { $0.route == .tailnet && $0.facts.nodeKey == facts.nodeKey }.count
            guard mine < limiter.atOnce, remote.map({ underway(from: $0) < limiter.atOnce }) ?? true else { return Sockets.closeFD(fd) }
        }
        let local = NetLocal(device: identity.device, kind: .box, nodeKey: nodeKey, signer: identity.signer)
        var setup = NetSession.Server(local: local, route: route, peer: facts, book: host.devices.book, tickets: tickets)
        setup.ownUser = selfNode?.owner
        setup.stranger = { [weak self] hello in
            MainActor.assumeIsolated { self?.stranger(hello, route: route, facts: facts, whois: whois) ?? .refuse(NetControl.Reason.unknown) }
        }
        if route == .ssh {
            setup.rekey = { [weak self] hello, known in MainActor.assumeIsolated { self?.rekey(hello, known) } }
        }
        let session = NetSession(fd: fd, role: .server(setup), clock: host.now)
        let shake = Handshake(session: session, route: route, facts: facts, remote: remote)
        let key = ObjectIdentifier(shake)
        handshakes[key] = shake
        // The session owns and closes fd; the dispatch source watches its own dup, closed on cancel.
        guard let watched = Sockets.duplicate(fd) else {
            handshakes[key] = nil
            return session.close(NetControl.Reason.limit)
        }
        let read = DispatchSource.makeReadSource(fileDescriptor: watched, queue: .main)
        shake.watched = watched
        read.setEventHandler { [weak self] in
            MainActor.assumeIsolated {
                self?.handshakes[key]?.look()
                self?.advance(key)
            }
        }
        read.setCancelHandler { close(watched) }
        let timer = DispatchSource.makeTimerSource(queue: .main)
        timer.schedule(deadline: .now() + NetSession.preAuthWindow + 0.05)
        timer.setEventHandler { [weak self] in MainActor.assumeIsolated { self?.advance(key) } }
        shake.read = read
        shake.deadline = timer
        session.start()
        read.resume()
        timer.resume()
        if case .closed = session.state { advance(key) }
    }

    private func advance(_ key: ObjectIdentifier) {
        guard let shake = handshakes[key] else { return }
        _ = shake.session.pump()
        switch shake.session.state {
        case .handshaking:
            return
        case .closed(let reason):
            shake.look()
            shake.cancel()
            handshakes[key] = nil
            let probe = shake.quietEnd && !shake.heard
            let slow = reason == NetControl.Reason.timeout && known(shake)
            if let remote = shake.remote {
                if probe { limiter.refund(remote, .probe) } else if slow { limiter.refund(remote, .slow) }
            }
            if !probe || reason == NetControl.Reason.timeout || reason == NetControl.Reason.limit { refused(shake, reason) }
        case .established(let peer):
            shake.cancel()
            handshakes[key] = nil
            if let remote = shake.remote, !peer.record.isPaused { limiter.refund(remote, .proven) }
            established(shake, peer)
        }
        greetWaiting()
    }

    private func known(_ shake: Handshake) -> Bool {
        guard shake.route == .tailnet, let record = try? host.devices.book.record(nodeKey: shake.facts.nodeKey) else { return false }
        return !record.isPaused
    }

    private func underway(from remote: String) -> Int {
        handshakes.values.filter { $0.route == .tailnet && $0.remote == remote }.count
    }

    private func refused(_ shake: Handshake, _ reason: String) {
        let route = shake.route
        let device = shake.session.hello?.device
            ?? (route == .tailnet ? (try? host.devices.book.record(nodeKey: shake.facts.nodeKey))?.id : nil)
        HostJournal.audit("refused", [
            "device": device?.uuidString.lowercased(), "node": route == .tailnet ? shake.facts.nodeKey : nil, "from": shake.remote,
            "route": route.rawValue, "reason": reason,
        ])
    }

    private func greetWaiting() {
        while !sshWaiting.isEmpty, handshaking(.ssh) < Self.maxSSHHandshakes, ssh != nil {
            greet(sshWaiting.removeFirst(), route: .ssh, facts: .ssh, whois: nil)
        }
    }

    private func established(_ shake: Handshake, _ peer: NetPeer) {
        let session = shake.session
        guard let verified = session.verified else { return session.close(NetControl.Reason.proof) }
        let id = peer.record.id.uuidString.lowercased()
        if case .appended(let dropped)? = session.nodeKeyAppend {
            HostJournal.audit("node-key", ["device": id, "dropped": dropped == nil ? nil : "1"])
        }
        if peer.service == "pipe" { return host.pipes.serve(session, device: peer.record.id) }
        let wire = NetLinkWire(session)
        host.accepted(wire, device: peer.record, peer: verified, route: shake.route)
    }

    func stranger(_ hello: NetControl.Hello, route: Binding.Route, facts: NetPeerFacts, whois: TailnetWhoIs?) -> NetSession.Stranger {
        if route == .ssh {
            guard let enroll = hello.enroll, let legacy = hello.legacyGrant else { return .refuse(NetControl.Reason.unknown) }
            return upgrade(hello, enroll, legacy)
        }
        guard let whois else { return .refuse(NetControl.Reason.unknown) }
        let ownerUser = selfNode?.owner
        let cap = AppCap.abilities(capMap: whois.capMap, tagged: !whois.node.tags.isEmpty)
        let sameUser = ownerUser != nil && whois.userId == ownerUser
        guard sameUser || cap != nil else { return .refuse(NetControl.Reason.unknown) }
        let now = host.now()
        let store = host.devices
        let fresh = PendingDevice(
            nodeKey: whois.node.key, device: hello.device, name: hello.enroll?.name ?? Self.shortName(whois.node.name), kind: hello.enroll?.kind,
            identityKey: hello.enroll?.identityKey, raiseKey: hello.enroll?.raiseKey, userId: whois.userId, tags: whois.node.tags,
            fqdn: whois.node.name, login: whois.user.loginName, enclaveKey: hello.enroll?.enclaveKey, at: now)
        let mayOwn = ownerUser == nil ? cap?.allows(.run) == true : sameUser
        if mayOwn, let enroll = hello.enroll, enroll.kind == .mac, !store.claimed, NetJoin.open(host.paths, now: now) {
            var entry = fresh
            entry.claim = true
            if enroll.claim == true {
                let knocked = store.pending().contains {
                    $0.claim && $0.nodeKey == whois.node.key && $0.device == hello.device && $0.identityKey == enroll.identityKey
                }
                guard knocked else {
                    HostJournal.audit("deny", ["device": hello.device.uuidString.lowercased(), "node": whois.node.key, "reason": "not a claimant"])
                    return .refuse(NetControl.Reason.unknown)
                }
                switch NetJoin.check(host.paths, code: enroll.joinCode) {
                case .ok:
                    return claim(entry, hello: hello)
                case .none:
                    HostJournal.audit("deny", ["device": hello.device.uuidString.lowercased(), "reason": "claim without a code (an older Kore)"])
                    return .refuse(NetControl.Reason.code)
                case .wrong:
                    HostJournal.audit("deny", ["device": hello.device.uuidString.lowercased(), "node": whois.node.key, "reason": "wrong claim code"])
                    return .refuse(NetControl.Reason.code)
                }
            }
            notePending(entry, at: now)
            return .refuse(NetControl.Reason.claim)
        }
        notePending(fresh, at: now)
        return .refuse(NetControl.Reason.unknown)
    }

    private func notePending(_ entry: PendingDevice, at now: Date) {
        switch host.devices.notePending(entry, at: now) {
        case .added, .seen:
            HostJournal.audit("pending", [
                "node": entry.nodeKey, "device": entry.device.map { $0.uuidString.lowercased() }, "kind": entry.kind?.rawValue,
                "claim": entry.claim ? "1" : nil,
            ])
            host.pushPending()
        case .conflict:
            HostJournal.audit("deny", ["node": entry.nodeKey, "device": entry.device.map { $0.uuidString.lowercased() }, "reason": "pending conflict"])
        case .cooling, .full:
            break
        }
    }

    private func claim(_ claimant: PendingDevice, hello: NetControl.Hello) -> NetSession.Stranger {
        let now = host.now()
        guard let record = try? DeviceStore.record(from: claimant, owner: true, at: now) else { return .refuse(NetControl.Reason.unknown) }
        let host = host
        return .enroll(record) { _ in
            MainActor.assumeIsolated {
                let store = host.devices
                guard !store.claimed else { return false }
                do {
                    try store.book.update { devices in
                        devices.removeAll { $0.id == record.id }
                        devices.append(record)
                    }
                } catch {
                    return false
                }
                store.dropPending(device: record.id, nodeKey: claimant.nodeKey)
                NetJoin.spend(host.paths)
                HostJournal.audit("allow", ["device": record.id.uuidString.lowercased(), "kind": "mac", "how": "claim"])
                return true
            }
        }
    }

    private func upgrade(_ hello: NetControl.Hello, _ enroll: NetControl.Enroll, _ legacy: NetControl.LegacyGrant) -> NetSession.Stranger {
        let now = host.now()
        let grants = GrantStore(host.paths.grants)
        guard let grant = grants.load(legacy.name), Self.same(grant.secret, legacy.secret), !grant.expired(at: now) else {
            HostJournal.audit("deny", ["grant": legacy.name, "reason": "grant"])
            return .refuse(NetControl.Reason.grant)
        }
        guard grant.device == nil else {
            HostJournal.audit("deny", ["grant": legacy.name, "reason": "grant used"])
            return .refuse(NetControl.Reason.grant)
        }
        let kind = enroll.kind ?? .mac
        var abilities = grant.control.abilities
        if kind != .mac { abilities = abilities.intersection(DeviceStore.abilities(kind).effective) }
        var record = DeviceRecord(
            id: hello.device, name: enroll.name, kind: kind, abilities: abilities, owner: kind == .mac && grant.control == .full,
            identityKey: enroll.identityKey, nodeKeys: [Binding.Route.sshNodeKey], userId: nil, fqdn: "", raiseKey: enroll.raiseKey, added: now,
            lastSeen: now)
        record.enclaveKey = enroll.enclaveKey
        guard (try? record.validate()) != nil, !abilities.isEmpty else { return .refuse(NetControl.Reason.refused) }
        let host = host
        return .enroll(record) { _ in
            MainActor.assumeIsolated {
                guard var used = grants.load(legacy.name), used.device == nil, used.secret == grant.secret else { return false }
                do {
                    try host.devices.book.update { devices in
                        guard !devices.contains(where: { $0.id == record.id }) else { throw TrustError.invalidRecord("duplicate id") }
                        devices.append(record)
                    }
                } catch {
                    return false
                }
                used.device = record.id
                used.expires = Int(now.addingTimeInterval(Grant.upgradeGrace).timeIntervalSince1970)
                do {
                    try grants.save(used)
                } catch {
                    _ = try? host.devices.book.update { devices in devices.removeAll { $0.id == record.id } }
                    return false
                }
                host.rehome(grant: legacy.name, to: record.id)
                HostJournal.audit("enroll", ["device": record.id.uuidString.lowercased(), "kind": kind.rawValue, "grant": legacy.name, "route": "ssh"])
                return true
            }
        }
    }

    func rekey(_ hello: NetControl.Hello, _ known: DeviceRecord) -> NetSession.Stranger? {
        let id = known.id.uuidString.lowercased()
        guard let enroll = hello.enroll, let legacy = hello.legacyGrant, known.kind == .mac, enroll.kind ?? .mac == .mac else {
            HostJournal.audit("deny", ["device": id, "reason": "rekey without a grant"])
            return nil
        }
        let grants = GrantStore(host.paths.grants)
        let now = host.now()
        guard let grant = grants.load(legacy.name), Self.same(grant.secret, legacy.secret), Self.rekeys(grant, for: known.id, among: grants.all(), at: now)
        else {
            HostJournal.audit("deny", ["device": id, "grant": legacy.name, "reason": "rekey grant"])
            return nil
        }
        let binds = grant.device == nil
        var record = known
        record.identityKey = enroll.identityKey
        record.enclaveKey = enroll.enclaveKey ?? false
        guard (try? record.validate()) != nil else { return nil }
        let host = host
        let old = known.identityKey
        return .enroll(record) { _ in
            MainActor.assumeIsolated {
                if binds {
                    guard var unbound = grants.load(legacy.name), unbound.device == nil, unbound.secret == grant.secret else { return false }
                    unbound.device = record.id
                    unbound.expires = unbound.expires ?? Int(now.addingTimeInterval(Grant.upgradeGrace).timeIntervalSince1970)
                    do { try grants.save(unbound) } catch { return false }
                }
                do {
                    try host.devices.book.swapKey(record.id, from: old, to: record.identityKey, enclave: record.enclaveKey)
                } catch {
                    if binds, var undo = grants.load(legacy.name), undo.device == record.id, undo.secret == grant.secret {
                        undo.device = nil
                        undo.expires = grant.expires
                        try? grants.save(undo)
                    }
                    return false
                }
                if binds { HostJournal.audit("bind", ["device": id, "grant": legacy.name, "how": "rekey"]) }
                HostJournal.rekey(device: record.id, how: "ssh", old: old, new: record.identityKey, ["grant": legacy.name])
                HostRekeys.note(record.name, grant: legacy.name, at: now, paths: host.paths)
                return true
            }
        }
    }

    nonisolated static func rekeys(_ grant: Grant, for device: UUID, among all: [Grant], at now: Date) -> Bool {
        guard !grant.expired(at: now) else { return false }
        if let bound = grant.device { return bound == device }
        return !all.contains { $0.device == device }
    }

    static func same(_ a: String, _ b: String) -> Bool {
        let x = Array(a.utf8), y = Array(b.utf8)
        guard x.count == y.count else { return false }
        var diff: UInt8 = 0
        for i in x.indices { diff |= x[i] ^ y[i] }
        return diff == 0
    }

    static func shortName(_ fqdn: String) -> String { String(fqdn.split(separator: ".").first ?? Substring(fqdn)) }

    private func openSSH() {
        let path = host.paths.netSocket.path
        unlink(path)
        let fd = socket(AF_UNIX, Self.streamType, 0)
        guard fd >= 0 else { return }
        Sockets.closeOnExec(fd)
        guard HostListener.bind(fd, path) == 0, chmod(path, 0o600) == 0, listen(fd, 8) == 0 else {
            close(fd)
            return
        }
        _ = fcntl(fd, F_SETFL, fcntl(fd, F_GETFL) | O_NONBLOCK)
        let source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: .main)
        source.setEventHandler { [weak self] in
            MainActor.assumeIsolated {
                while true {
                    let client = Sockets.accept(fd)
                    guard client >= 0 else { return }
                    guard let self, HostListener.peerIsUser(client) else {
                        close(client)
                        continue
                    }
                    guard self.handshaking(.ssh) < Self.maxSSHHandshakes else {
                        if self.sshWaiting.count < Self.maxSSHWaiting { self.sshWaiting.append(client) } else { close(client) }
                        continue
                    }
                    self.greet(client, route: .ssh, facts: .ssh, whois: nil)
                }
            }
        }
        source.setCancelHandler { close(fd) }
        source.resume()
        ssh = (fd, source)
    }

    #if canImport(Glibc)
    private static let streamType = Int32(SOCK_STREAM.rawValue)
    #else
    private static let streamType = SOCK_STREAM
    #endif
}

@MainActor
final class NetLinkWire: LinkWire {
    static let stream: UInt32 = 1
    private let session: NetSession
    private var reader: DispatchSourceRead?
    private var writer: DispatchSourceWrite?
    private var frame: (@MainActor (Data) -> Void)?
    private var ended: (@MainActor () -> Void)?
    private var done = false
    var drained: (@MainActor () -> Void)?
    private let cue = DrainCue()
    var reason = "quit"
    var clisHash: String? { session.hello?.clisHash }
    var commandLists: [String]? { session.hello?.commandLists }

    init(_ session: NetSession) { self.session = session }

    var backlog: Int { session.backlog }

    var bindingDigest: Data? { session.bindingDigest }

    var resumed: Bool {
        if case .established(let peer) = session.state { return peer.resumed }
        return false
    }

    var cursors: [String: JSONValue]? { session.cursors }

    var awaitingCursors: Bool { session.awaitingCursors }

    var linkCaps: [String] { session.hello?.linkCaps ?? [] }

    var linkAt: LinkMessage.Cursor? {
        guard let epoch = session.hello?.linkEpoch, let rev = session.hello?.linkRev else { return nil }
        return LinkMessage.Cursor(epoch: epoch, rev: rev)
    }

    var cursorsSettled: (@MainActor () -> Void)?

    func start(max: Int, frame: @escaping @MainActor (Data) -> Void, ended: @escaping @MainActor () -> Void) {
        self.frame = frame
        self.ended = ended
        guard let watched = Self.watched(session.descriptor) else { return finish() }
        let source = DispatchSource.makeReadSource(fileDescriptor: watched, queue: .main)
        source.setCancelHandler { _ = Glue4.close(watched) }
        source.setEventHandler { [weak self] in MainActor.assumeIsolated { self?.pump() } }
        reader = source
        source.resume()
        pump()
    }

    @discardableResult
    func send(_ payload: Data) -> Bool {
        guard !done else { return false }
        do {
            try session.send(payload, queue: .interactive, stream: Self.stream)
        } catch {
            finish()
            return false
        }
        guard session.backlog <= HostSocket.outboundCap else {
            reason = NetControl.Reason.limit
            close()
            ended?()
            return false
        }
        arm()
        cue.sent(backlog: session.backlog) { [weak self] in
            guard let self, !self.done else { return }
            self.drained?()
        }
        return true
    }

    func close() {
        guard !done else { return }
        stopSources()
        session.close(reason)
        done = true
    }

    private func pump() {
        guard !done else { return }
        let messages = session.pump()
        if let settled = cursorsSettled, !session.awaitingCursors {
            cursorsSettled = nil
            settled()
        }
        for message in messages where !done { frame?(message.payload) }
        if case .closed = session.state { return finish() }
        arm()
        guard !done, session.backlog < HostSocket.lowWater else { return }
        cue.said()
        drained?()
    }

    private func arm() {
        guard !done else { return }
        if case .closed = session.state { return finish() }
        if session.canWrite {
            guard writer == nil else { return }
            guard let watched = Self.watched(session.descriptor) else { return finish() }
            let source = DispatchSource.makeWriteSource(fileDescriptor: watched, queue: .main)
            source.setCancelHandler { _ = Glue4.close(watched) }
            source.setEventHandler { [weak self] in MainActor.assumeIsolated { self?.pump() } }
            writer = source
            source.resume()
        } else {
            writer?.cancel()
            writer = nil
        }
    }

    private static func watched(_ fd: Int32) -> Int32? { Sockets.duplicate(fd) }

    private func stopSources() {
        reader?.cancel()
        reader = nil
        writer?.cancel()
        writer = nil
    }

    private func finish() {
        guard !done else { return }
        done = true
        stopSources()
        ended?()
    }
}

enum PortHolder {
    package static func uid(port: UInt16, tables: [String]) -> UInt32? {
        let hex = String(format: "%04X", port)
        for table in tables {
            for line in table.split(separator: "\n").dropFirst() {
                let fields = line.split(separator: " ", omittingEmptySubsequences: true)
                guard fields.count > 7, fields[1].uppercased().hasSuffix(":" + hex), fields[3] == "0A" else { continue }
                if let uid = UInt32(fields[7]) { return uid }
            }
        }
        return nil
    }

    package static func uid(port: UInt16) -> UInt32? {
        let tables = ["/proc/net/tcp", "/proc/net/tcp6"].compactMap { try? String(contentsOfFile: $0, encoding: .utf8) }
        return uid(port: port, tables: tables)
    }
}

private enum Glue4 {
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
