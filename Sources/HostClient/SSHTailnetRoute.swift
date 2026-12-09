import Foundation
import KoreCore
import KoreTrust
import Synchronization
import Tailnet

package enum SSHTailnetRoute {
    package struct Current: @unchecked Sendable {
        package var tailnet: any Tailnet

        package init(tailnet: any Tailnet) { self.tailnet = tailnet }
    }

    private static let current = Mutex<Current?>(nil)
    private static let live = Mutex<[String: String]>([:])
    private static let lastStatus = Mutex<TailnetStatus?>(nil)
    private static let said = Mutex<[String: String]>([:])
    package static let changed = Notification.Name("SSHTailnetRoute.changed")
    private static func announce() { NotificationCenter.default.post(name: changed, object: nil) }

    private static let resolved = Mutex<[String: (at: Date, host: String, jump: Bool, keyAlias: Bool)]>([:])

    package static func set(_ now: Current?) {
        current.withLock { $0 = now }
        lastStatus.withLock { $0 = nil }
        announce()
    }

    package static func linked(_ alias: String, node: String?) {
        let before = live.withLock { nodes -> String? in
            let old = nodes[alias]
            nodes[alias] = node
            return old
        }
        if before != node, node != nil { announce() }
    }

    package static func heard(_ status: TailnetStatus?) { lastStatus.withLock { $0 = status } }

    nonisolated(unsafe) package static var resolves = !KoreLog.isTestProcess

    package static func options(for alias: String) -> [String] {
        guard resolves, let now = current.withLock({ $0 }), let found = resolve(alias) else { return [] }
        let status = Thread.isMainThread ? lastStatus.withLock({ $0 }) : (try? now.tailnet.status()) ?? lastStatus.withLock({ $0 })
        let made = decide(
            host: found.host, jump: found.jump, keyAlias: found.keyAlias, status: status, live: live.withLock { $0[alias] })
        let line = made.filter { !$0.hasPrefix("-") }.joined(separator: " ")
        if !made.isEmpty, said.withLock({ $0.updateValue(line, forKey: alias) }) != line { HostLog.note(alias, "ssh route", line) }
        return made
    }

    package static func options(forAlias alias: String) async -> [String] {
        guard resolves, current.withLock({ $0 }) != nil else { return [] }
        return await Task.detached(priority: .userInitiated) { options(for: alias) }.value
    }

    package struct Route: Equatable, Sendable {
        package var target: String?
        package var options: [String]
    }

    package static func route(
        host: String, jump: Bool, keyAlias: Bool, status: TailnetStatus?, known: [BoxNodes.Candidate] = [], live: String? = nil
    ) -> Route {
        let options = decide(host: host, jump: jump, keyAlias: keyAlias, status: status, known: known, live: live)
        let target = zip(options, options.dropFirst()).first { $0.0 == "-o" && $0.1.hasPrefix("HostName=") }.map { String($0.1.dropFirst(9)) }
        return Route(target: target == IPAddress(host)?.description || target == host ? nil : target, options: options)
    }

    package static func decide(
        host: String, jump: Bool, keyAlias: Bool, status: TailnetStatus?, known: [BoxNodes.Candidate] = [], live: String? = nil
    ) -> [String] {
        guard !jump, let status else { return [] }
        let ip = IPAddress(host)
        let name = host.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "."))
        let suffix = status.selfNode.map { $0.dnsName.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: ".")).split(separator: ".").dropFirst().joined(separator: ".") } ?? ""
        let magic = ip == nil && (name.hasSuffix(".ts.net") || (!suffix.isEmpty && name.hasSuffix("." + suffix)))
        guard ip?.isTailnet == true || magic else { return [] }
        let named = status.peers.first { peer in
            if let ip { return peer.tailscaleIPs.contains { IPAddress($0) == ip } }
            return sameName(peer.hostName, host)
        }
        var target = ip.map(\.description) ?? host
        let namedOnline = named?.online == true
        let ranked = known.filter { !BoxNodes.isOwnNode($0.name) }
        let linkedAt = live.flatMap { key in status.peers.first { $0.publicKey == key && !BoxNodes.isOwnNode($0.hostName) } }?.tailscaleIPs
            .compactMap(IPAddress.init).sorted { $0.isV4 && !$1.isV4 }.first
        if let linkedAt {
            target = linkedAt.description
        } else if !namedOnline, let first = ranked.first(where: { $0.address != target }) {
            target = first.address
        } else if let named, !named.online {
            let base = named.hostName.lowercased().hasSuffix("-kore") ? String(named.hostName.dropLast(5)) : named.hostName
            let sibling = status.peers.first { peer in
                peer.online && peer.publicKey != named.publicKey && peer.userID == named.userID && (peer.tags.isEmpty == named.tags.isEmpty)
                    && peer.hostName.lowercased() == base.lowercased()
            }
            if let address = sibling?.tailscaleIPs.compactMap(IPAddress.init).sorted(by: { $0.isV4 && !$1.isV4 }).first { target = address.description }
        }
        var options: [String] = []
        let moved = target != (ip?.description ?? host)
        if moved {
            options += ["-o", "HostName=\(target)"]
            if !keyAlias { options += ["-o", "HostKeyAlias=\(host)"] }
        }
        return options
    }

    static func sameName(_ hostName: String, _ dns: String) -> Bool {
        let first = dns.split(separator: ".").first.map { $0.lowercased() } ?? ""
        return !first.isEmpty && first == hostName.lowercased()
    }

    private static func resolve(_ alias: String) -> (host: String, jump: Bool, keyAlias: Bool)? {
        if let kept = resolved.withLock({ $0[alias] }), Date().timeIntervalSince(kept.at) < 30 { return (kept.host, kept.jump, kept.keyAlias) }
        let address = BoxAddress(alias)
        let process = Process()
        process.executableURL = URL(fileURLWithPath: SSHTransport.ssh)
        process.arguments = ["-G"] + (address?.options ?? []) + ["--", address?.host ?? alias]
        let out = Pipe()
        process.standardOutput = out
        process.standardError = FileHandle.nullDevice
        process.standardInput = FileHandle.nullDevice
        guard (try? process.run()) != nil else { return nil }
        let data = out.fileHandleForReading.readAll().data
        process.waitUntilExit()
        guard process.terminationStatus == 0 else { return nil }
        var host: String?
        var jump = false
        var keyAlias = false
        for line in String(decoding: data, as: UTF8.self).split(whereSeparator: \.isNewline) {
            let parts = line.split(separator: " ", maxSplits: 1).map(String.init)
            guard parts.count == 2 else { continue }
            switch parts[0] {
            case "hostname": host = parts[1]
            case "proxyjump": jump = parts[1] != "none"
            case "hostkeyalias": keyAlias = parts[1] != "none"
            default: break
            }
        }
        guard let host else { return nil }
        resolved.withLock { $0[alias] = (Date(), host, jump, keyAlias) }
        return (host, jump, keyAlias)
    }
}
