import Darwin
import Foundation
import HostClient
import KoreNet
import KoreTrust
import KoreUI
import LinkProtocol
import Synchronization
import Tailnet

@MainActor
package protocol MacNetHost: AnyObject, Sendable {
    var tailnet: (any Tailnet)? { get }
    var book: DeviceBook { get }
    var directory: NodeDirectory { get }
    var macName: String { get }
    func identityReader() -> (@Sendable () throws -> (device: UUID, signer: any IdentitySigner))?
    func hold(_ key: String, _ held: Bool)
}

@MainActor
package protocol BoxDevicesLink: AnyObject {
    var boxPeer: NetPeer? { get }
    var takesMerge: Bool { get }
    var takesVouch: Bool { get }
    var dialNumber: Int { get }
    func post(_ payload: Data) -> Bool
    var takesReallow: Bool { get }
}

extension HostConnection: BoxDevicesLink {
    package var boxPeer: NetPeer? { netPeer }
    package var takesMerge: Bool { isOnline && caps.contains(DevicesWire.mergeCap) }
    package var takesVouch: Bool { takesMerge && caps.contains(DevicesWire.vouchCap) }
    package var takesReallow: Bool { isOnline && caps.contains(Reallow.cap) }
}

extension BoxDevicesLink {
    package var takesVouch: Bool { false }
    package var takesReallow: Bool { false }
}

@MainActor
enum NetAudit {
    private static var watchers: [UUID: (String) -> Void] = [:]

    @discardableResult package static func watch(_ sink: @escaping (String) -> Void) -> UUID {
        let id = UUID()
        watchers[id] = sink
        return id
    }

    package static func unwatch(_ id: UUID?) {
        guard let id else { return }
        watchers[id] = nil
    }

    package static func line(_ event: String, _ fields: KeyValuePairs<String, String?>) {
        HostLog.audit(event, fields)
        let sinks = Array(watchers.values)
        guard !sinks.isEmpty else { return }
        let text = ([event] + fields.compactMap { key, value in value.map { "\(key)=\($0)" } }).joined(separator: " ")
        for sink in sinks { sink(text) }
    }
}

@MainActor
package final class MacNet {
    package static var shared: MacNet?

    nonisolated package static let port = NetListener.macPort
    static var addWindowLength: TimeInterval = 600
    package static var joinedFor: TimeInterval = 4
    static var holdFor: TimeInterval { DeviceAsks.wait + 10 }
    package static let maxHandshakes = 16
    static var keepProjectors: TimeInterval = 120
    static let firstSeenCap = 64

    package let host: any MacNetHost
    package let feed: LinkFeed
    package let asks: DeviceAsks
    package let clock: @Sendable () -> Date
    package var limiter: PreAuthLimiter
    private let tickets = ResumeTickets()
    private let shared = SharedState()

    final class SharedState: Sendable {
        private let lock = Mutex(Shared())
        func withLock<T>(_ body: (inout Shared) -> T) -> T { lock.withLock { body(&$0) } }
    }

    struct Shared: Sendable {
        var addUntil: Date?
        var ownUser: Int64?
        var selfNode: TailnetStatus.SelfNode?
        var identity: (device: UUID, key: Data, enclave: Bool)?
        var macName = "Mac"
        var handshakes = 0
        var holdFor: TimeInterval = 110
    }

    package private(set) var addUntil: Date?
    private var addCancel: (() -> Void)?
    package private(set) var joined: String?
    private var joinLinks: Set<ObjectIdentifier> = []
    package private(set) var bound: [String] = []
    private var sockets: [TailnetListenSocket] = []
    private var sources: [DispatchSourceRead] = []
    private var listener: NetListener?
    package var listening: Bool { listener != nil }
    package private(set) var binds = 0
    private var generation = 0
    private let acceptQueue = DispatchQueue(label: "dev.kore.net.accept")
    package private(set) var phones: [UUID: PhoneLink] = [:]
    package private(set) var macs: [UUID: MacPeerLink] = [:]
    package lazy var loginMoves = MacLoginMoves()
    package lazy var pairing = MacPairing(net: self)
    package var changed: (@MainActor (String) -> Void)?
    private var held: [ObjectIdentifier: (connection: PhoneConnection, ask: DeviceAsks.Ask)] = [:]
    private var heldDevices: [ObjectIdentifier: UUID] = [:]
    private var shaking: [ObjectIdentifier: PhoneConnection] = [:]
    package private(set) var whoising = 0
    private var whoisingFrom: [String: Int] = [:]
    private var stops = 0
    private var kept: [UUID: (projector: LinkProjector, at: Date)] = [:]
    private var firstSeen: [String: Date] = [:]

    var pushDevices: (@MainActor ([DeviceRecord]) -> Void)?
    var boxLinks: @MainActor () -> [any BoxDevicesLink] = { HostConnection.held }
    private var sent: [String: Sent] = [:]
    private var vouched: [UUID: Date] = [:]
    private var removedOn: [UUID: [DevicesWire.Removed]] = [:]
    private var reallows: [String: (box: UUID, device: UUID)] = [:]
    private var reallowNotes: [UUID: [UUID: String]] = [:]
    static var reallowSigner: @MainActor () async -> (any ServiceApprover)? = { await AgentChannel.serviceApprover() }
    static var vouchEvery: TimeInterval = 6 * 3600
    private var vouchTimer: (() -> Void)?

    private struct Sent {
        var box: UUID
        var dial: Int
        var pushed: NodeDirectory.Pushed
        var before: Int?
    }
    package var schedule: @MainActor (TimeInterval, @escaping @MainActor () -> Void) -> () -> Void = { seconds, work in
        let item = DispatchWorkItem { MainActor.assumeIsolated { work() } }
        DispatchQueue.main.asyncAfter(deadline: .now() + seconds, execute: item)
        return { item.cancel() }
    }
    package var background: @Sendable (@escaping @Sendable () -> Void) -> Void = { work in DispatchQueue.global(qos: .utility).async(execute: work) }
    package var foreground: @Sendable (@escaping @MainActor @Sendable () -> Void) -> Void = { work in
        DispatchQueue.main.async { MainActor.assumeIsolated { work() } }
    }

    package init(host: any MacNetHost, feed: LinkFeed = .shared, asks: DeviceAsks = DeviceAsks(), clock: @escaping @Sendable () -> Date = { Date() }) {
        self.host = host
        self.feed = feed
        self.asks = asks
        self.clock = clock
        limiter = PreAuthLimiter(clock: clock)
        let name = host.macName
        let hold = Self.holdFor
        shared.withLock {
            $0.macName = name
            $0.holdFor = hold
        }
    }

    nonisolated package static func listens(on: Bool, running: Bool, phones: Int, macs: Int = 0, addOpen: Bool) -> Bool {
        on && running && (phones > 0 || macs > 0 || addOpen)
    }

    nonisolated package static func addresses(_ status: TailnetStatus) throws -> [String] {
        guard status.backendState == .running, let me = status.selfNode, !me.tailscaleIPs.isEmpty else { return [] }
        try NetListener.check(me.tailscaleIPs, allowed: Set(me.tailscaleIPs))
        return me.tailscaleIPs
    }

    package var addOpen: Bool { addUntil.map { clock() < $0 } ?? false }

    func allowedPhones() -> [DeviceRecord] {
        if bookCache?.book.url != host.book.url { bookCache = DeviceBookCache(host.book) }
        return (bookCache?.read().devices ?? []).filter { $0.kind == .phone }
    }
    private var bookCache: DeviceBookCache?

    func refusesCopy(_ phone: UUID?, box: UUID?, name: String) -> String? {
        guard let me = device, let phone, let box, let record = allowedPhones().first(where: { $0.id == phone }), !record.isPaused,
            record.abilities.effective.contains(.ask), record.issuedBy == me,
            let entry = host.directory.all[box.uuidString.lowercased()], entry.enrolled, entry.pushed?.by == me
        else { return Self.notAllowed(name) }
        return nil
    }

    static func notAllowed(_ box: String) -> String { "This phone isn't allowed on \(box)" }

    func pairedMacs() -> [DeviceRecord] {
        if bookCache?.book.url != host.book.url { bookCache = DeviceBookCache(host.book) }
        let me = device
        return (bookCache?.read().devices ?? []).filter { $0.kind == .mac && $0.owner && $0.id != me }
    }

    package func openAddWindow() {
        let until = clock().addingTimeInterval(Self.addWindowLength)
        addUntil = until
        joined = nil
        shared.withLock { $0.addUntil = until }
        addCancel?()
        addCancel = schedule(Self.addWindowLength) { [weak self] in self?.closeAddWindow() }
        NetAudit.line("add-window", ["open": "1"])
        refresh()
        pairing.start()
        Devices.shared.changed()
    }

    package func closeAddWindow() {
        guard addUntil != nil else { return }
        addUntil = nil
        joined = nil
        shared.withLock { $0.addUntil = nil }
        addCancel?()
        addCancel = nil
        refusals = []
        pairing.stop()
        refresh()
        Devices.shared.changed()
    }

    private func joinedUp(_ name: String) {
        guard addUntil != nil else { return }
        joined = name
        addCancel?()
        addCancel = schedule(Self.joinedFor) { [weak self] in self?.closeAddWindow() }
        Devices.shared.changed()
    }

    package private(set) var refusals: [DeviceRefusal] = []

    package var device: UUID? { shared.withLock { $0.identity?.device } }

    package func refresh() {
        retryStep = 0
        clashLooked = false
        cancelRetry()
        look()
    }

    private func look() {
        guard !retired else { return }
        generation += 1
        let mine = generation
        let macs = pairedMacs().count
        host.hold(Self.busKey, !allowedPhones().isEmpty || macs > 0 || addOpen)
        guard let tailnet = host.tailnet, Self.listens(on: true, running: true, phones: allowedPhones().count, macs: macs, addOpen: addOpen) else {
            cancelRetry()
            learnIdentity()
            return close()
        }
        guard !looking else {
            lookAgain = true
            return
        }
        looking = true
        let name = host.macName
        shared.withLock { $0.macName = name }
        let had = bound
        let listening = self.listening
        let reader = host.identityReader()
        let foreground = foreground
        background { [weak self] in
            let found = MacNet.bind(tailnet, had: had, listening: listening)
            let identity = try? reader?()
            _ = self
            foreground { [weak self] in
                guard let self else {
                    for socket in found.made ?? [] { Sockets.closeFD(socket.fd) }
                    return
                }
                self.looking = false
                self.settle(mine, found, identity: identity)
                if self.lookAgain {
                    self.lookAgain = false
                    self.look()
                }
            }
        }
    }

    private var looking = false
    private var lookAgain = false

    struct Found {
        var status: TailnetStatus?
        var want: [String] = []
        var made: [TailnetListenSocket]?
        var problem: String?
        var clash = false
    }

    nonisolated static func bind(_ tailnet: any Tailnet, had: [String], listening: Bool) -> Found {
        var found = Found()
        do {
            let status = try tailnet.status()
            found.status = status
            found.want = try addresses(status)
            if status.backendState == .running, found.want.isEmpty { found.problem = "tailscale-no-address" }
        } catch {
            found.problem = "status-" + cause(error)
            return found
        }
        guard found.problem == nil, !found.want.isEmpty, !(listening && found.want == had) else { return found }
        do {
            let sockets = try tailnet.listen(port: port)
            try check(sockets, within: found.want)
            found.made = sockets
        } catch {
            found.problem = cause(error)
            found.clash = addressInUse(error)
        }
        return found
    }

    private func settle(_ mine: Int, _ found: Found, identity: (device: UUID, signer: any IdentitySigner)?) {
        guard mine == generation else {
            for socket in found.made ?? [] { Sockets.closeFD(socket.fd) }
            return
        }
        let knew = device != nil
        defer { if !knew, device != nil { identityLearned() } }
        shared.withLock {
            if let status = found.status {
                $0.selfNode = status.selfNode
                $0.ownUser = status.selfNode?.owner
            }
            if let identity { $0.identity = (identity.device, identity.signer.publicKey, Self.isEnclave(identity.signer)) }
        }
        if let identity { signer = identity.signer }
        if let problem = found.problem {
            HostLog.note("korenet", "listen failed", problem)
            changed?("failed " + problem)
            if found.clash, !clashLooked {
                clashLooked = true
                close()
                return afterClosing { [weak self] in self?.look() }
            }
            if listener != nil { changed?("kept") }
            return retryLater(problem)
        }
        guard !found.want.isEmpty else {
            cancelRetry()
            return close()
        }
        retryStep = 0
        clashLooked = false
        cancelRetry()
        guard let made = found.made else { return }
        close()
        let listener = NetListener(sockets: made, limiter: limiter)
        self.listener = listener
        bound = found.want
        binds += 1
        for socket in made { watch(socket, listener) }
        HostLog.note("korenet", "listening", found.want.joined(separator: ","))
        changed?("listening")
    }

    nonisolated static let retrySteps: [TimeInterval] = [1, 5, 30, 120]
    private var retryStep = 0
    private var retryCancel: (() -> Void)?
    private var clashLooked = false
    package var retrying: Bool { retryCancel != nil }
    private let closing = DispatchGroup()
    private static var stopped: DispatchGroup?
    nonisolated(unsafe) package static var closeWait: TimeInterval = 2
    private final class Ran: @unchecked Sendable { var done = false }
    var listenQueue: DispatchQueue { acceptQueue }

    private func retryLater(_ problem: String) {
        cancelRetry()
        guard retryStep < Self.retrySteps.count else {
            HostLog.note("korenet", "listen waits", problem)
            changed?("waits")
            return
        }
        let seconds = Self.retrySteps[retryStep]
        retryStep += 1
        retryCancel = schedule(seconds) { [weak self] in
            guard let self else { return }
            self.retryCancel = nil
            self.clashLooked = false
            self.look()
        }
    }

    private func cancelRetry() {
        retryCancel?()
        retryCancel = nil
    }

    private func afterClosing(_ work: @escaping @MainActor () -> Void) {
        let groups = [closing] + (Self.stopped.map { $0 === closing ? [] : [$0] } ?? [])
        let all = DispatchGroup()
        for group in groups {
            all.enter()
            group.notify(queue: .main) { all.leave() }
        }
        let ran = Ran()
        let fire = { @MainActor in
            guard !ran.done else { return }
            ran.done = true
            work()
        }
        all.notify(queue: .main) { MainActor.assumeIsolated { fire() } }
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.closeWait) { MainActor.assumeIsolated { fire() } }
    }

    private func identityLearned() {
        catchUpBoxes()
        if pushDevices == nil { reachOwed() }
    }

    nonisolated package static func cause(_ error: any Error) -> String {
        let text: String =
            switch error {
            case SocketError.failed(let what, let code): (what.split(separator: " ").first.map(String.init) ?? "socket") + "-" + errnoName(code)
            case SocketError.wildcard: "wildcard-address"
            case SocketError.badAddress: "not-own-address"
            case SocketError.closed: "closed"
            case SocketError.timedOut: "timed-out"
            case SocketError.notThisUser: "not-this-user"
            case TailnetError.unavailable: "localapi-unavailable"
            case TailnetError.unauthorized: "localapi-unauthorized"
            case TailnetError.http(let code): "localapi-http-\(code)"
            case TailnetError.malformed: "localapi-malformed"
            case TailnetError.notTailnet: "not-tailnet"
            case TailnetError.sidecar: "sidecar"
            case TailnetError.notRunning(let state): "tailscale-\(state.rawValue)"
            default: "\(type(of: error))-\((error as NSError).code)"
            }
        return word(text)
    }

    nonisolated static func word(_ text: String) -> String {
        let allowed = Set("abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-_.:")
        let kept = String(text.map { allowed.contains($0) ? $0 : "-" }.prefix(48))
        return kept.trimmingCharacters(in: CharacterSet(charactersIn: "-")).isEmpty ? "unknown" : kept
    }

    nonisolated static func errnoName(_ code: Int32) -> String {
        let names: [Int32: String] = [
            EADDRINUSE: "EADDRINUSE", EADDRNOTAVAIL: "EADDRNOTAVAIL", EACCES: "EACCES", EPERM: "EPERM", EINVAL: "EINVAL", ENOBUFS: "ENOBUFS",
            EMFILE: "EMFILE", ENFILE: "ENFILE", ECONNREFUSED: "ECONNREFUSED", ENETDOWN: "ENETDOWN", ENETUNREACH: "ENETUNREACH",
            EHOSTUNREACH: "EHOSTUNREACH", EAFNOSUPPORT: "EAFNOSUPPORT", ENOTCONN: "ENOTCONN", ETIMEDOUT: "ETIMEDOUT", EBADF: "EBADF",
        ]
        return names[code] ?? "errno-\(code)"
    }

    nonisolated static func check(_ sockets: [TailnetListenSocket], within allowed: [String]) throws {
        for socket in sockets {
            guard case .tcp(let fd) = socket else { continue }
            guard let address = localAddress(fd), allowed.contains(address) else {
                for socket in sockets { Sockets.closeFD(socket.fd) }
                throw SocketError.badAddress(localAddress(fd) ?? "?")
            }
        }
    }

    nonisolated static func localAddress(_ fd: Int32) -> String? {
        var storage = sockaddr_storage()
        var length = socklen_t(MemoryLayout<sockaddr_storage>.size)
        let ok = withUnsafeMutablePointer(to: &storage) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(fd, $0, &length) } }
        guard ok == 0 else { return nil }
        var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
        let named = withUnsafePointer(to: &storage) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getnameinfo($0, length, &host, socklen_t(host.count), nil, 0, NI_NUMERICHOST) }
        }
        guard named == 0 else { return nil }
        let text = String(decoding: host.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self)
        return text.split(separator: "%").first.map(String.init)
    }

    private func close() {
        let was = listener != nil || !bound.isEmpty
        for source in sources { source.cancel() }
        sources = []
        sockets = []
        if !bound.isEmpty { HostLog.note("korenet", "closed", nil) }
        bound = []
        listener = nil
        if was { changed?("closed") }
    }

    package func moving() {
        for phone in Array(phones.values) { phone.end(NetControl.Reason.restart) }
    }

    package func retire() {
        retired = true
        stop()
    }
    private var retired = false

    package func stop() {
        generation += 1
        lookAgain = false
        cancelRetry()
        retryStep = 0
        for held in reaching.values { held.release() }
        reaching = [:]
        host.hold(Self.busKey, false)
        close()
        Self.stopped = closing
        closeAddWindow()
        for phone in Array(phones.values) { phone.end(NetControl.Reason.off) }
        for mac in Array(macs.values) { mac.end(NetControl.Reason.off) }
        for (_, entry) in held { asks.cancel(entry.ask) }
        for connection in shaking.values { connection.end(NetControl.Reason.off) }
        held = [:]
        shaking = [:]
        whoising = 0
        whoisingFrom = [:]
        stops += 1
        shared.withLock { $0.handshakes = 0 }
    }

    package func sleeps() {
        for phone in Array(phones.values) { phone.end(NetControl.Reason.sleep) }
        for mac in Array(macs.values) { mac.end(NetControl.Reason.sleep) }
        for connection in shaking.values { connection.end(NetControl.Reason.sleep) }
    }

    private func watch(_ socket: TailnetListenSocket, _ listener: NetListener) {
        if case .tcp(let fd) = socket { _ = fcntl(fd, F_SETFL, fcntl(fd, F_GETFL) | O_NONBLOCK) }
        let source = DispatchSource.makeReadSource(fileDescriptor: socket.fd, queue: acceptQueue)
        let accepted: @Sendable (Int32, String) -> Void = { [weak self] fd, remote in
            DispatchQueue.main.async { MainActor.assumeIsolated { self?.whois(fd, remote: remote) ?? Sockets.closeFD(fd) } }
        }
        // Must stay @Sendable: an inferred @MainActor closure run on acceptQueue traps in Swift's isolation check.
        let broke: @Sendable (String) -> Void = { [weak self] why in
            DispatchQueue.main.async { MainActor.assumeIsolated { self?.listenerBroke(why) } }
        }
        source.setEventHandler { @Sendable [weak source] in
            while true {
                let next: (fd: Int32, remote: String)?
                do {
                    next = try listener.accept(on: socket)
                } catch {
                    if MacNet.transient(error) { return }
                    source?.cancel()
                    return broke(MacNet.cause(error))
                }
                guard let next else { continue }
                accepted(next.fd, next.remote)
                if case .handoff = socket { return }
            }
        }
        let closing = closing
        closing.enter()
        source.setCancelHandler { @Sendable in
            Sockets.closeFD(socket.fd)
            closing.leave()
        }
        sources.append(source)
        source.resume()
    }

    nonisolated static func addressInUse(_ error: any Error) -> Bool {
        if case SocketError.failed(_, let code) = error { return code == EADDRINUSE }
        return false
    }

    nonisolated static func transient(_ error: any Error) -> Bool {
        guard case SocketError.failed(_, let code) = error else { return false }
        return code == EAGAIN || code == EWOULDBLOCK || code == EINTR || code == ECONNABORTED
    }

    private func listenerBroke(_ why: String) {
        guard listener != nil else { return }
        HostLog.note("korenet", "listener broke", why)
        changed?("broke " + why)
        close()
        retryStep = 0
        retryLater(why)
    }

    private func whois(_ fd: Int32, remote: String) {
        guard let tailnet = host.tailnet else { return Sockets.closeFD(fd) }
        guard shared.withLock({ $0.handshakes }) + whoising < Self.maxHandshakes else { return Sockets.closeFD(fd) }
        guard underway(from: remote) + whoisingFrom[remote, default: 0] < limiter.atOnce else { return Sockets.closeFD(fd) }
        whoising += 1
        whoisingFrom[remote, default: 0] += 1
        let mine = stops
        let foreground = foreground
        background { [weak self] in
            let who = try? tailnet.whois(remote)
            _ = self
            foreground { [weak self] in
                if let self, self.stops == mine {
                    self.whoising = max(0, self.whoising - 1)
                    let left = self.whoisingFrom[remote, default: 1] - 1
                    self.whoisingFrom[remote] = left > 0 ? left : nil
                }
                guard let self, let who else {
                    HostLog.note("korenet", "refused", "whois")
                    return Sockets.closeFD(fd)
                }
                self.greet(fd, remote: remote, whois: who)
            }
        }
    }

    nonisolated static func facts(_ who: TailnetWhoIs) -> NetPeerFacts {
        NetPeerFacts(
            nodeKey: who.node.key, userId: who.userId, tags: who.node.tags, cap: AppCap.abilities(capMap: who.capMap, tagged: !who.node.tags.isEmpty))
    }

    package func greet(_ fd: Int32, remote: String, whois: TailnetWhoIs) {
        let node = whois.node.key
        guard underway(from: remote) < limiter.atOnce, shaking.values.filter({ $0.whois.node.key == node }).count < limiter.atOnce
        else { return Sockets.closeFD(fd) }
        let state = shared.withLock { $0 }
        if addOpen, let tag = whois.node.tags.first, AppCap.abilities(capMap: whois.capMap, tagged: true) == nil {
            let name = Self.shortName(whois.node.name)
            if !refusals.contains(where: { $0.name == name }) {
                refusals.append(DeviceRefusal(name: name, tag: tag))
                Devices.shared.changed()
            }
        }
        guard let identity = state.identity, let me = state.selfNode, let signer else {
            return Sockets.closeFD(fd)
        }
        let local = NetLocal(device: identity.device, kind: .mac, nodeKey: me.publicKey, signer: signer)
        var setup = NetSession.Server(local: local, route: .tailnet, peer: Self.facts(whois), book: host.book, tickets: tickets)
        setup.ownUser = me.owner
        setup.admitPaused = true
        let shared = shared
        let clock = clock
        setup.stranger = { hello in MacNet.stranger(hello, whois: whois, state: shared.withLock { $0 }, now: clock()) }
        let book = host.book
        setup.directory = { @Sendable record in
            guard record.kind != .box, let all = MacNet.directory(state: shared.withLock { $0 }, book: book) else { return nil }
            return record.kind == .mac ? Array(all.prefix(1)) : all
        }
        let seen = firstSeen[whois.node.key] ?? clock()
        if firstSeen[whois.node.key] == nil {
            if firstSeen.count >= Self.firstSeenCap, let oldest = firstSeen.min(by: { $0.value < $1.value })?.key { firstSeen[oldest] = nil }
            firstSeen[whois.node.key] = seen
        }
        let box = WeakNet(self)
        let connection = PhoneConnection(fd: fd, setup: setup, remote: remote, whois: whois, firstSeen: seen, clock: clock) { event in
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard let net = box.net, let connection = box.connection else { return }
                    net.heard(event, from: connection)
                }
            }
        }
        box.connection = connection
        shaking[ObjectIdentifier(connection)] = connection
        shared.withLock { $0.handshakes += 1 }
        connection.start()
    }

    private var signer: (any IdentitySigner)?
    private var learning = false

    private func learnIdentity() {
        guard device == nil, !learning, let reader = host.identityReader() else { return }
        learning = true
        let foreground = foreground
        background { [weak self] in
            let identity = try? reader()
            _ = self
            foreground { [weak self] in
                guard let self else { return }
                self.learning = false
                guard let identity, self.device == nil else { return }
                self.signer = identity.signer
                self.shared.withLock { $0.identity = (identity.device, identity.signer.publicKey, Self.isEnclave(identity.signer)) }
                self.identityLearned()
            }
        }
    }

    nonisolated static func stranger(_ hello: NetControl.Hello, whois: TailnetWhoIs, state: Shared, now: Date) -> NetSession.Stranger {
        guard let enroll = hello.enroll, let until = state.addUntil, now < until, let issuer = state.identity?.device
        else { return .refuse(NetControl.Reason.unknown) }
        if enroll.kind == .mac { return macStranger(hello, enroll: enroll, whois: whois, state: state, issuer: issuer, now: now) }
        guard (enroll.kind ?? .phone) == .phone else { return .refuse(NetControl.Reason.unknown) }
        let tagged = !whois.node.tags.isEmpty
        let abilities: Ability
        if tagged {
            guard let cap = AppCap.abilities(capMap: whois.capMap, tagged: true) else { return .refuse(NetControl.Reason.unknown) }
            abilities = cap.effective.intersection(AppCap.taggedCap)
        } else {
            guard let own = state.ownUser, whois.userId == own else { return .refuse(NetControl.Reason.unknown) }
            abilities = [.read, .ask]
        }
        guard !abilities.isEmpty else { return .refuse(NetControl.Reason.unknown) }
        let record = DeviceRecord(
            id: hello.device, name: clean(enroll.name), kind: .phone, abilities: abilities, owner: false, identityKey: enroll.identityKey,
            nodeKeys: [whois.node.key], userId: tagged ? nil : whois.userId, tags: whois.node.tags, fqdn: whois.node.name, raiseKey: enroll.raiseKey,
            issuedBy: issuer, added: now, lastSeen: now)
        var held = record
        held.model = enroll.model.map(clean)
        guard (try? held.validate()) != nil else { return .refuse(NetControl.Reason.unknown) }
        return .hold(held, seconds: state.holdFor)
    }

    nonisolated static func macStranger(
        _ hello: NetControl.Hello, enroll: NetControl.Enroll, whois: TailnetWhoIs, state: Shared, issuer: UUID, now: Date
    ) -> NetSession.Stranger {
        guard whois.node.tags.isEmpty, let own = state.ownUser, whois.userId == own, hello.device != issuer else {
            return .refuse(NetControl.Reason.unknown)
        }
        let record = DeviceRecord(
            id: hello.device, name: clean(enroll.name), kind: .mac, abilities: .run, owner: true, identityKey: enroll.identityKey,
            nodeKeys: [whois.node.key], userId: whois.userId, fqdn: whois.node.name, issuedBy: issuer, added: now, lastSeen: now)
        guard (try? record.validate()) != nil else { return .refuse(NetControl.Reason.unknown) }
        return .hold(record, seconds: state.holdFor)
    }

    nonisolated static func directory(state: Shared, book: DeviceBook) -> [DeviceRecord]? {
        guard let identity = state.identity, let me = state.selfNode else { return nil }
        let tagged = !(me.tags ?? []).isEmpty
        var mac = DeviceRecord(
            id: identity.device, name: state.macName, kind: .mac, abilities: [.read, .ask, .run], owner: true, identityKey: identity.key,
            nodeKeys: [me.publicKey], userId: tagged ? nil : me.userID, tags: me.tags ?? [], fqdn: me.dnsName, added: Date(timeIntervalSince1970: 0))
        mac.enclaveKey = identity.enclave
        var out = [mac]
        for record in (try? book.read().devices) ?? [] where record.kind == .box {
            var box = record
            box.nodeKeys = record.nodeKeys.filter { $0 != Binding.Route.sshNodeKey }
            box.raiseKey = nil
            guard !box.nodeKeys.isEmpty, (try? box.validate()) != nil else { continue }
            out.append(box)
        }
        return out
    }

    private func heard(_ event: PhoneConnection.Event, from connection: PhoneConnection) {
        let key = ObjectIdentifier(connection)
        switch event {
        case .held(let record):
            NetAudit.line("enroll", ["device": record.id.uuidString.lowercased(), "kind": record.kind.rawValue, "node": connection.whois.node.key])
            if let why = refusesName(record.name, id: record.id) {
                NetAudit.line("deny", ["device": record.id.uuidString.lowercased(), "reason": "name"])
                if !refusals.contains(where: { $0.name == record.name }) { refusals.append(DeviceRefusal(name: record.name, why: why)) }
                Devices.shared.changed()
                return connection.admit(nil, reason: NetControl.Reason.refused)
            }
            let node = Self.shortName(connection.whois.node.name)
            let login = connection.whois.user.loginName
            let info = record.kind == .mac
                ? DeviceCardInfo.mac(name: record.name, node: node, address: connection.remote, login: login, firstSeen: connection.firstSeen, key: record.identityKey)
                : DeviceCardInfo.phone(
                    name: record.name, node: node, address: connection.remote, login: login, firstSeen: connection.firstSeen, key: record.identityKey)
            if record.kind == .mac, let pinned = pairedMacs().first(where: { $0.id == record.id }) {
                return pinned.identityKey == record.identityKey ? connection.admit(pinned) : connection.admit(nil, reason: NetControl.Reason.unknown)
            }
            peers { [weak self] peers in
                guard let self, self.shaking[key] != nil else { return }
                var card = info
                let named = self.replacing(record, peers: peers).first
                card.replaces = named.map { MacNet.replacesLine($0, peers: peers ?? [], now: self.clock()) }
                let ask = self.asks.ask(card) { [weak self] answer in
                    guard let self else { return }
                    guard answer == .allow else { return self.answered(answer, record: record, connection: connection) }
                    self.peers { [weak self] peers in
                        guard let self else { return }
                        let retire = self.replacing(record, peers: peers).map(\.id).filter { $0 == named?.id }
                        self.answered(.allow, record: record, connection: connection, retire: retire)
                    }
                }
                self.held[key] = (connection, ask)
                self.heldDevices[key] = record.id
            }
        case .established(let peer, let binding):
            shaking[key] = nil
            shared.withLock { $0.handshakes = max(0, $0.handshakes - 1) }
            if !peer.record.isPaused { limiter.refund(connection.remote, .proven) }
            defer { if joinLinks.contains(key) { joinedUp(peer.record.name) } }
            if peer.record.kind == .mac { return macUp(peer, connection: connection) }
            phoneUp(peer, connection: connection, binding: binding)
        case .messages(let incoming, let record, let settled, let cursors):
            for phone in phones.values where phone.connection === connection {
                phone.take(incoming, record: record, cursorsSettled: settled, cursors: cursors)
            }
            for mac in macs.values where mac.connection === connection { mac.take(incoming, record: record) }
        case .closed(let reason):
            if shaking.removeValue(forKey: key) != nil {
                shared.withLock { $0.handshakes = max(0, $0.handshakes - 1) }
                if reason == NetControl.Reason.timeout, let record = try? host.book.record(nodeKey: connection.whois.node.key), !record.isPaused {
                    limiter.refund(connection.remote, .slow)
                }
            }
            heldDevices[key] = nil
            let joinLink = joinLinks.remove(key) != nil
            if let entry = held.removeValue(forKey: key) { asks.cancel(entry.ask) }
            if let phone = phones.values.first(where: { $0.connection === connection }) {
                let done = joinLink && reason == "bye " + NetControl.Reason.quit
                if !phone.ended { HostLog.note("korenet", done ? "phone join link done" : "phone gone", reason) }
                if done { changed?("join done \(phone.id.uuidString)") }
                phone.gone()
            }
            macs.values.first { $0.connection === connection }?.gone()
        }
    }

    func peers(_ then: @escaping @MainActor ([TailnetStatus.Peer]?) -> Void) {
        let tailnet = host.tailnet
        let foreground = foreground
        background {
            let peers = (try? tailnet?.status())?.peers
            foreground { then(peers) }
        }
    }

    func replacing(_ record: DeviceRecord, peers: [TailnetStatus.Peer]?) -> [DeviceRecord] {
        guard let peers else { return [] }
        let devices = (try? host.book.read().devices) ?? []
        return Self.replaced(by: record, model: record.model, in: devices, peers: peers).filter { phones[$0.id].map { $0.ended } ?? true }
    }

    private func answered(_ answer: DeviceAsks.Answer, record: DeviceRecord, connection: PhoneConnection, retire: [UUID] = []) {
        held[ObjectIdentifier(connection)] = nil
        heldDevices[ObjectIdentifier(connection)] = nil
        let id = record.id.uuidString.lowercased()
        switch answer {
        case .allow:
            do {
                try host.book.update { devices in
                    devices.removeAll { $0.id == record.id || ($0.kind == .phone && retire.contains($0.id)) }
                    devices.append(record)
                }
            } catch {
                NetAudit.line("deny", ["device": id, "reason": "book"])
                return connection.admit(nil)
            }
            for old in retire { NetAudit.line("retire", ["device": old.uuidString.lowercased(), "by": id]) }
            NetAudit.line("allow", ["device": id, "kind": record.kind.rawValue])
            joinLinks.insert(ObjectIdentifier(connection))
            connection.admit(record)
            phonesChanged()
        case .deny:
            NetAudit.line("deny", ["device": id])
            connection.admit(nil, reason: NetControl.Reason.refused)
        case .timeout:
            NetAudit.line("deny", ["device": id, "reason": "timeout"])
            connection.admit(nil, reason: NetControl.Reason.timeout)
        case .gone:
            break
        }
    }

    static var servicePhonesChanged: (@MainActor () -> Void)?

    func phonesChanged() {
        Self.servicePhonesChanged?()
        if let pushDevices {
            pushDevices(issued()?.records ?? [])
        } else {
            catchUpBoxes()
            reachOwed()
        }
        refresh()
        Devices.shared.changed()
    }

    private var reaching: [UUID: (hold: Int, release: () -> Void)] = [:]
    private var holds = 0
    static var reachFor: TimeInterval = 30
    var reachBox: @MainActor (String) -> (() -> Void)? = { key in
        let connection = HostConnection.named(key)
        connection.retain()
        return { connection.release() }
    }

    private func reachOwed() {
        guard let (_, rev, me) = issued() else { return }
        for entry in host.directory.all.values where entry.enrolled && entry.on && reaching[entry.device] == nil {
            if let last = entry.pushed, last.by == me, last.bookRev == rev { continue }
            let key = entry.rekeyed ? entry.id.raw : (entry.ssh ?? entry.id.raw)
            guard !NetPauses.shared.contains(key), let release = reachBox(key) else { continue }
            let box = entry.device
            holds += 1
            let hold = holds
            reaching[box] = (hold, release)
            _ = schedule(Self.reachFor) { [weak self] in self?.reached(box, hold: hold) }
        }
    }

    private func reached(_ box: UUID, hold: Int? = nil) {
        guard let held = reaching[box], hold == nil || held.hold == hold else { return }
        reaching[box] = nil
        held.release()
    }

    private func phoneUp(_ peer: NetPeer, connection: PhoneConnection, binding: Data) {
        if let old = phones[peer.record.id] { old.end(LinkMessage.ByeReason.replaced.rawValue) }
        let phone = PhoneLink(net: self, record: peer.record, connection: connection, binding: binding, resumed: peer.resumed)
        phones[peer.record.id] = phone
        NetAudit.line("connect", ["device": peer.record.id.uuidString.lowercased(), "resumed": peer.resumed ? "1" : nil])
        StayAwakePhones.connected(awakePhones)
        changed?("up \(peer.record.id.uuidString)")
        Devices.shared.changed()
        Self.servicePhonesChanged?()
        if phone.waitsForCursors {
            _ = schedule(1) { [weak phone] in phone?.beginIfWaiting() }
        } else {
            phone.begin(cursors: nil)
        }
        phone.offerRekey()
    }

    nonisolated static func isEnclave(_ signer: any IdentitySigner) -> Bool { MacIdentity.isEnclave(signer) }

    var keyHandover: MacKeyHandover? { signer as? MacKeyHandover }

    package func paired(with record: DeviceRecord) {
        for (key, device) in heldDevices where device == record.id {
            heldDevices[key] = nil
            guard let entry = held.removeValue(forKey: key) else { continue }
            asks.cancel(entry.ask)
            entry.connection.admit(record)
        }
        NetAudit.line("pair", ["device": record.id.uuidString.lowercased()])
        refresh()
        Devices.shared.changed()
    }

    package var identity: (device: UUID, signer: any IdentitySigner)? {
        guard let device, let signer else { return nil }
        return (device, signer)
    }

    package var selfNode: TailnetStatus.SelfNode? { shared.withLock { $0.selfNode } }

    private func macUp(_ peer: NetPeer, connection: PhoneConnection) {
        guard peer.record.owner else { return connection.end(NetControl.Reason.refused) }
        if let old = macs[peer.record.id] { old.end(LinkMessage.ByeReason.replaced.rawValue) }
        macs[peer.record.id] = MacPeerLink(net: self, record: peer.record, connection: connection)
        NetAudit.line("connect", ["device": peer.record.id.uuidString.lowercased(), "kind": "mac"])
        changed?("mac up \(peer.record.id.uuidString)")
    }

    func macGone(_ mac: MacPeerLink) {
        if macs[mac.id] === mac { macs[mac.id] = nil }
        changed?("mac gone \(mac.id.uuidString)")
    }

    var awakePhones: Int { phones.values.count { !$0.ended && !$0.parked } }

    func phoneParked() { StayAwakePhones.connected(awakePhones) }

    func phoneGone(_ phone: PhoneLink) {
        if phones[phone.id] === phone {
            phones[phone.id] = nil
            linkWent[phone.id] = clock()
        }
        StayAwakePhones.connected(awakePhones)
        changed?("gone \(phone.id.uuidString)")
        Devices.shared.changed()
    }

    func retain(_ id: UUID, _ projector: LinkProjector) {
        guard projector.started else { return }
        kept[id] = (projector, clock())
        changed?("kept \(id.uuidString)")
        _ = schedule(Self.keepProjectors) { [weak self] in self?.dropStaleKept() }
    }

    private func dropStaleKept() {
        let now = clock()
        kept = kept.filter { now.timeIntervalSince($0.value.at) < Self.keepProjectors }
    }

    private(set) var linkWent: [UUID: Date] = [:]

    func retained(_ id: UUID, rev: Int) -> LinkProjector? {
        let now = clock()
        kept = kept.filter { now.timeIntervalSince($0.value.at) < Self.keepProjectors }
        guard let entry = kept.removeValue(forKey: id), entry.projector.rev == rev else { return nil }
        return entry.projector
    }

    func newRaiseKey(_ phone: PhoneLink, id: String, pub: Data) {
        let device = phone.id
        let info = DeviceCardInfo(
            title: "\(phone.record.name): new fingerprint key", note: "Raises from this phone will take the new fingerprint.",
            node: Self.shortName(phone.connection.whois.node.name), address: phone.connection.remote, login: phone.connection.whois.user.loginName,
            firstSeen: phone.connection.firstSeen, kind: .phone, name: phone.record.name)
        NetAudit.line("raise-key", ["device": device.uuidString.lowercased(), "asked": "1"])
        asks.ask(info) { [weak self, weak phone] answer in
            guard let self else { return }
            let resultId = "\(LinkRaiseWire.key):\(id)"
            guard answer == .allow else {
                NetAudit.line("deny", ["device": device.uuidString.lowercased(), "what": "raise-key", "reason": answer == .timeout ? "timeout" : nil])
                phone?.answer(.init(id: resultId, ok: false, code: .raiseMode, message: answer == .timeout ? "The Mac didn't answer in time." : "Not allowed on the Mac."))
                return
            }
            do {
                try self.host.book.update { devices in
                    guard let i = devices.firstIndex(where: { $0.id == device }) else { throw TrustError.unknownDevice }
                    devices[i].raiseKey = pub
                }
            } catch {
                phone?.answer(.init(id: resultId, ok: false, code: .goneChat, message: "This phone isn't allowed here any more."))
                return
            }
            NetAudit.line("allow", ["device": device.uuidString.lowercased(), "what": "raise-key"])
            phone?.answer(.init(id: resultId, ok: true))
            self.phonesChanged()
        }
    }

    nonisolated static let busKey = "phones"

    func issued() -> (records: [DeviceRecord], rev: Int, by: UUID)? {
        guard let me = device, let book = try? host.book.read() else { return nil }
        return (book.devices.filter { $0.kind != .mac && $0.issuedBy == me }, book.rev, me)
    }

    nonisolated static func owes(_ last: NodeDirectory.Pushed?, by: UUID, bookRev: Int, boxRev: Int?) -> Bool {
        guard let last, last.by == by, last.bookRev == bookRev, let boxRev else { return true }
        return boxRev < last.boxRev
    }

    func catchUpBoxes() {
        for link in boxLinks() { catchUp(link) }
    }

    private func armVouch() {
        guard vouchTimer == nil else { return }
        vouchTimer = schedule(min(3600, Self.vouchEvery)) { [weak self] in
            self?.vouchTimer = nil
            self?.catchUpBoxes()
            self?.armVouch()
        }
    }

    func removals() -> [Removal] {
        let now = clock()
        return ((try? host.book.read().removed) ?? []).filter { now.timeIntervalSince($0.at) <= Removal.keptFor }
    }

    nonisolated static func told(_ entry: NodeDirectory.Entry, _ removal: Removal, by me: UUID) -> Bool {
        guard let pushed = entry.pushed, pushed.by == me, pushed.bookRev >= removal.rev else { return false }
        return removal.kind != .mac || pushed.vouch == true
    }

    package func untold() -> [String] {
        guard let me = device else { return [] }
        let boxes = host.directory.all.values.filter { $0.enrolled }.sorted { $0.name < $1.name }
        let held = Dictionary(((try? host.book.read().devices) ?? []).map { ($0.id, $0.name) }, uniquingKeysWith: { a, _ in a })
        let there = boxes.flatMap { box in
            (removedOn[box.device] ?? []).filter { $0.epoch == nil }.compactMap { gone in held[gone.id].map { "\($0) removed on \(box.name) · remove it here too" } }
        }
        return there + removals().compactMap { removal in
            let behind = boxes.filter { !Self.told($0, removal, by: me) }
            guard !behind.isEmpty else { return nil }
            let old = behind.filter { removal.kind == .mac && $0.pushed?.by == me && $0.pushed?.vouch != true && ($0.pushed?.bookRev ?? 0) >= removal.rev }
            let waiting = behind.filter { b in !old.contains { $0.device == b.device } }
            var parts: [String] = []
            if !waiting.isEmpty { parts.append(waiting.map(\.name).joined(separator: ", ") + " not told yet") }
            if !old.isEmpty { parts.append(old.map(\.name).joined(separator: ", ") + " needs an update to take it") }
            return "\(removal.name) removed · " + parts.joined(separator: " · ")
        }
    }

    package func keptOut() -> [KeptOut] {
        let held = Dictionary(((try? host.book.read().devices) ?? []).map { ($0.id, $0.name) }, uniquingKeysWith: { a, _ in a })
        let boxes = host.directory.all.values.filter { $0.enrolled }.sorted { $0.name < $1.name }
        return boxes.flatMap { box in
            (removedOn[box.device] ?? []).compactMap { gone -> KeptOut? in
                guard let epoch = gone.epoch, let name = held[gone.id] else { return nil }
                return KeptOut(box: box.device, boxName: box.name, device: gone.id, name: name, epoch: epoch, note: reallowNotes[box.device]?[gone.id])
            }
        }
    }

    package func allowAgain(_ kept: KeptOut) async {
        func note(_ line: String) {
            reallowNotes[kept.box, default: [:]][kept.device] = line
            Devices.shared.changed()
        }
        guard let link = boxLinks().first(where: { $0.boxPeer?.record.id == kept.box }), link.takesReallow else {
            return note("\(kept.boxName) isn't connected now")
        }
        guard let signer = await Self.reallowSigner() else { return note("this Mac's approval key isn't there: allow it on \(kept.boxName)'s console") }
        let digest = Reallow.digest(box: kept.box, device: kept.device, epoch: kept.epoch)
        let reason = "allow \(kept.name) again on \(kept.boxName)"
        guard let signature = try? await Task.detached(operation: { try signer.sign(digest, reason: reason) }).value else { return note("not allowed") }
        let ask = Reallow.Ask(id: "reallow-" + UUID().uuidString.lowercased(), device: kept.device, epoch: kept.epoch, signature: signature)
        guard link.post(DevicesWire.encode(ask)) else { return note("\(kept.boxName) isn't connected now") }
        if reallows.count >= 16 { reallows = [:] }
        reallows[ask.id] = (kept.box, kept.device)
        NetAudit.line("reallow", ["box": kept.box.uuidString.lowercased(), "device": kept.device.uuidString.lowercased(), "epoch": "\(kept.epoch)"])
    }

    private func reallowed(_ box: UUID, _ device: UUID, _ result: DevicesWire.Result) {
        guard result.ok else {
            reallowNotes[box, default: [:]][device] = result.message ?? "not taken"
            return Devices.shared.changed()
        }
        removedOn[box]?.removeAll { $0.id == device }
        reallowNotes[box]?[device] = nil
        host.directory.notePushed(nil, device: box)
        for link in boxLinks() where link.boxPeer?.record.id == box { catchUp(link) }
        Devices.shared.changed()
    }

    package func catchUp(_ link: any BoxDevicesLink) {
        guard link.takesMerge, let peer = link.boxPeer, let (records, rev, me) = issued() else { return }
        armVouch()
        let box = peer.record.id
        let vouch = link.takesVouch
        let last = host.directory.all[box.uuidString.lowercased()]?.pushed
        sent = sent.filter { $0.value.box != box || $0.value.dial == link.dialNumber }
        if sent.values.contains(where: { $0.box == box && $0.pushed.by == me && $0.pushed.bookRev == rev }) { return }
        let due = vouch && (last?.vouch != true || vouched[box].map { clock().timeIntervalSince($0) >= Self.vouchEvery } ?? true)
        guard Self.owes(last, by: me, bookRev: rev, boxRev: peer.devicesRev) || due else { return }
        let name = ((try? host.book.read().devices) ?? []).first { $0.id == box && $0.kind == .box }?.name
        let set = DevicesWire.Set(
            id: UUID().uuidString, rev: vouch ? rev : 0, records: records, merge: true, removed: vouch ? removals().map(\.wire) : nil, name: name)
        guard link.post(DevicesWire.encode(set)) else { return }
        if sent.count >= 64 { sent = [:] }
        sent[set.id] = Sent(
            box: box, dial: link.dialNumber, pushed: .init(by: me, bookRev: rev, boxRev: peer.devicesRev ?? 0, vouch: vouch ? true : nil), before: peer.devicesRev)
        NetAudit.line("push", ["box": box.uuidString.lowercased(), "records": "\(records.count)", "rev": "\(rev)"])
    }

    package func took(_ result: DevicesWire.Result) {
        if let asked = reallows.removeValue(forKey: result.id) { return reallowed(asked.box, asked.device, result) }
        guard let entry = sent.removeValue(forKey: result.id) else { return }
        defer { reached(entry.box) }
        guard result.ok else {
            HostLog.note("korenet", "push refused", result.message)
            host.directory.notePushed(nil, device: entry.box)
            return
        }
        removedOn[entry.box] = result.revoked
        reallowNotes[entry.box] = nil
        var pushed = entry.pushed
        pushed.boxRev = result.rev
        if pushed.vouch == true { vouched[entry.box] = clock() }
        host.directory.notePushed(pushed, device: entry.box)
        if result.rev != entry.before { pushDirectory() }
    }

    func pushDirectory() {
        let live = phones.values.filter { !$0.ended }
        guard !live.isEmpty, let records = Self.directory(state: shared.withLock { $0 }, book: host.book) else { return }
        let set = DevicesWire.Set(id: UUID().uuidString, rev: (try? host.book.read().rev) ?? 0, records: records)
        let data = DevicesWire.encode(set)
        for phone in live { phone.tell(data) }
    }

    nonisolated static func replaced(by record: DeviceRecord, model: String?, in devices: [DeviceRecord], peers: [TailnetStatus.Peer]) -> [DeviceRecord] {
        guard record.kind == .phone, let user = record.userId else { return [] }
        let present = Set(peers.map(\.publicKey))
        return devices.filter { old in
            guard old.kind == .phone, old.id != record.id, old.userId == user else { return false }
            let gone = old.nodeKeys.allSatisfy { !present.contains($0) }
            let sameModel = model.map { !$0.isEmpty && (old.model ?? old.name) == $0 } ?? false
            return gone && sameModel
        }
        .sorted { lastSeen($0, peers) ?? .distantPast > lastSeen($1, peers) ?? .distantPast }
    }

    nonisolated static func lastSeen(_ record: DeviceRecord, _ peers: [TailnetStatus.Peer]) -> Date? {
        peers.filter { record.nodeKeys.contains($0.publicKey) }.compactMap(\.lastSeen).max() ?? record.lastSeen
    }

    nonisolated static func replacesLine(_ old: DeviceRecord, peers: [TailnetStatus.Peer], now: Date) -> String {
        "Replaces \(old.name)" + (lastSeen(old, peers).map { " · last seen " + DevicesWords.ago($0, now: now) } ?? "")
    }

    nonisolated static func clean(_ name: String) -> String {
        let kept = String(name.unicodeScalars.filter { !CharacterSet.controlCharacters.contains($0) }.map(Character.init))
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return kept.isEmpty ? "A phone" : String(kept.prefix(64))
    }

    func refusesName(_ name: String, id: UUID?) -> String? {
        let book = ((try? host.book.read().devices) ?? []).filter { $0.id != id }.map(\.name)
        let boxes = host.directory.all.values.filter { $0.device != id }.map(\.name)
        return NameCheck.refusal(name, others: [host.macName] + book + boxes)
    }

    nonisolated static func shortName(_ fqdn: String) -> String { String(fqdn.split(separator: ".").first ?? Substring(fqdn)) }

    package func learn(status: TailnetStatus, identity: (device: UUID, signer: any IdentitySigner)) {
        signer = identity.signer
        shared.withLock {
            $0.selfNode = status.selfNode
            $0.ownUser = status.selfNode?.owner
            $0.identity = (identity.device, identity.signer.publicKey, Self.isEnclave(identity.signer))
        }
    }

    package var handshaking: Int { shaking.count }

    private func underway(from remote: String) -> Int { shaking.values.filter { $0.remote == remote }.count }

    var handshakesRunning: Int { shaking.keys.count { held[$0] == nil } }

    package func keeps(_ id: UUID) -> Bool { kept[id] != nil }
}

private final class WeakNet: @unchecked Sendable {
    weak var net: MacNet?
    weak var connection: PhoneConnection?
    init(_ net: MacNet) { self.net = net }
}
