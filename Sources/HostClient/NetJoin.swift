import Foundation
import KoreNet
import KoreTrust
import LinkProtocol
import Observation
import Tailnet

@MainActor
package protocol DevicesNet: AnyObject {
    var facts: NetFacts { get }
    var authURL: String? { get }
    func set(_ on: Bool)
    func hold(_ key: String, _ held: Bool)
    func readStatus()
    func restartHelper()
}

extension KoreNetSwitch: DevicesNet {
    package var facts: NetFacts {
        _ = nodeRevision
        return NetFacts(on: on, state: state, status: status, ownSignIn: state == .installed ? ownSignIn : nil, own: own, helperStops: helperKeepsStopping)
    }
    package var authURL: String? { state == .installed ? ownSignIn : status?.authURL }
}

@MainActor @Observable
package final class BoxNetJoin {
    package enum Mark: Equatable, Sendable {
        case done, working, attention, skipped
    }

    package struct Row: Equatable, Sendable {
        package var title: String
        package var detail: String?
        package var mark: Mark
        package var warns = false

        package init(_ title: String, detail: String? = nil, mark: Mark, warns: Bool = false) {
            self.title = title
            self.detail = detail
            self.mark = mark
            self.warns = warns
        }
    }

    package enum Ending: Equatable, Sendable {
        case working
        case needsSudo
        case signIn
        case authKey
        case signInCancelled
        case relayed
        case done
        case unreachable
        case failed(String)

        package var over: Bool {
            switch self {
            case .done, .relayed, .unreachable, .failed, .signInCancelled: true
            default: false
            }
        }
    }

    package enum Step: String, Equatable, Sendable {
        case checking = "checking"
        case updating = "updating kore-host"
        case joining = "joining the tailnet"
        case allowing = "allowing this Mac"
        case moving = "moving the link"
    }

    package let key: String
    package let name: String
    package var verb = "Upgrading"
    package private(set) var rows: [Row] = []
    package private(set) var ending = Ending.working
    package private(set) var step = Step.checking
    package private(set) var note: String?
    package private(set) var fix: BoxFix?
    private(set) var loginURL: String?
    package private(set) var warning: String?
    package private(set) var sidecar = false
    package var macOS = false
    package var offLine = BoxNetJoin.sudoLine
    private var enrolled = false
    private var onTailnet: Bool?
    private var sshAfterNet = 0

    package static var unreachable: Set<String> = []

    package init(key: String, name: String) {
        self.key = key
        self.name = name
    }

    package static func failed(key: String, name: String, _ why: String, fix: BoxFix? = nil) -> BoxNetJoin {
        let join = BoxNetJoin(key: key, name: name)
        join.failed(why, fix: fix)
        return join
    }

    nonisolated package static let sudoLine = "sudo tailscale up"
    nonisolated package static let installLine = "curl -fsSL https://tailscale.com/install.sh | sh"
    nonisolated static let lingerLine = "sudo loginctl enable-linger $USER"
    nonisolated package static let loginLine = "sudo tailscale login"

    nonisolated package static func openLine(_ name: String) -> String { "Open Tailscale on \(name) and sign in" }
    nonisolated package static func installMacLine(_ name: String) -> String { "Install Tailscale on \(name) and sign in" }
    nonisolated package static func accountLine(_ name: String) -> String { "\(name) is on a different Tailscale account" }

    package enum Outcome: Equatable, Sendable {
        case link
        case signIn(page: String, kore: Bool)
        case tailscaleOff(macOS: Bool, line: String)
        case failed(String, BoxFix?)
    }

    nonisolated package static func outcome(_ report: BoxUpgradeReport, name: String, macAccount: String?) -> Outcome {
        let mac = report.macOS
        if let account = report.account, let mine = macAccount, account.caseInsensitiveCompare(mine) != .orderedSame {
            let fix: BoxFix? = report.kore ? .relogin : (mac ? nil : .copy(loginLine))
            return .failed(accountLine(name), fix)
        }
        switch report.state {
        case "done":
            return .link
        case "needs you":
            let error = report.error ?? ""
            if error == "tailscale absent" {
                return mac ? .failed(installMacLine(name), nil) : .failed("Install Tailscale on \(name)", .copy(report.action ?? installLine))
            }
            if error.hasPrefix("port held") { return .failed("Port \(NetListener.port) on \(name) is held by another program", .tryAgain) }
            if error == "tailscale signed out", report.kore {
                guard let page = report.login else { return .failed("Kore's tailnet on \(name) is starting", .tryAgain) }
                return .signIn(page: page, kore: true)
            }
            if mac, error.hasPrefix("tailscale") || error == "no sudo" { return .tailscaleOff(macOS: true, line: openLine(name)) }
            if error == "tailscale signed out", let page = report.login { return .signIn(page: page, kore: false) }
            if error.hasPrefix("tailscale") || error == "no sudo" { return .tailscaleOff(macOS: false, line: report.action ?? sudoLine) }
            return .failed("\(name) isn't listening on the tailnet" + (report["listen"].map { ": " + $0 } ?? ""), .tryAgain)
        default:
            return .failed("\(name) couldn't join KoreNet" + (report.error.map { ": " + $0 } ?? ""), .tryAgain)
        }
    }

    package func checking() {
        rows = [Row("kore-host on \(name)", detail: "over SSH", mark: .working)]
        ending = .working
        step = .checking
        note = nil
        fix = nil
        loginURL = nil
        enrolled = false
        onTailnet = nil
        sshAfterNet = 0
    }

    package func updating() {
        rows = [Row("Updating kore-host on \(name)…", detail: "over SSH", mark: .working)]
        step = .updating
    }

    package func started(version: String?) {
        rows = [Row("kore-host" + (version.map { " " + $0 } ?? ""), detail: "over SSH", mark: .done), Row("Tailscale on \(name)…", mark: .working)]
        ending = .working
        step = .joining
        note = nil
        fix = nil
    }

    package func failed(_ why: String, fix: BoxFix? = nil) {
        ending = .failed(why)
        note = why
        self.fix = fix
        if let i = rows.firstIndex(where: { $0.mark == .working }) { rows[i].mark = .attention }
    }

    package func warn(_ line: String) { warning = line }

    package func node(on: Bool, nodeKey: String?, sidecar: Bool = false) {
        guard !ending.over else { return }
        if nodeKey == nil, ending == .signIn || ending == .authKey { return }
        self.sidecar = sidecar
        let tailscale = sidecar ? Row("Kore's tailnet on \(name)", detail: "no root", mark: .done) : Row("Tailscale on \(name)", detail: "running", mark: .done)
        guard on, nodeKey != nil else {
            ending = .needsSudo
            if macOS {
                rows = Array(rows.prefix(1)) + [Row("Tailscale on \(name) is off", mark: .attention)]
                note = Self.openLine(name) + "."
                fix = nil
                return
            }
            rows = Array(rows.prefix(1)) + [Row("Tailscale on \(name) is stopped", mark: .attention)]
            note = "Starting it needs sudo. Kore's tailnet can run instead, without root."
            fix = .copy(offLine)
            return
        }
        rows = Array(rows.prefix(1)) + [tailscale, Row("Reaching \(name) on the tailnet…", mark: .working), Row("Allowed by SSH", mark: enrolled ? .done : .skipped)]
        note = nil
        fix = nil
        ending = .working
        step = enrolled ? .moving : .allowing
        settle()
    }

    package func needsSignIn(url: String? = nil, kore: Bool = false) {
        loginURL = url
        fix = url.map { .signIn($0) }
        sidecar = url == nil || kore
        let tailnet = sidecar ? Row("Kore's tailnet on \(name)", detail: "no root", mark: .done) : Row("Tailscale on \(name)", detail: "signed out", mark: .done)
        rows = Array(rows.prefix(1)) + [tailnet, Row("Sign in for \(name)", mark: .attention)]
        note = "The sign-in page opens here, on this Mac."
        ending = .signIn
    }

    package func askAuthKey() { if ending == .signIn { ending = .authKey } }

    package func take(_ outcome: Outcome, report: BoxUpgradeReport) {
        macOS = report.macOS
        if report.kore { sidecar = true }
        switch outcome {
        case .link: break
        case .signIn(let page, let kore): needsSignIn(url: page, kore: kore)
        case .tailscaleOff(_, let line):
            if !macOS { offLine = line }
            node(on: true, nodeKey: nil)
        case .failed(let why, let fix): failed(why, fix: fix)
        }
    }

    package func signInCancelled() {
        rows = Array(rows.prefix(2)) + [Row("Sign-in was cancelled", mark: .attention)]
        note = nil
        ending = .signInCancelled
    }

    package func allowedBySSH() {
        enrolled = true
        if step == .allowing { step = .moving }
        if let i = rows.firstIndex(where: { $0.title == "Allowed by SSH" }) { rows[i].mark = .done }
        settle()
    }

    package func linked(net: Bool, relayed: Bool = false) {
        guard !ending.over, ending == .working else { return }
        if net {
            onTailnet = relayed
            if let i = rows.firstIndex(where: { $0.title.hasPrefix("Reaching ") || $0.title == "On the tailnet" }) {
                rows[i] = Row("On the tailnet", detail: relayed ? "relayed" : "direct", mark: .done, warns: relayed)
            }
            settle()
        } else if rows.contains(where: { $0.title.hasPrefix("Reaching ") }) {
            sshAfterNet += 1
            if sshAfterNet >= 2 { unreachableNow() }
        }
    }

    package func unreachableNow() {
        if let i = rows.firstIndex(where: { $0.title.hasPrefix("Reaching ") }) { rows[i] = Row("Can't reach Tailscale", detail: "stays on SSH", mark: .attention) }
        rows.removeAll { $0.title == "Allowed by SSH" && $0.mark != .done }
        note = "\(name) stays on SSH."
        fix = .tryAgain
        ending = .unreachable
        Self.unreachable.insert(key)
    }

    package var working: String? {
        guard ending == .working else { return nil }
        return "\(verb) \(name)… · \(step.rawValue)"
    }

    package var line: String? {
        switch ending {
        case .working: return nil
        case .done, .relayed: return warning
        case .needsSudo: return macOS ? Self.openLine(name) : "Tailscale is off on \(name)"
        case .signIn, .authKey: return "Sign in for \(name)"
        case .signInCancelled: return "Sign-in for \(name) was cancelled"
        case .unreachable: return "Can't reach Tailscale · stays on SSH"
        case .failed(let why): return why.hasSuffix(".") ? String(why.dropLast()) : why
        }
    }

    package static func macLine(_ state: NetState) -> String {
        switch state {
        case .unavailable: "Kore's tailnet couldn't start."
        case .signedOut: "Tailscale is signed out on this Mac."
        default: "Tailscale is off on this Mac."
        }
    }

    private func settle() {
        guard enrolled, let relayed = onTailnet, ending == .working else { return }
        Self.unreachable.remove(key)
        if relayed {
            note = "UDP is blocked on \(name)'s network, so traffic goes through Tailscale's relays. Chats are fine, and syncs run slower."
            ending = .relayed
        } else {
            note = "SSH still works too."
            ending = .done
        }
    }
}

@MainActor
package protocol BoxNetJoinRunner: AnyObject {
    func start(_ join: BoxNetJoin)
    func cancel(_ join: BoxNetJoin)
    func useKoreTailnet(_ join: BoxNetJoin)
    func signIn(_ join: BoxNetJoin)
    func authKey(_ join: BoxNetJoin, _ key: String)
    func stayOnSSH(_ join: BoxNetJoin)
    func offersKoreTailnet(_ join: BoxNetJoin) -> Bool
}

@MainActor
package final class BoxNetJoinRun: BoxNetJoinRunner {
    private let connection: HostConnection
    private let net: KoreNetSwitch
    private let directory: NodeDirectory
    private let shell: BoxUpgradeShell
    private let auto: Bool
    private let openURL: @MainActor (URL) -> Void
    private let sleep: @Sendable (Duration) async -> Void
    private let want: String?
    package var ended: (@MainActor (BoxNetJoin) -> Void)?
    private var watching = false
    private var holdingBus = false
    private var holdingLink = false
    private var cancelled = false
    private var run = 0
    private var told = 0
    private var opened: Set<String> = []
    package var relogin = false

    static let linkLimit: Duration = .seconds(90)
    static let signInLimit: Duration = .seconds(600)

    package init(
        connection: HostConnection, net: KoreNetSwitch, directory: NodeDirectory = .shared, shell: BoxUpgradeShell = .standard, auto: Bool = false,
        openURL: @escaping @MainActor (URL) -> Void = { _ in }, sleep: @escaping @Sendable (Duration) async -> Void = { try? await Task.sleep(for: $0) },
        want: String? = HostWire.appVersion
    ) {
        self.connection = connection
        self.net = net
        self.directory = directory
        self.shell = shell
        self.auto = auto
        self.openURL = openURL
        self.sleep = sleep
        self.want = want
    }

    private func live(_ mine: Int) -> Bool { !cancelled && mine == run }

    package func start(_ join: BoxNetJoin) {
        cancelled = false
        run += 1
        let mine = run
        join.checking()
        if !holdingBus {
            holdingBus = true
            net.hold("join." + join.key, true)
        }
        Task {
            if !net.on {
                guard !auto else { return failed(join, "KoreNet is off on this Mac.") }
                net.set(true)
            }
            await Observed.until { self.net.state != .choosing }
            guard live(mine) else { return }
            guard net.state.reaches else { return failed(join, BoxNetJoin.macLine(net.state)) }
            guard let report = await upgrade(join, mine), live(mine) else { return }
            join.started(version: report.version)
            if report["linger"] == "off" { join.warn("\(join.name) doesn't start kore-host at boot") }
            let outcome = BoxNetJoin.outcome(report, name: join.name, macAccount: net.status?.login)
            join.take(outcome, report: report)
            switch outcome {
            case .link:
                link(join, mine, limit: Self.linkLimit)
            case .signIn(let page, _):
                if auto { return finish(join) }
                if opened.insert(page).inserted, let url = URL(string: page) { openURL(url) }
                return link(join, mine, limit: Self.signInLimit)
            case .tailscaleOff:
                return auto ? finish(join) : link(join, mine, limit: nil)
            case .failed:
                finish(join)
            }
        }
    }

    private func ask(relogin: Bool) async -> BoxRan {
        if shell.linked { return await BoxUpgradeShell.overLink(connection, relogin: relogin) }
        let (alias, grant, command) = (connection.sshAlias, connection.grant, connection.sshCommand)
        let run = relogin ? (shell.relogin ?? shell.upgrade) : shell.upgrade
        return await run(alias, command, grant, want)
    }

    private func upgrade(_ join: BoxNetJoin, _ mine: Int) async -> BoxUpgradeReport? {
        if connection.isOnline, connection.route?.isNet == true { return await upgradeOverNet(join, mine) }
        var ran = await ask(relogin: relogin)
        guard live(mine) else { return nil }
        if ran.status == BoxUpgradeShell.notLinked {
            failed(join, ran.output, fix: .tryAgain)
            return nil
        }
        if ran.status == AttachExit.sshFailed {
            let why = BoxSetup.sshFailure(join.name, ran.output)
            failed(join, why.message, fix: why.fix ?? .tryAgain)
            return nil
        }
        if let report = BoxUpgradeReport.parse(ran.output), !report.old(want: want) { return report }
        if connection.chats.values.contains(where: \.running) {
            failed(join, "\(join.name) needs an update", fix: .update)
            return nil
        }
        join.updating()
        if let why = await shell.push(connection.sshAlias, connection.grant) {
            HostLog.note(join.key, "korenet upgrade push failed", why.message)
            if live(mine) { failed(join, "\(join.name) needs an update", fix: .update) }
            return nil
        }
        guard live(mine) else { return nil }
        ran = await ask(relogin: false)
        guard live(mine) else { return nil }
        guard let report = BoxUpgradeReport.parse(ran.output), !report.old(want: want) else {
            HostLog.note(join.key, "korenet upgrade", "still old after the push: " + (ran.output.split(whereSeparator: \.isNewline).last.map(String.init) ?? ""))
            failed(join, "\(join.name) needs an update", fix: .update)
            return nil
        }
        return report
    }

    private func upgradeOverNet(_ join: BoxNetJoin, _ mine: Int) async -> BoxUpgradeReport? {
        guard connection.caps.contains(JobWire.cap) else {
            failed(join, "\(join.name) needs an update", fix: .update)
            return nil
        }
        let result = await connection.job(JobWire.Ask(id: "", job: .upgrade, relogin: relogin ? true : nil))
        guard live(mine) else { return nil }
        guard let result else {
            failed(join, "\(join.name) didn't answer over KoreNet", fix: .tryAgain)
            return nil
        }
        guard let report = BoxUpgradeReport.parse(result.output) else {
            failed(join, "\(join.name) didn't say how its tailnet is" + (result.lastLine.isEmpty ? "" : ": " + result.lastLine), fix: .tryAgain)
            return nil
        }
        if report.old(want: want) {
            failed(join, "\(join.name) needs an update", fix: .update)
            return nil
        }
        return report
    }

    private func link(_ join: BoxNetJoin, _ mine: Int, limit: Duration?) {
        if !holdingLink {
            holdingLink = true
            connection.retain()
        }
        if case .refused(.auth) = connection.phase { connection.retry() }
        if case .refused(.oldKey) = connection.phase { connection.retry() }
        watch(join)
        if connection.isOnline, connection.route != .net { connection.relink("korenet on") }
        guard let limit else { return }
        let sleep = sleep
        Task { [weak self, weak join] in
            await sleep(limit)
            guard let self, let join, self.live(mine), !join.ending.over else { return }
            if join.ending == .signIn || join.ending == .authKey {
                self.failed(join, "Sign-in for \(join.name) didn't finish", fix: .tryAgain)
            } else {
                join.unreachableNow()
                self.finish(join)
            }
        }
    }

    private func watch(_ join: BoxNetJoin) {
        guard !watching else { return }
        watching = true
        let key = connection.alias
        net.watchNode(key) { [weak self, weak join] node in
            guard let self, let join, !self.cancelled else { return }
            if node.os == "macos" { join.macOS = true }
            join.node(on: node.on, nodeKey: node.nodeKey, sidecar: node.tailnet == "kore" || join.sidecar)
            if self.directory.entry(forKey: self.connection.alias)?.enrolled == true { join.allowedBySSH() }
        }
        connection.onLink("netjoin") { [weak self, weak join] up in
            guard let self, let join, up, !self.cancelled else { return }
            if self.connection.control != nil, self.connection.control != .full, self.directory.entry(forKey: self.connection.alias)?.enrolled != true {
                return self.failed(join, "\(join.name) gives this Mac less than full control", fix: .setUp)
            }
            if self.directory.entry(forKey: self.connection.alias)?.enrolled == true { join.allowedBySSH() }
            let relayed = self.relayed()
            join.linked(net: self.connection.route == .net, relayed: relayed)
            if join.ending.over { self.finish(join) }
        }
        net.watchEnroll(key) { [weak self, weak join] ok in
            guard let self, let join, !self.cancelled else { return }
            guard ok else { return self.failed(join, "\(join.name) hasn't allowed this Mac", fix: .setUp) }
            join.allowedBySSH()
            if join.ending.over { self.finish(join) }
        }
        if let entry = directory.entry(forKey: connection.alias), let key = entry.nodeKey {
            if entry.macOS { join.macOS = true }
            join.node(on: true, nodeKey: key, sidecar: entry.tailnet == "kore" || join.sidecar)
        }
        if directory.entry(forKey: connection.alias)?.enrolled == true { join.allowedBySSH() }
        if connection.isOnline, connection.route == .net {
            join.linked(net: true, relayed: relayed())
            if join.ending.over { finish(join) }
        }
        followTailnet(join)
    }

    private func followTailnet(_ join: BoxNetJoin) {
        withObservationTracking { _ = net.status } onChange: { [weak self, weak join] in
            Task { @MainActor in
                guard let self, let join, !self.cancelled, self.watching, !join.ending.over else { return }
                if join.ending == .needsSudo, self.peerOnline(named: join.name) { self.connection.relink("tailscale on the box") }
                self.followTailnet(join)
            }
        }
    }

    private func peerOnline(named name: String) -> Bool {
        net.status?.peers.contains { $0.online && $0.hostName.caseInsensitiveCompare(name) == .orderedSame } ?? false
    }

    private func relayed() -> Bool {
        guard let key = directory.entry(forKey: connection.alias)?.nodeKey else { return false }
        return net.status?.peers.first { $0.publicKey == key }?.relayed ?? false
    }

    private func failed(_ join: BoxNetJoin, _ why: String, fix: BoxFix? = nil) {
        join.failed(why, fix: fix)
        finish(join)
    }

    private func finish(_ join: BoxNetJoin) {
        if watching {
            watching = false
            net.watchNode(connection.alias, nil)
            net.watchEnroll(connection.alias, nil)
            connection.onLink("netjoin", nil)
        }
        if holdingBus {
            holdingBus = false
            net.hold("join." + join.key, false)
        }
        if holdingLink {
            holdingLink = false
            releaseLink(joined: join.ending == .done || join.ending == .relayed)
        }
        guard told != run else { return }
        told = run
        ended?(join)
    }

    private func releaseLink(joined: Bool) {
        let connection = connection
        guard joined, connection.route == .net, connection.isOnline, !connection.nodeHeardOnLink else { return connection.release() }
        let key = connection.alias
        let released = Released()
        let letGo = { @MainActor [weak net] in
            guard !released.done else { return }
            released.done = true
            if released.watching { net?.watchNode(key, nil) }
            connection.release()
        }
        if !net.watchesNode(key) {
            released.watching = true
            net.watchNode(key) { _ in letGo() }
        }
        let sleep = sleep
        Task { @MainActor in
            await sleep(.seconds(5))
            letGo()
        }
    }

    @MainActor private final class Released {
        var done = false
        var watching = false
    }

    package func cancel(_ join: BoxNetJoin) {
        cancelled = true
        finish(join)
    }

    package func offersKoreTailnet(_ join: BoxNetJoin) -> Bool { connection.caps.contains("net.sidecar") }
    package func useKoreTailnet(_ join: BoxNetJoin) {}
    package func signIn(_ join: BoxNetJoin) {
        if let page = join.loginURL.flatMap(URL.init(string:)) { openURL(page) }
    }
    package func authKey(_ join: BoxNetJoin, _ key: String) {}
    package func stayOnSSH(_ join: BoxNetJoin) { cancel(join) }
}

package enum Observed {
    @MainActor
    package static func until(_ condition: @escaping @MainActor () -> Bool) async {
        while !(await holdsOrChanged(condition)) {}
    }

    @MainActor
    private static func holdsOrChanged(_ condition: @escaping @MainActor () -> Bool) async -> Bool {
        await withCheckedContinuation { wake in
            let gate = Gate(wake)
            let holds = withObservationTracking { condition() } onChange: { Task { @MainActor in gate.open(false) } }
            if holds { gate.open(true) }
        }
    }

    @MainActor
    private final class Gate {
        private var wake: CheckedContinuation<Bool, Never>?
        init(_ wake: CheckedContinuation<Bool, Never>) { self.wake = wake }
        func open(_ holds: Bool) {
            wake?.resume(returning: holds)
            wake = nil
        }
        deinit { wake?.resume(returning: true) }
    }
}

package struct TailnetBox: Equatable, Sendable {
    package var name: String
    package var address: String
    package var nodeKey: String
    package var login: String
}

extension KoreNetSwitch {
    package nonisolated static func candidates(_ status: TailnetStatus, known: Set<String>) -> [TailnetStatus.Peer] {
        guard let owner = status.selfNode?.owner else { return [] }
        return status.peers.filter {
            $0.online && $0.tags.isEmpty && !$0.shared && $0.userID == owner && $0.os.lowercased() == "linux" && !known.contains($0.publicKey)
                && !$0.tailscaleIPs.isEmpty
        }
    }

    package var knownNodeKeys: Set<String> {
        var keys = Set(directory.all.values.flatMap { [$0.nodeKey, $0.lastNodeKey].compactMap { $0 } })
        if let env, let devices = try? book(env).read().devices { keys.formUnion(devices.filter { $0.kind == .box }.flatMap(\.nodeKeys)) }
        return keys
    }

    package func koreHostPeers(among peers: [TailnetStatus.Peer]? = nil) async -> [TailnetBox] {
        guard let tailnet, let status = status else { return [] }
        let candidates = peers ?? Self.candidates(status, known: knownNodeKeys)
        guard !candidates.isEmpty else { return [] }
        return await Task.detached {
            await withTaskGroup(of: TailnetBox?.self) { group in
                for peer in candidates {
                    group.addTask {
                        guard let address = peer.tailscaleIPs.first, let fd = try? tailnet.dial(address, port: NetListener.port) else { return nil }
                        Sockets.closeFD(fd)
                        let login = (try? tailnet.whois(address))?.user.loginName ?? ""
                        let name = peer.hostName.isEmpty ? address : peer.hostName
                        return TailnetBox(name: name, address: address, nodeKey: peer.publicKey, login: login)
                    }
                }
                var found: [TailnetBox] = []
                for await box in group { if let box { found.append(box) } }
                return found.sorted { $0.name < $1.name }
            }
        }.value
    }
}
