import Foundation
import HostClient

@MainActor
final class TailnetClaims: BoxClaims {
    private var waiting: Task<Void, Never>?
    private var wake: CheckedContinuation<ClaimPeer?, Never>?
    private var learned: [String: BoxClaim] = [:]

    private var net: KoreNetSwitch? { KoreNetSwitch.shared }

    func peers() async -> [ClaimPeer] {
        guard let net, net.state.reaches else { return [] }
        return await net.koreHostPeers().map(Self.peer)
    }

    func newBox() async -> ClaimPeer? {
        cancel()
        guard let net, net.state.reaches else { return nil }
        net.hold("newbox", true)
        defer { net.hold("newbox", false) }
        let before = Set(net.status.map { KoreNetSwitch.candidates($0, known: net.knownNodeKeys) }?.map(\.publicKey) ?? [])
        return await withCheckedContinuation { wake in
            self.wake = wake
            waiting = Task { @MainActor [weak self] in
                while !Task.isCancelled {
                    await Observed.until { net.status != nil }
                    let fresh = net.status.map { KoreNetSwitch.candidates($0, known: net.knownNodeKeys) }?.filter { !before.contains($0.publicKey) } ?? []
                    if !fresh.isEmpty, let found = await net.koreHostPeers(among: fresh).first {
                        self?.answer(Self.peer(found))
                        return
                    }
                    let seen = net.status
                    await Observed.until { net.status != seen || Task.isCancelled }
                    net.readStatus()
                }
            }
        }
    }

    private func answer(_ peer: ClaimPeer?) {
        wake?.resume(returning: peer)
        wake = nil
    }

    func cancel() {
        waiting?.cancel()
        waiting = nil
        answer(nil)
    }

    func claim(_ peer: ClaimPeer) async -> Result<DeviceCardInfo, ClaimRefusal> {
        guard let mac = net?.claimMac() else { return .failure(ClaimRefusal("Turn KoreNet on first")) }
        let (nodeKey, name) = (peer.nodeKey, peer.name)
        let result = await Task.detached { () -> Result<BoxClaim, ClaimFailure> in
            do {
                return NetClaim.learn(try mac(), nodeKey: nodeKey, name: name)
            } catch {
                return .failure(.unreachable("\(error)"))
            }
        }.value
        switch result {
        case .success(let claim):
            learned[peer.nodeKey] = claim
            return .success(.box(
                name: peer.name, node: peer.name, address: claim.address, login: peer.login, firstSeen: Date(), device: claim.device, key: claim.identityKey,
                claim: true))
        case .failure(let why):
            HostLog.note("korenet", "claim", "\(peer.name): \(why)")
            return .failure(ClaimRefusal(why.line))
        }
    }

    func allow(_ peer: ClaimPeer, code: String) async -> Result<String, ClaimRefusal> {
        guard let claim = learned.removeValue(forKey: peer.nodeKey), let net, let mac = net.claimMac() else { return .failure(ClaimRefusal("Turn KoreNet on first")) }
        let result = await Task.detached { () -> Result<Void, ClaimFailure> in
            do {
                return NetClaim.finish(try mac(), claim, code: code)
            } catch {
                return .failure(.unreachable("\(error)"))
            }
        }.value
        if case .failure(let why) = result {
            HostLog.note("korenet", "claim", "\(peer.name): \(why)")
            return .failure(ClaimRefusal(why.line))
        }
        net.claimed(claim)
        return .success(claim.id.raw)
    }

    private static func peer(_ box: TailnetBox) -> ClaimPeer {
        ClaimPeer(name: box.name, address: box.address, nodeKey: box.nodeKey, login: box.login)
    }
}
