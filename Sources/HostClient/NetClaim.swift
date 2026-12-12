import Foundation
import KoreNet
import KoreTrust
import Tailnet

package struct BoxClaim: Equatable, Sendable {
    package var device: UUID
    package var identityKey: Data
    package var nodeKey: String
    package var userId: Int64?
    package var name: String
    package var fqdn: String
    package var address: String

    package var id: NodeID { NodeID(device.uuidString.lowercased()) }
}

package enum ClaimFailure: Error, Equatable, Sendable {
    case notWaiting
    case notYours
    case unreachable(String)
    case wrongCode
    case otherKey

    package var line: String {
        switch self {
        case .notWaiting: "waiting · run kore-host join again"
        case .notYours: "isn't on your account"
        case .unreachable: "didn't answer · try again"
        case .wrongCode: "the claim code didn't match · check kore-host join's and try again"
        case .otherKey: "that code isn't for this key · check both against kore-host join"
        }
    }
}

package enum NetClaim {
    package struct Mac: @unchecked Sendable {
        package var tailnet: any Tailnet
        package var device: UUID
        package var signer: any IdentitySigner
        package var book: DeviceBook
        package var name: String

        package init(tailnet: any Tailnet, device: UUID, signer: any IdentitySigner, book: DeviceBook, name: String) {
            self.tailnet = tailnet
            self.device = device
            self.signer = signer
            self.book = book
            self.name = name
        }
    }

    package static func learn(_ mac: Mac, nodeKey: String, name: String) -> Result<BoxClaim, ClaimFailure> {
        let facts: Facts
        switch Self.facts(mac, nodeKey: nodeKey) {
        case .success(let found): facts = found
        case .failure(let why): return .failure(why)
        }
        var setup = facts.setup(mac, server: UUID())
        setup.learn = true
        setup.enroll = NetControl.Enroll(name: mac.name, kind: .mac, identityKey: mac.signer.publicKey, enclaveKey: MacIdentity.isEnclave(mac.signer))
        let session: NetSession
        do {
            session = NetSession(fd: try mac.tailnet.dial(facts.address, port: NetListener.port), role: .client(setup))
        } catch {
            return .failure(.unreachable("\(error)"))
        }
        let end = handshake(session)
        if case .established(let peer) = end {
            session.close("quit")
            return .success(BoxClaim(
                device: peer.record.id, identityKey: peer.record.identityKey, nodeKey: facts.who.node.key, userId: facts.who.userId, name: name,
                fqdn: facts.who.node.name, address: facts.address))
        }
        guard case .closed(let reason) = end else {
            session.close(NetControl.Reason.refused)
            return .failure(.unreachable("handshake"))
        }
        if session.welcomedWhileLearning, let learned = session.learned {
            return .success(BoxClaim(
                device: learned.device, identityKey: learned.identityKey, nodeKey: facts.who.node.key, userId: facts.who.userId, name: name,
                fqdn: facts.who.node.name, address: facts.address))
        }
        switch reason {
        case "bye " + NetControl.Reason.claim:
            guard let learned = session.learned else { return .failure(.unreachable("no identity key")) }
            return .success(BoxClaim(
                device: learned.device, identityKey: learned.identityKey, nodeKey: facts.who.node.key, userId: facts.who.userId, name: name,
                fqdn: facts.who.node.name, address: facts.address))
        case "bye " + NetControl.Reason.unknown:
            return .failure(.notWaiting)
        default:
            return .failure(.unreachable(reason))
        }
    }

    package static func finish(_ mac: Mac, _ claim: BoxClaim, code: String, now: Date = Date()) -> Result<Void, ClaimFailure> {
        guard let secret = ClaimCode.secret(code, key: claim.identityKey) else { return .failure(.otherKey) }
        let facts: Facts
        switch Self.facts(mac, nodeKey: claim.nodeKey) {
        case .success(let found): facts = found
        case .failure(let why): return .failure(why)
        }
        let record = DeviceRecord(
            id: claim.device, name: claim.name, kind: .box, abilities: [.read, .ask, .run], identityKey: claim.identityKey, nodeKeys: [claim.nodeKey],
            userId: facts.who.userId, tags: facts.who.node.tags, fqdn: facts.who.node.name, added: now)
        var pinned = false
        do {
            try mac.book.update { devices in
                if let held = devices.first(where: { $0.id == claim.device }) {
                    guard held.identityKey == claim.identityKey else { throw TrustError.refused("identity key differs") }
                    return
                }
                devices.append(record)
                pinned = true
            }
        } catch {
            return .failure(.unreachable("\(error)"))
        }
        let unpin = {
            if pinned { _ = try? mac.book.update { $0.removeAll { $0.id == claim.device } } }
        }
        var setup = facts.setup(mac, server: claim.device)
        setup.enroll = NetControl.Enroll(
            name: mac.name, kind: .mac, identityKey: mac.signer.publicKey, claim: true, joinCode: secret, enclaveKey: MacIdentity.isEnclave(mac.signer))
        let session: NetSession
        do {
            session = NetSession(fd: try mac.tailnet.dial(facts.address, port: NetListener.port), role: .client(setup))
        } catch {
            unpin()
            return .failure(.unreachable("\(error)"))
        }
        switch handshake(session) {
        case .established:
            session.close("quit")
            return .success(())
        case .closed(let reason):
            unpin()
            if reason == "bye " + NetControl.Reason.code { return .failure(.wrongCode) }
            return .failure(reason == "bye " + NetControl.Reason.unknown ? .notWaiting : .unreachable(reason))
        case .handshaking:
            unpin()
            return .failure(.unreachable("handshake"))
        }
    }

    struct Facts {
        var me: TailnetStatus.SelfNode
        var who: TailnetWhoIs
        var address: String

        func setup(_ mac: Mac, server: UUID) -> NetSession.Client {
            var setup = NetSession.Client(
                local: NetLocal(device: mac.device, kind: .mac, nodeKey: me.publicKey, signer: mac.signer), route: .tailnet,
                peer: NetPeerFacts(nodeKey: who.node.key, userId: who.userId, tags: who.node.tags), book: mac.book, server: server, service: "link")
            setup.ownUser = me.owner
            return setup
        }
    }

    static func facts(_ mac: Mac, nodeKey: String) -> Result<Facts, ClaimFailure> {
        do {
            let status = try mac.tailnet.status()
            guard status.backendState == .running, let me = status.selfNode else { return .failure(.unreachable("Tailscale isn't running")) }
            guard let peer = status.peers.first(where: { $0.publicKey == nodeKey }), peer.online, let address = peer.tailscaleIPs.first else {
                return .failure(.unreachable("offline"))
            }
            let who = try mac.tailnet.whois(address)
            guard who.node.key == nodeKey, let own = me.owner, who.userId == own else { return .failure(.notYours) }
            return .success(Facts(me: me, who: who, address: address))
        } catch {
            return .failure(.unreachable("\(error)"))
        }
    }

    static func handshake(_ session: NetSession) -> NetSession.State {
        while true {
            _ = session.pump()
            guard case .handshaking = session.state else { return session.state }
            _ = Sockets.wait(session.descriptor, write: session.canWrite, timeoutMs: 250)
        }
    }
}

extension KoreNetSwitch {
    package func claimMac() -> (@Sendable () throws -> NetClaim.Mac)? {
        guard state.reaches, let tailnet, let env else { return nil }
        let book = book(env)
        let identities = identities
        return {
            let identity = try identities.get(env)
            return NetClaim.Mac(tailnet: tailnet, device: identity.device, signer: identity.signer, book: book, name: env.macName())
        }
    }

    package func claimed(_ claim: BoxClaim) {
        if directory.all[claim.device.uuidString.lowercased()] != nil {
            directory.update { entries in
                guard var entry = entries[claim.device.uuidString.lowercased()] else { return }
                if entry.nodeKey != claim.nodeKey { entry.lastNodeKey = entry.nodeKey }
                entry.nodeKey = claim.nodeKey
                entry.enrolled = true
                entries[entry.id.raw] = entry
            }
            HostLog.note(claim.id.raw, "korenet claim", "known box · node updated")
            return
        }
        directory.upsert(
            NodeDirectory.Entry(
                device: claim.device, name: claim.name, ssh: nil, nodeKey: claim.nodeKey, identityKey: claim.identityKey, enrolled: true, rekeyed: true))
        HostLog.note(claim.id.raw, "korenet claim", "owner")
    }
}
