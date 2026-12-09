import Foundation
import Synchronization
import Tailnet

package enum BoxNodes {
    package struct Candidate: Equatable, Sendable {
        package var key: String
        package var address: String
        package var name: String
        package var known: Bool

        package init(key: String, address: String, name: String, known: Bool) {
            self.key = key
            self.address = address
            self.name = name
            self.known = known
        }
    }

    // Tailscale's peer Online flag lags a node coming up, so the newest offline node is tried once anyway.
    package static func candidates(keys: [String], names: [String], status: TailnetStatus, others: Set<String> = [], offline: Bool = false) -> [Candidate] {
        let online = status.peers.filter { $0.online && !$0.tailscaleIPs.isEmpty }
        var out: [Candidate] = []
        for key in keys {
            guard let peer = online.first(where: { $0.publicKey == key }), let address = peer.tailscaleIPs.first else { continue }
            out.append(Candidate(key: key, address: address, name: peer.hostName, known: true))
        }
        guard out.isEmpty else { return out }
        let me = status.selfNode?.userID
        let known = Set(keys).union(others)
        for peer in online where me != nil && !known.contains(peer.publicKey) && peer.userID == me && peer.tags.isEmpty && !peer.shared {
            guard named(peer.hostName, after: names), let address = peer.tailscaleIPs.first else { continue }
            out.append(Candidate(key: peer.publicKey, address: address, name: peer.hostName, known: false))
        }
        if out.isEmpty, offline {
            for key in keys {
                guard let peer = status.peers.first(where: { $0.publicKey == key }), let address = peer.tailscaleIPs.first else { continue }
                return [Candidate(key: key, address: address, name: peer.hostName, known: true)]
            }
        }
        return out
    }

    package static func every(keys: [String], names: [String], status: TailnetStatus, others: Set<String> = []) -> [Candidate] {
        var out = candidates(keys: keys, names: names, status: status, others: others)
        for key in keys where !out.contains(where: { $0.key == key }) {
            guard let peer = status.peers.first(where: { $0.publicKey == key }), let address = peer.tailscaleIPs.first else { continue }
            out.append(Candidate(key: key, address: address, name: peer.hostName, known: true))
        }
        return out
    }

    package static func race<T: Sendable>(
        _ nodes: [Candidate], close: @escaping @Sendable (T) -> Void, _ dial: @escaping @Sendable (Candidate) throws -> T
    ) throws -> (T, Candidate) {
        guard nodes.count > 1 else {
            guard let node = nodes.first else { throw RaceError.none }
            return (try dial(node), node)
        }
        let state = Mutex<(won: (T, Candidate)?, left: Int, error: (any Error)?, told: Bool)>((nil, nodes.count, nil, false))
        let done = DispatchSemaphore(value: 0)
        for node in nodes {
            DispatchQueue.global(qos: .userInitiated).async {
                let result = Result { try dial(node) }
                let (keep, tell) = state.withLock { s -> (Bool, Bool) in
                    s.left -= 1
                    var keep = false
                    switch result {
                    case .success(let made) where s.won == nil:
                        s.won = (made, node)
                        keep = true
                    case .success: break
                    case .failure(let error): s.error = error
                    }
                    let tell = !s.told && (s.won != nil || s.left == 0)
                    if tell { s.told = true }
                    return (keep, tell)
                }
                if case .success(let made) = result, !keep { close(made) }
                if tell { done.signal() }
            }
        }
        done.wait()
        return try state.withLock { s in
            guard let won = s.won else { throw s.error ?? RaceError.none }
            return won
        }
    }

    enum RaceError: Error { case none }

    // Tailscale appends -N to a host name already taken in the tailnet.
    package static func named(_ host: String, after names: [String]) -> Bool {
        let host = host.lowercased()
        for raw in names {
            let name = raw.lowercased().split(separator: ".").first.map(String.init) ?? ""
            guard !name.isEmpty else { continue }
            for base in [name, name + "-kore"] {
                if host == base { return true }
                if host.hasPrefix(base + "-"), let n = Int(host.dropFirst(base.count + 1)), n > 0 { return true }
            }
        }
        return false
    }

    // Kore's own tailnet node is userspace: no sshd answers on it.
    package static func isOwnNode(_ name: String) -> Bool {
        let name = name.lowercased()
        if name.hasSuffix("-kore") { return true }
        guard let dash = name.lastIndex(of: "-"), Int(name[name.index(after: dash)...]) != nil else { return false }
        return name[..<dash].hasSuffix("-kore")
    }

    package static func overTailnet(_ host: String) -> Bool { isTailnetAddress(host) || host.lowercased().hasSuffix(".ts.net") }

    package static func isTailnetAddress(_ host: String) -> Bool {
        if host.lowercased().hasPrefix("fd7a:115c:a1e0:") { return true }
        let parts = host.split(separator: ".").compactMap { Int($0) }
        guard parts.count == 4 else { return false }
        return parts[0] == 100 && (64...127).contains(parts[1])
    }
}
