import Foundation
import Observation
import HostClient
import KoreHost
import KoreNet
import KoreTrust
import LinkProtocol
import Synchronization
import Tailnet

@testable import KoreLink
@testable import KoreUI

final class SSHRoutes: Sendable {
    static let lan = "lan"
    private let routes = Mutex<[String: InProcessAttach]>([:])
    private let hosts = Mutex<[String: String]>([:])
    let dialled = Mutex<[String]>([])
    private let net: SharedTailnet
    private let macRoutes: @Sendable () -> Bool

    init(net: SharedTailnet, macRoutes: @escaping @Sendable () -> Bool) {
        self.net = net
        self.macRoutes = macRoutes
    }

    func set(_ alias: String, _ attach: InProcessAttach) { routes.withLock { $0[alias] = attach } }
    func setHost(_ alias: String, _ host: String) { hosts.withLock { $0[alias] = host } }
    func host(_ alias: String) -> String { hosts.withLock { $0[alias] } ?? Self.lan }

    func routable(_ host: String) -> Bool {
        guard host != Self.lan else { return true }
        guard macRoutes(), let node = net.node(host) else { return false }
        return node.online && !node.dark && node.kind == .box && !node.name.hasSuffix("-kore")
    }

    func reachable(_ alias: String) -> Bool { routable(host(alias)) && routes.withLock({ $0[alias] })?.reachable.withLock({ $0 }) != false }

    func dial(_ alias: String, via: String? = nil) throws -> (fd: Int32, onClose: @Sendable () -> Void) {
        let target = via ?? host(alias)
        dialled.withLock { $0.append(target) }
        guard routable(target), let attach = routes.withLock({ $0[alias] }) else { throw SocketError.failed("ssh: connect to host \(target)", ETIMEDOUT) }
        return try attach.dial()
    }
}

@MainActor
final class MacNode {
    let installedIP = "100.64.0.1"
    let installedKey = "nodekey:mac"
    let ownIP = "100.64.0.250"
    let ownKey = "nodekey:mac-kore"
    var ip: String { switcher?.state == .sidecar ? ownIP : installedIP }
    var nodeKey: String { switcher?.state == .sidecar ? ownKey : installedKey }
    private let app: TailscaleApp
    let root: URL
    let support: URL
    let defaults = UserDefaults.standard
    let secrets = MemorySecrets()
    let net: SharedTailnet
    let pulse: Pulse
    let clock: VirtualClock
    let ssh: SSHRoutes
    private(set) var sshBoxes: [String: BoxNode] = [:]

    private(set) var switcher: KoreNetSwitch!
    private(set) var upgrades: BoxUpgrades!
    private(set) var upgradeRuns: [String: Int] = [:]
    private(set) var directory: NodeDirectory!
    private(set) var macNet: MacNet!
    private(set) var asks: DeviceAsks!
    private(set) var links: [HostConnection] = []
    private(set) var cards: [DeviceCardInfo] = []
    private(set) var audits: [String] = []
    private var auditWatch: UUID?
    private(set) var traced: [String] = []
    func trace(_ line: String) { traced.append("\(clock.nowMS / 1000)s \(line)") }
    private(set) var starts = 0
    private(set) var windows: [String: HostConnection] = [:]
    private(set) var popupOpen = false
    let wakeCenter = NotificationCenter()
    static let woke = Notification.Name("KNSWoke")
    private var wake: LinkWake?
    private var paths: PathChanges?
    private var interfaces = 0

    let feedsWindows: Bool

    init(root: URL, net: SharedTailnet, pulse: Pulse, clock: VirtualClock, feedsWindows: Bool = false) {
        self.root = root
        self.feedsWindows = feedsWindows
        support = root.appendingPathComponent("Kore", isDirectory: true)
        try? FileManager.default.createDirectory(at: support, withIntermediateDirectories: true)
        self.net = net
        self.pulse = pulse
        self.clock = clock
        let app = TailscaleApp()
        self.app = app
        let ip = "100.64.0.1"
        ssh = SSHRoutes(net: net) { app.present && net.node(ip)?.state == .running }
        net.add(SharedTailnet.Node(name: "macbook", kind: .mac, ip: installedIP, nodeKey: installedKey, bindIP: installedIP))
    }

    func launch() {
        starts += 1
        let tailnet = NodeNet(net, ip: installedIP)
        let shared = net
        let (ip, ownIP, ownKey) = (installedIP, ownIP, ownKey)
        let ssh = ssh
        let app = app
        let env = NetEnvironment(
            installed: {
                guard app.present else { return (.missing(.absent), nil) }
                guard app.answering else { return (.missing(.notRunning), nil) }
                let state = shared.node(ip)?.state ?? .noState
                return (.state(state), tailnet)
            },
            sidecar: { _ in
                app.ownStarted()
                if shared.node(ownIP) == nil {
                    shared.add(SharedTailnet.Node(name: "macbook-1", kind: .mac, ip: ownIP, nodeKey: ownKey, state: .needsLogin, bindIP: ownIP))
                } else {
                    shared.setState(ownIP, app.ownSignedIn ? .running : .needsLogin)
                }
                return (NodeNet(shared, ip: ownIP), { shared.setState(ownIP, .stopped) })
            },
            secrets: secrets, defaults: defaults, support: support,
            upgradeDial: { alias, _, _ in try ssh.dial(alias) }, macName: { "MacBook" },
            watchApp: { app.watch($0) },
            upgradeDialVia: { alias, _, _, host in try ssh.dial(alias, via: host) },
            hostOf: { ssh.host($0) == SSHRoutes.lan ? "192.168.1.20" : ssh.host($0) })
        directory = NodeDirectory(defaults: defaults)
        NodeDirectory.shared = directory
        let rekeyer = NodeRekeyer(migration: NodeMigration(root: support, defaults: defaults), center: NotificationCenter())
        rekeyer.usage = { _, _ in }
        switcher = KoreNetSwitch(defaults: defaults, directory: directory, rekeyer: rekeyer, environment: { env })
        KoreNetSwitch.shared = switcher
        HostConnection.sshNet = switcher
        let pulse = pulse
        switcher.settled = { _ in pulse.beat() }
        switcher.counting = { $0 ? pulse.began() : pulse.ended() }
        BoxList.shared.cacheRoot = support.appendingPathComponent("hosts", isDirectory: true)
        BoxList.shared.reload()
        BoxList.shared.dropOrphans()
        for box in BoxList.shared.boxes { makeLink(box.alias) }
        let upgrades = BoxUpgrades()
        let clock = clock
        upgrades.directory = directory
        upgrades.sleep = clock.sleep
        upgrades.now = { Date(timeIntervalSince1970: 1_800_000_000).addingTimeInterval(Double(clock.nowMS) / 1000) }
        upgrades.shell = BoxUpgradeShell(
            upgrade: { [weak self] alias, _, grant, want in
                await self?.upgradeOnBox(alias, grant: grant, want: want) ?? BoxRan(status: 255, output: "ssh: no route")
            },
            push: { _, _ in BoxSetup.Failure(message: "no push here") })
        switcher.upgrades = upgrades
        Devices.shared.upgrades = upgrades
        Devices.shared.joinRunner = { upgrades.runner(for: $0) }
        self.upgrades = upgrades
        switcher.start()
        asks = DeviceAsks()
        asks.present = { [weak self] info, _ in
            self?.cards.append(info)
            pulse.beat()
        }
        asks.dismiss = { pulse.beat() }
        let base = Date(timeIntervalSince1970: 1_800_000_000)
        MacNetSwitch.install()
        macNet = MacNetSwitch.follow(switcher, feed: feedsWindows ? LinkFeed(source: WindowsSource(), taps: true) : LinkFeed(source: EmptySource(), taps: false), asks: asks) {
            base.addingTimeInterval(Double(clock.nowMS) / 1000)
        }
        if feedsWindows {
            let feed = macNet.feed
            feed.onScheduled = { [weak feed] in
                DispatchQueue.main.async { MainActor.assumeIsolated { if feed?.due == true { feed?.tick() } } }
            }
        }
        let catchUp = HostConnection.devicesCatchUp
        HostConnection.devicesCatchUp = { [weak self] link in
            self?.trace("catchUp \(link.alias.prefix(6)) online=\(link.isOnline) merge=\(link.takesMerge) peer=\(link.boxPeer != nil) route=\(String(describing: link.route)) dial=\(link.dialNumber)")
            catchUp?(link)
        }
        let reach = macNet.reachBox
        macNet.reachBox = { [weak self] key in
            let release = reach(key)
            self?.trace("reach \(key.prefix(6)) held=\(release != nil)")
            guard let release else { return nil }
            return { [weak self] in
                self?.trace("release \(key.prefix(6))")
                release()
            }
        }
        macNet.schedule = { seconds, work in
            let task = Task { @MainActor in
                await clock.wait(.milliseconds(Int64(seconds * 1000)))
                if !Task.isCancelled { work() }
            }
            return { task.cancel() }
        }
        asks.schedule = macNet.schedule
        macNet.background = { work in
            pulse.began()
            DispatchQueue.global(qos: .utility).async {
                work()
                pulse.ended()
            }
        }
        MacNet.shared = macNet
        macNet.changed = { [weak self] what in
            self?.trace("macnet \(what)")
            pulse.beat()
        }
        switcher.schedule = macNet.schedule
        wake = LinkWake(center: wakeCenter, name: Self.woke)
        let paths = PathChanges(wait: .seconds(1))
        paths.sleep = clock.announcedSleep
        paths.observe(.init(satisfied: true, interfaces: ["en0"]))
        self.paths = paths
        HostLog.tap = { [weak self] line in
            DispatchQueue.main.async { MainActor.assumeIsolated { self?.trace("log " + line) } }
        }
        auditWatch = NetAudit.watch { [weak self] line in
            self?.audits.append(line)
            self?.trace("audit " + line)
            pulse.beat()
        }
        Devices.shared.phones = MacNetDevices()
        Devices.shared.macNameOverride = "MacBook"
        Devices.shared.boxes = nil
        Devices.shared.net = nil
        pulse.beat()
    }

    @discardableResult
    func makeLink(_ key: String) -> HostConnection? {
        let alias = directory.sshAlias(forKey: key) ?? key
        guard let box = sshBoxes[alias] else { return nil }
        let grant = box.grant!
        let path = box.paths.socket.path
        let ssh = ssh
        let connection = HostConnection(alias: key, grant: "laptop", cache: HostCache(alias: key, root: support.appendingPathComponent("hosts"))) {
            DaemonTransport(path: path, grant: grant) { ssh.reachable(alias) }
        }
        connection.router = switcher
        connection.sleep = clock.sleep
        let pulse = pulse
        connection.onLink("world") { [weak self, weak connection] up in
            if let connection {
                self?.trace("link \(connection.alias.prefix(6)) \(up ? "up" : "down") phase=\(connection.phase) route=\(String(describing: connection.route)) users=\(connection.inUse) reason=\(connection.lastReason ?? "-")")
            }
            pulse.beat()
        }
        HostConnection.adopt(connection)
        connection.release()
        links.append(connection)
        return connection
    }

    func restart() {
        quit()
        launch()
    }

    func uninstallTailscale() { app.uninstall() }

    func tailscaleAnswers(_ answering: Bool) { app.answering = answering }
    var ownStarts: Int { app.ownStarts }

    func newIdentityKey(losePins: Bool) {
        try? secrets.write(SoftwareIdentity().raw, MacIdentity.identityAccount)
        guard losePins else { return }
        _ = try? DeviceBook(url: support.appendingPathComponent("net/devices.json")).update { $0.removeAll { $0.kind == .box } }
    }

    func signInOwnTailnet() {
        app.ownSignedIn = true
        net.setState(ownIP, .running)
    }

    func wakeUp() { wakeCenter.post(name: Self.woke, object: nil) }

    func networkChanged() {
        interfaces += 1
        if paths != nil { pulse.began() }
        paths?.observe(.init(satisfied: true, interfaces: ["en\(interfaces)"]))
    }

    func quit() {
        wake = nil
        paths = nil
        net.cut(ip)
        for (key, connection) in windows {
            while connection.inUse { connection.release() }
            windows[key] = nil
        }
        for connection in links { while connection.inUse { connection.release() } }
        links = []
        macNet?.retire()
        MacNet.shared = nil
        NetAudit.unwatch(auditWatch)
        if KoreNetSwitch.shared === switcher { KoreNetSwitch.shared = nil }
        if HostConnection.sshNet === switcher { HostConnection.sshNet = nil }
        if HostConnection.net === switcher { HostConnection.net = nil }
        switcher = nil
        macNet = nil
        Devices.shared.phones = nil
        popupOpen = false
        cards = []
    }

    func upgradeOnBox(_ alias: String, grant: String, want: String?) async -> BoxRan {
        guard let box = sshBoxes[alias], ssh.reachable(alias), let host = box.host else {
            return BoxRan(status: 255, output: "ssh: connect to host \(alias) port 22: Operation timed out")
        }
        upgradeRuns[alias, default: 0] += 1
        let paths = box.paths
        let up = net.node(box.ip)?.state == .running
        let onOwn = box.beside && host.net?.userspace == true
        let ownUp = net.node(box.ownIP)?.state == .running
        let tailscale: HostUpgrade.Tailscale = box.own
            ? .kore(up ? .running(node: box.nodeKey, account: "me@example.com") : .signIn("https://login.example/a/\(alias)"))
            : onOwn ? .kore(ownUp ? .running(node: box.ownKey, account: "me@example.com") : .signIn("https://login.example/a/\(alias)"))
            : up ? .running(node: box.nodeKey) : .stopped(.stopped, login: nil)
        let report = HostUpgrade(
            paths: paths, update: { nil }, service: { .running }, installService: { [] }, startDaemon: { true }, linger: { true },
            tailscale: { _ in tailscale }, reload: { MainActor.assumeIsolated { host.reloadNet() } }, listen: { _ in nil }
        ).run(want: want, grant: grant)
        await host.net?.settled()
        pulse.beat()
        return BoxRan(status: report.exit, output: report.text.joined(separator: "\n"))
    }

    func addSSHBox(_ box: BoxNode) {
        sshBoxes[box.alias] = box
        ssh.set(box.alias, box.attach)
        BoxList.shared.add(box.alias)
        makeLink(box.alias)
    }

    func forgot(_ box: BoxNode) { sshBoxes[box.alias] = nil }

    func link(_ box: BoxNode) -> HostConnection? {
        let key = HostConnection.current(box.alias)
        return links.last { $0.alias == key } ?? links.last { $0.alias == box.alias }
    }

    func openWindow(_ box: BoxNode, onScreen: Bool = false) {
        guard let connection = link(box) else { return }
        windows[connection.alias] = connection
        connection.retain()
        if onScreen { connection.onScreen("window", true) }
    }

    func showWindow(_ box: BoxNode, _ shown: Bool) { link(box)?.onScreen("window", shown) }

    func closeWindow(_ box: BoxNode) {
        guard let connection = link(box), connection.inUse else { return }
        windows[connection.alias] = nil
        connection.onScreen("window", false)
        connection.release()
    }

    func openPopup() {
        guard !popupOpen else { return }
        popupOpen = true
        switcher.hold("popup", true)
        switcher.readStatus()
    }

    func closePopup() {
        guard popupOpen else { return }
        popupOpen = false
        switcher.hold("popup", false)
    }

    func answerCard(_ allow: Bool) {
        guard !cards.isEmpty else { return }
        cards.removeFirst()
        asks.answer(allow)
    }

    var identity: MacIdentity { try! MacIdentity.loadOrCreate(secrets: secrets, defaults: defaults) }

    var record: DeviceRecord {
        let id = identity
        return DeviceRecord(
            id: id.device, name: "MacBook", kind: .mac, abilities: [.read, .ask, .run], owner: true, identityKey: id.signer.publicKey, nodeKeys: [nodeKey],
            userId: 7, fqdn: "macbook.tail.ts.net.", added: Date(timeIntervalSince1970: 0))
    }

    var book: [DeviceRecord] {
        guard let switcher, let env = switcher.env else { return [] }
        return (try? switcher.book(env).read().devices) ?? []
    }
    var phones: [DeviceRecord] { book.filter { $0.kind == .phone } }

    var listedBoxes: [DeviceRecord] {
        book.filter { $0.kind == .box && !$0.isPaused && $0.nodeKeys.contains { $0 != Binding.Route.sshNodeKey } }
    }
}

final class TailscaleApp: @unchecked Sendable {
    private let lock = NSLock()
    private var installed = true
    private var signedIn = false
    private var daemon = true
    private var owns = 0
    var ownStarts: Int { lock.withLock { owns } }
    func ownStarted() { lock.withLock { owns += 1 } }
    private var changed: (@Sendable () -> Void)?
    var answering: Bool {
        get { lock.withLock { daemon } }
        set { lock.withLock { daemon = newValue } }
    }

    var present: Bool { lock.withLock { installed } }
    var ownSignedIn: Bool {
        get { lock.withLock { signedIn } }
        set { lock.withLock { signedIn = newValue } }
    }

    func watch(_ changed: @escaping @Sendable () -> Void) -> (@Sendable () -> Void)? {
        lock.withLock {
            guard installed else { return nil }
            self.changed = changed
            return { [weak self] in self?.lock.withLock { self?.changed = nil } }
        }
    }

    func uninstall() {
        let fire = lock.withLock { () -> (@Sendable () -> Void)? in
            installed = false
            defer { changed = nil }
            return changed
        }
        fire?()
    }
}
