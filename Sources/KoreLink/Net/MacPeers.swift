import Foundation
import HostClient
import KoreCore
import KoreNet
import KoreTrust
import KoreUI
import LinkProtocol
import Tailnet

@MainActor
package final class MacPeers {
    package static let shared = MacPeers()

    package struct Peer: Equatable, Sendable {
        package var id: UUID
        package var name: String
        package var online: Bool
        var takesLoginMove: Bool
        var capsKnown: Bool

        package init(id: UUID, name: String, online: Bool, takesLoginMove: Bool, capsKnown: Bool = true) {
            (self.id, self.name, self.online, self.takesLoginMove, self.capsKnown) = (id, name, online, takesLoginMove, capsKnown)
        }
    }

    package var changed: () -> Void = {}

    private func told() {
        changed()
        LoginMoves.shared.placesChanged()
    }
    package var net: () -> MacNet? = { MacNet.shared }
    package static var idle: TimeInterval = 60
    static var answerWithin: TimeInterval = 60

    private var online: [UUID: Bool] = [:]
    private var caps: [UUID: [String]] = [:]
    private var links: [UUID: PeerLink] = [:]
    private var refreshing = false
    private var capsAsked: Set<UUID> = []
    private let queue = DispatchQueue(label: "dev.kore.mac-peers")

    package init() {}

    package func paired() -> [Peer] {
        guard let net = net() else { return [] }
        return net.pairedMacs().map {
            Peer(
                id: $0.id, name: $0.name, online: online[$0.id] ?? false, takesLoginMove: caps[$0.id]?.contains(LinkLogins.cap) ?? false,
                capsKnown: caps[$0.id] != nil)
        }
    }

    package func refresh() {
        guard !refreshing, let net = net(), let tailnet = net.host.tailnet else { return }
        refreshing = true
        capsAsked = []
        let records = net.pairedMacs()
        queue.async {
            let status = try? tailnet.status()
            var found: [UUID: Bool] = [:]
            for record in records { found[record.id] = status.flatMap { MacPeers.node(record, in: $0) }?.online ?? false }
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    self.refreshing = false
                    self.online = found
                    self.told()
                    for record in records where found[record.id] == true && self.caps[record.id] == nil && !self.capsAsked.contains(record.id) {
                        self.capsAsked.insert(record.id)
                        Task { @MainActor in await self.open(record.id) }
                    }
                }
            }
        }
    }

    package func command(_ peer: UUID, _ kind: ControlKind, _ args: ControlArgs) async -> LoginMoveResult {
        let id = UUID().uuidString.lowercased()
        guard let ready = prepared(peer) else { return LoginMoveResult(id: id, ok: false, message: "unreachable") }
        let (link, dial) = ready
        let payload = HostWire.command(id: id, .control(kind, args))
        let within = Self.answerWithin
        let (raw, heard): (Data?, [String]?) = await withCheckedContinuation { done in
            link.queue.async {
                let answer = link.request(id: id, payload, dial: dial, within: within)
                done.resume(returning: (answer, link.caps))
            }
        }
        noteCaps(peer, heard)
        guard let raw, let result = try? JSONDecoder().decode(LoginMoveResult.self, from: raw) else {
            return LoginMoveResult(id: id, ok: false, message: "unreachable")
        }
        return result
    }

    static var requestSink: @Sendable (ForwardedRequest) async -> Void = { await KoreUsage.shared.forwarded($0) }
    package static var planSink: @Sendable (PlanSnapshot) -> Void = { PlanSnapshotLog.shared.append($0) }
    var cursorsFile: URL? = KoreFolders.support.appendingPathComponent("usage/peer-cursors.json")
    static var pageWithin: TimeInterval = 15
    private var pulling: [UUID: Task<Void, Never>] = [:]

    package func catchUpUsage() async {
        let tasks = paired().filter(\.online).map { peer in Task { await self.pullUsage(peer.id) } }
        for task in tasks { await task.value }
    }

    func pullUsage(_ peer: UUID) async {
        while let running = pulling[peer] { await running.value }
        let task = Task {
            await self.pullPages(peer)
            self.pulling[peer] = nil
        }
        pulling[peer] = task
        await task.value
    }

    private func pullPages(_ peer: UUID) async {
        guard let ready = prepared(peer) else { return }
        let (link, dial) = ready
        var cursor = cursors()[peer.uuidString.lowercased()]
        for _ in 0..<100 {
            let id = UUID().uuidString.lowercased()
            let ask = (try? JSONEncoder().encode(UsageWire.Since(id: id, cursor: cursor, plan: true))) ?? Data()
            let within = Self.pageWithin
            let (raw, heard): (Data?, [String]?) = await withCheckedContinuation { done in
                link.queue.async {
                    guard link.ensure(dial) != nil, link.caps?.contains(MacPeerLink.usageCap) == true else { return done.resume(returning: (nil, link.caps)) }
                    done.resume(returning: (link.request(id: id, ask, dial: dial, within: within), link.caps))
                }
            }
            noteCaps(peer, heard)
            guard let raw, let page = try? JSONDecoder().decode(UsageWire.Page.self, from: raw), page.id == id else { return }
            let key = LoginMoves.macKey(peer)
            for line in page.lines {
                if line.isPlan {
                    if let snapshot = HostConnection.planSnapshot(line, key: key, source: "mac") { Self.planSink(snapshot) }
                } else if line.acct != nil {
                    var request = HostConnection.forwarded(line, key: key, title: nil)
                    request.account = line.acct
                    await Self.requestSink(request)
                }
            }
            cursor = page.cursor
            saveCursor(peer, page.cursor)
            guard page.more, !page.lines.isEmpty else { return }
        }
    }

    private func cursors() -> [String: Int] {
        guard let file = cursorsFile, let data = try? Data(contentsOf: file) else { return [:] }
        return (try? JSONDecoder().decode([String: Int].self, from: data)) ?? [:]
    }

    private func saveCursor(_ peer: UUID, _ cursor: Int) {
        guard let file = cursorsFile else { return }
        var all = cursors()
        all[peer.uuidString.lowercased()] = cursor
        guard let data = try? JSONEncoder().encode(all) else { return }
        try? FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? data.write(to: file, options: .atomic)
    }

    private func open(_ peer: UUID) async {
        guard let ready = prepared(peer) else { return }
        let (link, dial) = ready
        let heard: [String]? = await withCheckedContinuation { done in
            link.queue.async {
                _ = link.ensure(dial)
                done.resume(returning: link.caps)
            }
        }
        noteCaps(peer, heard)
    }

    private func noteCaps(_ peer: UUID, _ heard: [String]?) {
        guard let known = heard, caps[peer] != known else { return }
        let first = caps[peer] == nil
        caps[peer] = known
        online[peer] = true
        told()
        if first, known.contains(MacPeerLink.usageCap) { Task { await self.pullUsage(peer) } }
    }

    private func prepared(_ peer: UUID) -> (PeerLink, PeerLink.Dial)? {
        guard let net = net(), let tailnet = net.host.tailnet, let me = net.identity, let selfNode = net.selfNode,
              let record = net.pairedMacs().first(where: { $0.id == peer })
        else { return nil }
        let link = links[peer] ?? PeerLink(idle: Self.idle)
        links[peer] = link
        return (link, PeerLink.Dial(tailnet: tailnet, record: record, device: me.device, signer: me.signer, selfNode: selfNode, book: net.host.book))
    }

    nonisolated static func node(_ record: DeviceRecord, in status: TailnetStatus) -> TailnetStatus.Peer? {
        if let peer = status.peers.first(where: { record.nodeKeys.contains($0.publicKey) }) { return peer }
        let host = MacNet.shortName(record.fqdn).lowercased()
        guard !host.isEmpty else { return nil }
        return status.peers.first { $0.hostName.lowercased() == host && $0.os == "macOS" && !$0.shared }
    }
}

final class PeerLink: @unchecked Sendable {
    struct Dial: @unchecked Sendable {
        var tailnet: any Tailnet
        var record: DeviceRecord
        var device: UUID
        var signer: any IdentitySigner
        var selfNode: TailnetStatus.SelfNode
        var book: DeviceBook
    }

    let queue = DispatchQueue(label: "dev.kore.mac-peer")
    private var session: NetSession?
    private(set) var caps: [String]?
    private var used = Date()
    let idle: TimeInterval

    init(idle: TimeInterval) { self.idle = idle }

    func ensure(_ dial: Dial) -> NetSession? {
        dispatchPrecondition(condition: .onQueue(queue))
        if let session, case .established = session.state { return session }
        session = nil
        guard let (opened, early) = Self.connect(dial) else { return nil }
        for payload in early { take(payload) }
        let until = Date().addingTimeInterval(5)
        while caps == nil, Date() < until {
            guard case .established = opened.state else { return nil }
            for message in opened.pump() { take(message.payload) }
            if caps == nil { _ = Sockets.wait(opened.descriptor, write: opened.canWrite, timeoutMs: 100) }
        }
        session = opened
        return opened
    }

    func request(id: String, _ payload: Data, dial: Dial, within: TimeInterval) -> Data? {
        dispatchPrecondition(condition: .onQueue(queue))
        guard let session = ensure(dial) else { return nil }
        do { try session.send(payload, queue: .interactive, stream: 1) } catch { return drop() }
        let until = Date().addingTimeInterval(within)
        while Date() < until {
            for message in session.pump() {
                if let answer = take(message.payload, waiting: id) {
                    used = Date()
                    closeWhenIdle()
                    return answer
                }
            }
            guard case .established = session.state else { return drop() }
            _ = Sockets.wait(session.descriptor, write: session.canWrite, timeoutMs: 250)
        }
        return drop()
    }

    private func drop() -> Data? {
        session?.close("quit")
        session = nil
        return nil
    }

    @discardableResult
    private func take(_ payload: Data, waiting: String? = nil) -> Data? {
        guard let object = (try? JSONSerialization.jsonObject(with: payload)) as? [String: Any], let type = object["t"] as? String else { return nil }
        if type == "welcome" { caps = object["caps"] as? [String] ?? [] }
        if type == "result" || type == UsageWire.page, let waiting, object["id"] as? String == waiting { return payload }
        return nil
    }

    private func closeWhenIdle() {
        let idle = self.idle
        queue.asyncAfter(deadline: .now() + idle) { [weak self] in
            guard let self, Date().timeIntervalSince(self.used) >= idle - 0.5 else { return }
            _ = self.drop()
        }
    }

    static func connect(_ dial: Dial) -> (NetSession, [Data])? {
        guard let status = try? dial.tailnet.status(), let own = dial.selfNode.owner, let node = MacPeers.node(dial.record, in: status), node.online,
              let address = node.tailscaleIPs.first, let who = try? dial.tailnet.whois(address),
              who.userId == own, who.node.tags.isEmpty
        else { return nil }
        var setup = NetSession.Client(
            local: NetLocal(device: dial.device, kind: .mac, nodeKey: dial.selfNode.publicKey, signer: dial.signer), route: .tailnet,
            peer: NetPeerFacts(nodeKey: who.node.key, userId: who.userId, tags: who.node.tags), book: dial.book, server: dial.record.id, service: "link")
        setup.ownUser = own
        guard let fd = try? dial.tailnet.dial(address, port: NetListener.macPort) else { return nil }
        let session = NetSession(fd: fd, role: .client(setup))
        var early: [Data] = []
        guard case .established = handshake(session, early: &early) else { return nil }
        return (session, early)
    }

    static func handshake(_ session: NetSession, early: inout [Data]) -> NetSession.State {
        while true {
            early += session.pump().map(\.payload)
            guard case .handshaking = session.state else { return session.state }
            _ = Sockets.wait(session.descriptor, write: session.canWrite, timeoutMs: 250)
        }
    }
}

@MainActor
package final class MacPairing {
    private unowned let net: MacNet
    private var tick: (() -> Void)?
    private var asking: Set<String> = []
    private var declined: Set<String> = []
    private let queue = DispatchQueue(label: "dev.kore.mac-pairing", attributes: .concurrent)
    package static var every: TimeInterval = 3
    package var paired: (DeviceRecord) -> Void = { _ in }

    init(net: MacNet) { self.net = net }

    func start() {
        stop()
        declined = []
        knock()
    }

    func stop() {
        tick?()
        tick = nil
    }

    enum Outcome: Sendable {
        case paired(DeviceRecord)
        case declined
        case notNow
    }

    package func knock() {
        tick = nil
        guard net.addOpen else { return }
        tick = net.schedule(Self.every) { [weak self] in self?.knock() }
        guard let tailnet = net.host.tailnet, let me = net.identity, let selfNode = net.selfNode, let own = selfNode.owner else { return }
        let known = Set(net.pairedMacs().flatMap(\.nodeKeys))
        let skip = known.union(asking).union(declined).union([selfNode.publicKey])
        let book = net.host.book
        let name = net.host.macName
        let window = MacNet.holdFor + 5
        queue.async { [weak self] in
            guard let status = try? tailnet.status() else { return }
            let candidates = status.peers.filter { $0.online && $0.os == "macOS" && $0.userID == own && $0.tags.isEmpty && !$0.shared && !skip.contains($0.publicKey) }
            for peer in candidates {
                guard let address = peer.tailscaleIPs.first else { continue }
                DispatchQueue.main.async { MainActor.assumeIsolated { _ = self?.asking.insert(peer.publicKey) } }
                self?.queue.async {
                    let outcome = MacPairing.enroll(
                        tailnet: tailnet, address: address, nodeKey: peer.publicKey, device: me.device, signer: me.signer, selfNode: selfNode, book: book,
                        name: name, window: window)
                    DispatchQueue.main.async { MainActor.assumeIsolated { self?.settle(peer.publicKey, outcome) } }
                }
            }
        }
    }

    private func settle(_ nodeKey: String, _ outcome: Outcome) {
        asking.remove(nodeKey)
        switch outcome {
        case .paired(let record):
            do {
                try net.host.book.update { devices in
                    if let held = devices.first(where: { $0.id == record.id }) {
                        guard held.identityKey == record.identityKey else { throw TrustError.refused("identity key differs") }
                        return
                    }
                    devices.append(record)
                }
            } catch {
                NetAudit.line("pair", ["device": record.id.uuidString.lowercased(), "outcome": "book"])
                return
            }
            net.paired(with: record)
            paired(record)
            MacPeers.shared.refresh()
        case .declined:
            declined.insert(nodeKey)
        case .notNow:
            break
        }
    }

    nonisolated static func enroll(
        tailnet: any Tailnet, address: String, nodeKey: String, device: UUID, signer: any IdentitySigner, selfNode: TailnetStatus.SelfNode,
        book: DeviceBook, name: String, window: TimeInterval
    ) -> Outcome {
        guard let own = selfNode.owner, let who = try? tailnet.whois(address), who.node.key == nodeKey, who.userId == own, who.node.tags.isEmpty else {
            return .notNow
        }
        var setup = NetSession.Client(
            local: NetLocal(device: device, kind: .mac, nodeKey: selfNode.publicKey, signer: signer), route: .tailnet,
            peer: NetPeerFacts(nodeKey: who.node.key, userId: who.userId, tags: who.node.tags), book: book, server: UUID(), service: "link")
        setup.ownUser = own
        setup.pinFirst = true
        setup.window = window
        setup.enroll = NetControl.Enroll(name: name, kind: .mac, identityKey: signer.publicKey, enclaveKey: MacIdentity.isEnclave(signer))
        guard let fd = try? tailnet.dial(address, port: NetListener.macPort) else { return .notNow }
        let session = NetSession(fd: fd, role: .client(setup))
        var early: [Data] = []
        switch PeerLink.handshake(session, early: &early) {
        case .established:
            defer { session.close("quit") }
            guard let learned = session.learned else { return .notNow }
            let said = session.directory?.first { $0.id == learned.device && $0.identityKey == learned.identityKey }
            let record = DeviceRecord(
                id: learned.device, name: MacNet.clean(said?.name ?? MacNet.shortName(who.node.name)), kind: .mac, abilities: .run, owner: true,
                identityKey: learned.identityKey, nodeKeys: [who.node.key], userId: who.userId, fqdn: who.node.name, issuedBy: device, added: Date(),
                lastSeen: Date())
            guard (try? record.validate()) != nil else { return .notNow }
            return .paired(record)
        case .closed(let reason):
            return reason == "bye " + NetControl.Reason.refused || reason == "bye " + NetControl.Reason.timeout ? .declined : .notNow
        case .handshaking:
            return .notNow
        }
    }
}
