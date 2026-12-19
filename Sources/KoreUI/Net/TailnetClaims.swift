import Foundation
import HostClient

@MainActor
final class TailnetClaims: BoxClaims {
    struct Search {
        var reaches: () -> Bool
        var nodes: () -> [String]?
        var listening: ([String]) async -> [TailnetBox]
        var hold: (Bool) -> Void
        var readStatus: () -> Void

        @MainActor static var korenet: Search? {
            guard let net = KoreNetSwitch.shared else { return nil }
            let unknown = { net.status.map { KoreNetSwitch.candidates($0, known: net.knownNodeKeys) } }
            return Search(
                reaches: { net.state.reaches }, nodes: { unknown()?.map(\.publicKey) },
                listening: { keys in
                    let peers = (unknown() ?? []).filter { keys.contains($0.publicKey) }
                    return peers.isEmpty ? [] : await net.koreHostPeers(among: peers)
                },
                hold: { net.hold("newbox", $0) }, readStatus: { net.readStatus() })
        }
    }

    private var waiting: Task<Void, Never>?
    private var wake: CheckedContinuation<ClaimPeer?, Never>?
    private var learned: [String: BoxClaim] = [:]
    private var asks = 0
    private let search: () -> Search?
    private let pause: () async -> Void

    init(search: @escaping () -> Search? = { .korenet }, pause: @escaping () async -> Void = { try? await Task.sleep(for: .seconds(3)) }) {
        self.search = search
        self.pause = pause
    }

    private var net: KoreNetSwitch? { KoreNetSwitch.shared }

    func peers() async -> [ClaimPeer] {
        guard let net, net.state.reaches else { return [] }
        return await net.koreHostPeers().map(Self.peer)
    }

    func newBox() async -> ClaimPeer? {
        cancel()
        guard let search = search(), search.reaches() else { return nil }
        let mine = asks
        search.hold(true)
        defer { search.hold(false) }
        let before = Set(await search.listening(search.nodes() ?? []).map(\.nodeKey))
        guard asks == mine else { return nil }
        let pause = pause
        return await withCheckedContinuation { wake in
            self.wake = wake
            waiting = Task { @MainActor [weak self] in
                while !Task.isCancelled {
                    let unseen = (search.nodes() ?? []).filter { !before.contains($0) }
                    if !unseen.isEmpty, let found = await search.listening(unseen).first, !Task.isCancelled {
                        self?.answer(Self.peer(found))
                        return
                    }
                    await pause()
                    search.readStatus()
                }
            }
        }
    }

    private func answer(_ peer: ClaimPeer?) {
        wake?.resume(returning: peer)
        wake = nil
    }

    func cancel() {
        asks += 1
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
