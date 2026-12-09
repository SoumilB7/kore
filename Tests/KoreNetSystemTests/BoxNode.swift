import Foundation
import KoreNet
import KoreTrust
import LinkProtocol
import Synchronization
import Tailnet

@testable import KoreHost

final class WeakRef<T: AnyObject>: @unchecked Sendable {
    weak var value: T?
    init(_ value: T) { self.value = value }
}

@MainActor
final class BoxNode {
    let alias: String
    let root: URL
    let paths: HostPaths
    let ip: String
    let nodeKey: String
    let net: SharedTailnet
    private(set) var host: HostDaemon!
    private(set) var grant: Grant!
    private(set) var attach: InProcessAttach!
    private var journal: UUID?
    private let pulse: Pulse
    private(set) var starts = 0
    private(set) var up = false
    let own: Bool
    let beside: Bool
    let ownIP: String
    let ownKey: String
    private let ownState: OwnState
    let journalBox = JournalLines()
    final class JournalLines: Sendable { let lines = Mutex<[String]>([]) }
    var journalLines: [String] { journalBox.lines.withLock { $0 } }
    final class OwnState: Sendable {
        let signed: Mutex<Bool>
        let installed = Mutex(true)
        let expired = Mutex(false)
        let watches = Mutex<[Int: @Sendable () -> Void]>([:])
        init(_ signed: Bool) { self.signed = Mutex(signed) }
    }

    init(
        alias: String, root: URL, ip: String, net: SharedTailnet, pulse: Pulse, tailscale: BackendState = .running, own: Bool = false, beside: Bool = false,
        ownSignedIn: Bool = false, tailscaleInstalled: Bool = true
    ) throws {
        self.own = own
        self.beside = beside
        ownIP = "100.64.2." + (ip.split(separator: ".").last.map(String.init) ?? "1")
        ownKey = "nodekey:\(alias)-kore"
        ownState = OwnState(ownSignedIn)
        ownState.installed.withLock { $0 = tailscaleInstalled }
        self.alias = alias
        self.root = root
        self.ip = ip
        nodeKey = "nodekey:\(alias)"
        self.net = net
        self.pulse = pulse
        let work = root.appendingPathComponent("work")
        try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
        paths = HostPaths(environment: [
            "HOME": root.path, "XDG_STATE_HOME": root.appendingPathComponent("state").path,
            "XDG_RUNTIME_DIR": root.appendingPathComponent("run").path, "XDG_CONFIG_HOME": root.appendingPathComponent("config").path,
        ])
        try HostConfig(folders: [work.path]).save(paths.config)
        var node = SharedTailnet.Node(name: alias, kind: .box, ip: ip, nodeKey: nodeKey, bindIP: "127.0.0.1")
        node.state = tailscale
        node.userspace = own
        let me = WeakRef(self)
        let state = paths.netState
        node.greet = { fd, remote in
            let line = (try? String(contentsOf: state, encoding: .utf8)) ?? ""
            guard line.hasPrefix("listening") else { return false }
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard let box = me.value, let hostNet = box.host?.net, hostNet.listening, let tailnet = hostNet.tailnet,
                          let who = try? tailnet.whois(remote)
                    else { return Sockets.closeFD(fd) }
                    hostNet.greet(fd, route: .tailnet, facts: HostNet.facts(who), whois: who, remote: remote)
                }
            }
            return true
        }
        net.add(node)
        if beside {
            var ownNode = SharedTailnet.Node(name: alias + "-kore", kind: .box, ip: ownIP, nodeKey: ownKey, bindIP: "127.0.0.1")
            ownNode.state = .stopped
            ownNode.userspace = true
            ownNode.greet = node.greet
            net.add(ownNode)
        }
        let lines = journalBox
        journal = HostJournal.watch { [pulse] line in
            lines.lines.withLock { $0.append("\(line)") }
            pulse.beat()
        }
        try start()
        grant = try GrantStore(paths.grants).allow("laptop", control: .full, socket: paths.socket)
        attach = InProcessAttach(socket: paths.netSocket, grant: grant)
    }

    private func start() throws {
        let host = HostDaemon.forTest(paths: paths)
        host.deviceName = alias
        let tailnet = NodeNet(net, ip: ip)
        if beside {
            let (net, ip, ownIP, ownKey, alias) = (net, ip, ownIP, ownKey, alias)
            let state = ownState
            let installedNet = NodeNet(net, ip: ip)
            let ownNet = NodeNet(net, ip: ownIP)
            host.boxTailnet = BoxTailnet(
                installed: {
                    guard state.installed.withLock({ $0 }) else { return (.missing(.absent), nil) }
                    switch net.node(ip)?.state ?? .noState {
                    case .stopped: return (.missing(.notRunning), nil)
                    case let state: return (.state(state), installedNet)
                    }
                },
                helper: { URL(fileURLWithPath: "/opt/kore/kore-tailnet") },
                start: { _, _ in
                    if net.node(ownIP) == nil {
                        var fresh = SharedTailnet.Node(name: alias + "-kore", kind: .box, ip: ownIP, nodeKey: ownKey + "-2", bindIP: "127.0.0.1")
                        fresh.userspace = true
                        fresh.greet = net.node(ip)?.greet
                        fresh.state = .needsLogin
                        net.add(fresh)
                    } else if state.expired.withLock({ $0 }) {
                        net.update(ownIP) { $0.staleRunning = true }
                        net.setState(ownIP, .running)
                    } else {
                        net.setState(ownIP, state.signed.withLock { $0 } ? .running : .needsLogin)
                    }
                    return (ownNet, { true }, { net.setState(ownIP, .stopped) })
                },
                key: { Data(repeating: 7, count: 32) },
                appears: { changed in
                    let id = state.watches.withLock { w -> Int in
                        let id = (w.keys.max() ?? 0) + 1
                        w[id] = changed
                        return id
                    }
                    return { state.watches.withLock { _ = $0.removeValue(forKey: id) } }
                })
            host.besideWait = { _ in 3600 }
        } else if own {
            host.boxTailnet = BoxTailnet(
                installed: { (.missing(.absent), nil) }, helper: { URL(fileURLWithPath: "/opt/kore/kore-tailnet") },
                start: { _, _ in (tailnet, { true }, {}) }, key: { Data(repeating: 7, count: 32) })
        } else {
            host.makeTailnet = { tailnet }
        }
        host.netPort = 0
        try host.start()
        self.host = host
        starts += 1
        up = true
        pulse.beat()
    }

    func signInOwn() {
        guard beside else { return net.setState(ip, .running) }
        ownState.signed.withLock { $0 = true }
        ownState.expired.withLock { $0 = false }
        if net.node(ownIP)?.deleted == true {
            net.update(ownIP) {
                $0.deleted = false
                $0.dark = false
                $0.nodeKey = ownKey + "-new"
            }
        }
        if net.node(ownIP)?.state == .needsLogin { net.setState(ownIP, .running) }
    }

    func stopTailscaled() {
        net.setState(ip, .stopped)
        host.net?.rebind()
    }

    func startTailscaled() {
        net.setState(ip, .running)
        for watch in ownState.watches.withLock({ Array($0.values) }) { watch() }
    }

    func signOutTailscale() {
        net.setState(ip, .needsLogin)
        host.net?.rebind()
    }

    func signInTailscale() { net.setState(ip, .running) }

    func installTailscale() {
        ownState.installed.withLock { $0 = true }
        startTailscaled()
    }

    func reregisterTailscale(_ address: String) {
        var fresh = SharedTailnet.Node(name: alias + "-1", kind: .box, ip: address, nodeKey: nodeKey + "-re", bindIP: "127.0.0.1")
        fresh.greet = net.node(ip)?.greet
        net.setState(ip, .stopped)
        net.add(fresh)
    }

    func removeOwnInAdmin() {
        ownState.signed.withLock { $0 = false }
        net.remove(ownIP)
    }

    func deleteOwn() {
        ownState.signed.withLock { $0 = false }
        net.delete(ownIP)
    }

    func expireOwn() {
        ownState.signed.withLock { $0 = false }
        ownState.expired.withLock { $0 = true }
        host.ownHeard(.signedOut(.expired))
    }

    var onOwn: Bool { net.node(ownIP)?.online == true && host.net?.userspace == true }

    func signOutOwn() { net.setState(ip, .needsLogin) }

    var ownTailnet: NetNodeWire.Own? { host.ownTailnet }

    func setNet(_ on: Bool) throws { try host.setNet(on) }

    func restart() throws {
        host.stop(restarting: true)
        host = nil
        try start()
    }

    func stop() {
        up = false
        host?.stop()
        if let journal { HostJournal.unwatch(journal) }
        journal = nil
    }

    var devices: [DeviceRecord] { host.devices.all() }
    var device: UUID? { host.net?.identity.device }
    var netOn: Bool { host.config.netOn }
    var listening: Bool { host.net?.listening == true }
    var handshaking: Bool { (host?.net?.handshaking(.tailnet) ?? 0) > 0 }
    var pending: [PendingDevice] { host.devices.pending() }
}
