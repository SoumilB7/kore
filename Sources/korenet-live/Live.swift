// korenet-live: Kore.app without its UI, against a real box over KoreNet only (scripts/tests/
// korenet-live). The same objects `NetLiveness.start` makes, as the korenet-rig's `Kore` makes
// them, but on the real tailnet: Kore's own tailnet is the suite's own kore-tailnet node
// (`korenet-live`, signed in once in a browser by sign-in.py, its state and state key under
// $KORE_LIVE_HOME), never the owner's Kore's. Its folders and defaults are this executable's own,
// a fresh set each run.
#if os(macOS)
import AppKit
import Foundation
import HostClient
import KoreCore
import KoreNet
import KoreTrust
import LinkProtocol
import Tailnet

@MainActor
final class Live {
    let folder: URL
    /// The suite's node: its state folder and the key it's sealed with (sign-in.py made both).
    let node: URL
    let helper: URL
    let nodeName: String
    let support: URL
    private(set) var net: KoreNetSwitch!
    private(set) var windows: [String: HostConnection] = [:]
    /// This Mac's version (the repo's VERSION) and its Linux kore-host build, for pushes.
    var macVersion: String?
    var hostBuild: URL?
    private var wake: LinkWake?

    init(folder: URL, node: URL, helper: URL, nodeName: String) {
        self.folder = folder
        self.node = node
        self.helper = helper
        self.nodeName = nodeName
        KoreFolders.place(KoreFolders.Places(under: folder.appendingPathComponent("kore", isDirectory: true)))
        support = KoreFolders.support
        try? FileManager.default.createDirectory(at: support, withIntermediateDirectories: true)
    }

    /// Kore launches with KoreNet on: no installed Tailscale, its own tailnet this run's node.
    func launch() {
        let defaults = UserDefaults.standard
        let helper = helper, node = node, nodeName = nodeName
        let env = NetEnvironment(
            installed: { (.missing(.absent), nil) },
            sidecar: { _ in
                // The suite's node, signed in already: its own key, not this run's secrets'.
                let sealed = (try? String(contentsOf: node.appendingPathComponent("own.key"), encoding: .utf8)).flatMap { Data(base64Encoded: $0.trimmingCharacters(in: .whitespacesAndNewlines)) }
                guard let key = sealed, key.count == 32 else { throw TailnetError.sidecar("no korenet-live node: run scripts/tests/korenet-live/sign-in.py") }
                let sidecar = try NetSidecar.start(
                    helper: helper, folder: node.appendingPathComponent("own", isDirectory: true), key: key,
                    arguments: ["-hostname", nodeName], within: 30)
                return (sidecar.tailnet, { sidecar.stop() })
            },
            secrets: FileSecrets(folder: FileSecrets.folder(support: support)), defaults: defaults, support: support,
            upgradeDial: { alias, grant, command in
                // The SSH → KoreNet upgrade's enroll: the guard refuses it (any use is a failure).
                let (mine, theirs) = try Sockets.pair()
                let process = Process()
                process.executableURL = URL(fileURLWithPath: SSHTransport.ssh)
                process.arguments = SSHTransport.arguments(alias: alias, grant: grant, command: command) + ["--proto", "2"]
                let handle = FileHandle(fileDescriptor: theirs, closeOnDealloc: false)
                process.standardInput = handle
                process.standardOutput = handle
                process.standardError = FileHandle.nullDevice
                do {
                    try process.run()
                } catch {
                    Sockets.closeFD(mine)
                    Sockets.closeFD(theirs)
                    throw error
                }
                Sockets.closeFD(theirs)
                return (mine, { if process.isRunning { process.terminate() } })
            },
            macName: { "korenet-live" })
        // This Mac's version and its build for the box, as Update pushes it (Kore.app's bundle says
        // the version; this executable has none).
        if let macVersion {
            BoxList.shared.appVersion = { macVersion }
            BoxUpdates.shared.mine = { macVersion }
        }
        if let hostBuild {
            BoxList.shared.pushBinary = { _ in (hostBuild, false) }
            BoxUpdates.shared.mineBinary = { _ in (hostBuild, false) }
        }
        // A wake probes every link, as Kore.app's NetLiveness has it.
        wake = LinkWake(center: NSWorkspace.shared.notificationCenter, name: NSWorkspace.didWakeNotification)
        let net = KoreNetSwitch(defaults: defaults, directory: .shared, rekeyer: NodeRekeyer(migration: NodeMigration()), environment: { env })
        KoreNetSwitch.shared = net
        BoxUpgrades.shared.openURL = { _ in }
        net.upgrades = BoxUpgrades.shared
        HostConnection.sshNet = net
        BoxList.shared.cacheRoot = support.appendingPathComponent("hosts", isDirectory: true)
        BoxList.shared.reload()
        self.net = net
        net.start()
        net.set(true)
    }

    // MARK: Boxes

    /// The box's window opens: it holds the link, on screen.
    @discardableResult
    func open(_ key: String) -> HostConnection {
        if let held = windows[key] { return held }
        let link = BoxList.shared.link(key)
        link.retain()
        link.onScreen("window", true)
        windows[key] = link
        return link
    }

    func close(_ key: String) {
        guard let link = windows.removeValue(forKey: key) else { return }
        link.onScreen("window", false)
        link.release()
    }

    /// The box's link now, by whichever key it goes by (its alias moves to its id on KoreNet).
    func link(_ alias: String) -> HostConnection? {
        if let held = windows[alias], HostConnection.current(alias) == alias { return held }
        return HostConnection.live(HostConnection.current(alias)) ?? HostConnection.live(alias) ?? windows[alias]
    }

    func entry(_ alias: String) -> NodeDirectory.Entry? {
        NodeDirectory.shared.entry(forKey: alias) ?? NodeDirectory.shared.all.values.first { $0.ssh == alias }
    }

    func onNet(_ alias: String) -> Bool {
        guard let link = link(alias) else { return false }
        return link.isOnline && link.route?.isNet == true
    }

    /// The box's Devices row: its status and the line under its name.
    func row(_ alias: String) -> (status: DeviceRow.Status, line: String)? {
        let picture = self.picture()
        let names = Set([alias, HostConnection.current(alias), entry(alias)?.id.raw].compactMap { $0 })
        guard let row = picture.devices.first(where: { names.contains($0.id) }) else { return nil }
        return (row.status, DevicesWords.detail(row, now: Date()) ?? "")
    }

    func picture() -> DevicesPicture {
        let directory = NodeDirectory.shared
        let list = BoxList.shared
        let boxes = DevicesPicture.boxKeys(listed: list.boxes.map(\.alias), entries: Array(directory.all.values)).map { box in
            facts(box.key, box.listed.flatMap(list.box), directory)
        }
        return DevicesPicture.make(net: net.facts, macName: "korenet-live", boxes: boxes, phones: [], addUntil: nil, refusals: [], signingIn: false, nudge: false, now: Date())
    }

    private func facts(_ key: String, _ box: BoxList.Box?, _ directory: NodeDirectory) -> BoxFacts {
        var facts = BoxFacts(key: key, name: NodeNames.name(key))
        let connection = HostConnection.live(key) ?? box.flatMap { $0.alias == key ? nil : HostConnection.live($0.alias) }
        facts.listed = box?.status
        facts.older = box?.older == true || connection?.hostOlder == true
        facts.online = connection?.isOnline ?? false
        facts.route = connection?.route
        facts.lastHeard = connection?.lastHeard
        if case .refused(let why)? = connection?.phase { facts.refused = why }
        facts.entry = directory.entry(forKey: key)
        facts.paused = NetPauses.shared.contains(key)
        facts.ownStep = BoxOwnFollow.shared.line(key) ?? facts.entry.flatMap { BoxOwnFollow.shared.line($0.id.raw) }
        facts.pending = connection?.pendingDevices ?? facts.entry?.pending ?? []
        facts.upgrade = BoxUpgrades.shared.facts(key)
        facts.update = BoxUpdates.shared.work[connection?.alias ?? key]
        return facts
    }

    func describe(_ alias: String) -> String {
        let link = self.link(alias)
        let route = link?.route.map { $0.isNet ? "net" : "ssh" } ?? "-"
        let row = self.row(alias).map { "\($0.status) · \($0.line)" } ?? "no row"
        let line = BoxList.shared.box(alias).map { "\($0.status)" } ?? "-"
        return "mac=\(net.state) route=\(route) online=\(link?.isOnline == true) phase=\(link.map { "\($0.phase)" } ?? "-") card=\(line) row=\(row)"
    }
}
#endif
