import Foundation
import KoreCore
import KoreNet
import KoreTrust
import LinkProtocol
import Observation
import Synchronization
import Tailnet

package enum NetState: Equatable, Sendable {
    case off
    case choosing
    case installed
    case stopped
    case signedOut
    case sidecar
    case unavailable(String)

    package var reaches: Bool { self == .installed || self == .sidecar }
    var isUnavailable: Bool { if case .unavailable = self { true } else { false } }
}

package struct NetEnvironment: @unchecked Sendable {
    package var installed: @Sendable () -> (TailnetChooser.Installed, (any Tailnet)?)
    package var sidecar: @Sendable (_ key: Data) throws -> (tailnet: any Tailnet, stop: @Sendable () -> Void)
    package var secrets: any NetSecrets
    package var defaults: UserDefaults
    package var support: URL
    package var upgradeDial: @Sendable (_ alias: String, _ grant: String, _ command: String) throws -> (fd: Int32, onClose: @Sendable () -> Void)
    package var upgradeDialVia: @Sendable (_ alias: String, _ grant: String, _ command: String, _ host: String) throws -> (fd: Int32, onClose: @Sendable () -> Void)
    package var hostOf: @Sendable (_ alias: String) -> String?
    package var macName: @Sendable () -> String
    package var watchApp: @Sendable (_ changed: @escaping @Sendable () -> Void) -> (@Sendable () -> Void)?
    package var watchRunning: @Sendable (_ changed: @escaping @Sendable () -> Void) -> (@Sendable () -> Void)?
    package var sidecarExits: SidecarExits

    package init(
        installed: @escaping @Sendable () -> (TailnetChooser.Installed, (any Tailnet)?),
        sidecar: @escaping @Sendable (Data) throws -> (tailnet: any Tailnet, stop: @Sendable () -> Void), secrets: any NetSecrets, defaults: UserDefaults,
        support: URL, upgradeDial: @escaping @Sendable (String, String, String) throws -> (fd: Int32, onClose: @Sendable () -> Void),
        macName: @escaping @Sendable () -> String,
        watchApp: @escaping @Sendable (@escaping @Sendable () -> Void) -> (@Sendable () -> Void)? = { _ in nil },
        watchRunning: @escaping @Sendable (@escaping @Sendable () -> Void) -> (@Sendable () -> Void)? = { _ in nil },
        upgradeDialVia: (@Sendable (String, String, String, String) throws -> (fd: Int32, onClose: @Sendable () -> Void))? = nil,
        hostOf: @escaping @Sendable (String) -> String? = { _ in nil },
        sidecarExits: SidecarExits = SidecarExits()
    ) {
        self.sidecarExits = sidecarExits
        self.upgradeDialVia = upgradeDialVia ?? { alias, grant, command, _ in try upgradeDial(alias, grant, command) }
        self.hostOf = hostOf
        self.installed = installed
        self.sidecar = sidecar
        self.secrets = secrets
        self.defaults = defaults
        self.support = support
        self.upgradeDial = upgradeDial
        self.macName = macName
        self.watchApp = watchApp
        self.watchRunning = watchRunning
    }

    package static let noHelper = "This copy of Kore has no tailnet of its own"

    package static func backupExcluded(support: URL) -> [URL] {
        [FileSecrets.folder(support: support), support.appendingPathComponent("net/tailnet", isDirectory: true)]
    }

    package static func standard(defaults: UserDefaults = .standard) -> NetEnvironment {
        let support = NodeMigration.standardRoot()
        for folder in backupExcluded(support: support) { BackupExclusion.exclude(folder) }
        let exits = SidecarExits()
        return NetEnvironment(
            installed: { installedTailscale(LocalAPIClient()) },
            sidecar: { key in
                guard let helper = NetSidecar.helper() else {
                    throw TailnetError.sidecar(NetEnvironment.noHelper)
                }
                let sidecar = try NetSidecar.start(
                    helper: helper, folder: support.appendingPathComponent("net/tailnet", isDirectory: true), key: key,
                    arguments: ["-hostname", NetSidecar.nodeName(ProcessInfo.processInfo.hostName)] + NetListener.helperArguments(NetListener.macPort),
                    exited: { exits.fire($0) })
                return (sidecar.tailnet, { sidecar.stop() })
            },
            secrets: FileSecrets(folder: FileSecrets.folder(support: support)), defaults: defaults, support: support,
            upgradeDial: { alias, grant, command in try sshDial(alias, grant, command, host: nil) },
            macName: { String(ProcessInfo.processInfo.hostName.split(separator: ".").first ?? "Mac") },
            watchApp: { changed in AppWatch.start(LocalAPIDiscovery().appPath, changed: changed) },
            watchRunning: { changed in AppRunWatch.start(LocalAPIDiscovery().appPath ?? LocalAPIDiscovery.macApp, changed: changed) },
            upgradeDialVia: { alias, grant, command, host in try sshDial(alias, grant, command, host: host) },
            hostOf: { SSHTransport.hostName(alias: $0) }, sidecarExits: exits)
    }

    static func sshDial(_ alias: String, _ grant: String, _ command: String, host: String?) throws -> (fd: Int32, onClose: @Sendable () -> Void) {
                let (mine, theirs) = try Sockets.pair()
                let process = Process()
                process.executableURL = URL(fileURLWithPath: SSHTransport.ssh)
                let args = SSHTransport.arguments(alias: alias, grant: grant, command: command) + ["--proto", "2"]
                process.arguments = host.map { ["-o", "HostName=" + $0] + args } ?? args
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
    }
}

extension NetEnvironment {
    // Installed Tailscale whose LocalAPI is silent counts as stopped, or Kore starts a second node for this Mac.
    package static func installedTailscale(_ api: LocalAPIClient) -> (TailnetChooser.Installed, (any Tailnet)?) {
        TailnetChooser.installed(api)
    }
}

extension TailnetEvent {
    var answers: Bool {
        if case .error = self { return false }
        return true
    }
}

package final class NetIdentityBox: Sendable {
    private let held = Mutex<MacIdentity?>(nil)

    package init() {}

    package var current: MacIdentity? { held.withLock { $0 } }

    package func get(_ env: NetEnvironment) throws -> MacIdentity {
        try held.withLock { held in
            if let held { return held }
            var made = try MacIdentity.loadOrCreate(secrets: env.secrets, defaults: env.defaults)
            if made.handover != nil, let book = try? DeviceBook(url: env.support.appendingPathComponent("net/devices.json")).read() {
                made = made.finished(peers: book.devices.map(\.id), secrets: env.secrets)
            }
            held = made
            return made
        }
    }
}

@MainActor @Observable
package final class KoreNetSwitch: NetRouter {
    package static let onKey = "koreNetOn"
    package static var shared: KoreNetSwitch?

    package private(set) var on: Bool
    package private(set) var state = NetState.off
    package private(set) var status: TailnetStatus? { didSet { SSHTailnetRoute.heard(status) } }

    @ObservationIgnored private let defaults: UserDefaults
    @ObservationIgnored private let environment: () -> NetEnvironment
    @ObservationIgnored package let directory: NodeDirectory
    @ObservationIgnored package let rekeyer: NodeRekeyer
    @ObservationIgnored package private(set) var made = 0
    @ObservationIgnored package private(set) var env: NetEnvironment?
    @ObservationIgnored package private(set) var tailnet: (any Tailnet)? {
        didSet { if global { Self.routeSSH(tailnet) } }
    }
    @ObservationIgnored private var stopSidecar: (@Sendable () -> Void)?
    @ObservationIgnored private var bus: Task<Void, Never>?
    @ObservationIgnored private var holders: Set<String> = []
    @ObservationIgnored package private(set) var identities = NetIdentityBox()
    @ObservationIgnored private var upgrading: Set<String> = []
    @ObservationIgnored package private(set) var generation = 0
    @ObservationIgnored private var reading = false
    @ObservationIgnored private var readAgain = false
    @ObservationIgnored private var unanswered = false
    @ObservationIgnored private var nodeWatchers: [String: @MainActor (NetNodeWire.Node) -> Void] = [:]
    @ObservationIgnored private var enrollWatchers: [String: @MainActor (Bool) -> Void] = [:]
    @ObservationIgnored package var busHeld: Bool { bus != nil }
    @ObservationIgnored package var settled: (@MainActor (String) -> Void)?
    @ObservationIgnored package var directoryChanged: (@MainActor () -> Void)?
    @ObservationIgnored package var boxRenamed: (@MainActor () -> Void)?
    @ObservationIgnored package var counting: @Sendable (Bool) -> Void = { _ in }

    private func offMain(_ work: @escaping @Sendable () async -> Void) {
        let counting = counting
        counting(true)
        Task.detached {
            await work()
            counting(false)
        }
    }

    nonisolated private static func offMain<T: Sendable>(_ counting: @Sendable (Bool) -> Void, _ work: @escaping @Sendable () -> T) async -> T {
        counting(true)
        defer { counting(false) }
        return await Task.detached { work() }.value
    }
    package private(set) var nodeRevision = 0
    @ObservationIgnored package var issuedChanged: (@MainActor () -> Void)?
    @ObservationIgnored package var phonesLook: (@MainActor () -> Void)?
    @ObservationIgnored package var upgrades: BoxUpgrades?

    @ObservationIgnored private let connections: @MainActor () -> [HostConnection]
    @ObservationIgnored private let global: Bool

    package init(
        defaults: UserDefaults, directory: NodeDirectory, rekeyer: NodeRekeyer, global: Bool = true,
        connections: @escaping @MainActor () -> [HostConnection] = { HostConnection.held }, environment: @escaping () -> NetEnvironment
    ) {
        self.global = global
        self.connections = connections
        self.defaults = defaults
        self.directory = directory
        self.rekeyer = rekeyer
        self.environment = environment
        on = defaults.bool(forKey: Self.onKey)
    }

    package func start() { if on { begin() } }

    package func set(_ on: Bool) {
        guard on != self.on else { return }
        self.on = on
        defaults.set(on, forKey: Self.onKey)
        on ? begin() : end()
    }

    private func begin() {
        guard env == nil else { return }
        let env = environment()
        made += 1
        self.env = env
        identities = NetIdentityBox()
        generation += 1
        state = .choosing
        busRetry = 0
        holders = Set(connections().filter(\.inUse).map(\.alias))
        if global {
            HostConnection.net = self
            HostConnection.windowOpened = { [weak self] _ in self?.helperNow() }
        }
        env.sidecarExits.listen { [weak self] how in
            Task { @MainActor in self?.helperExited(how) }
        }
        choose(env, generation, grace: 0)
    }

    nonisolated package static let launchGrace: [TimeInterval] = [1, 2, 3, 4, 5]
    @ObservationIgnored private var graceCancel: (() -> Void)?

    private func choose(_ env: NetEnvironment, _ mine: Int, keep: Sidecar? = nil, grace: Int? = nil) {
        offMain {
            let (installed, local) = env.installed()
            if let grace, grace < Self.launchGrace.count, keep == nil, installed == .missing(.notRunning) {
                await MainActor.run { [self] in
                    guard self.generation == mine, self.env != nil else { return }
                    if grace == 0 { HostLog.note("korenet", "tailscale not answering yet", "waiting before Kore's own starts") }
                    self.graceCancel = self.schedule(Self.launchGrace[grace]) { [weak self] in
                        guard let self, self.generation == mine, self.env != nil else { return }
                        self.graceCancel = nil
                        self.choose(env, mine, grace: grace + 1)
                    }
                }
                return
            }
            var choice = TailnetChooser.chooseBeside(installed)
            var sidecar: Sidecar?
            var problem: String?
            var resealed = false
            var standby: Sidecar?
            if let keep {
                if choice.startsSidecar { sidecar = keep } else if choice == .installed { standby = keep } else { keep.stop() }
            }
            if choice.startsSidecar, sidecar == nil {
                do {
                    let started = try Self.startSidecar(env)
                    sidecar = started.sidecar
                    resealed = started.resealed
                } catch {
                    problem = "\(error)"
                }
            }
            if choice == .beside, sidecar == nil {
                HostLog.note("korenet", "own tailnet beside tailscale unavailable", problem ?? "")
                choice = TailnetChooser.fallback(installed)
            }
            let (made, failure, signInAgain, chosen, waiting) = (sidecar, problem, resealed, choice, standby)
            await MainActor.run {
                guard self.generation == mine, self.env != nil else {
                    made?.stop()
                    waiting?.stop()
                    return
                }
                if signInAgain { self.tailnetSignInAgain = true }
                if let waiting {
                    if self.ownReady {
                        self.offMain { waiting.stop() }
                    } else {
                        HostLog.note("korenet", "own tailnet", "kept running beside tailscale until signed in")
                        self.standby = waiting
                        self.watchStandby(waiting.tailnet, mine)
                    }
                }
                self.chose(chosen, local: local, sidecar: made, problem: failure, startFailed: failure != nil)
            }
        }
    }

    private static func routeSSH(_ tailnet: (any Tailnet)?) {
        SSHTailnetRoute.set(tailnet.map { SSHTailnetRoute.Current(tailnet: $0) })
    }

    package nonisolated static func startSidecar(_ env: NetEnvironment) throws -> (sidecar: (tailnet: any Tailnet, stop: @Sendable () -> Void), resealed: Bool) {
        let state = env.support.appendingPathComponent("net/tailnet/state/state.sealed")
        let files = FileManager.default
        var resealed = false
        let key = try MacIdentity.tailnetKey(secrets: env.secrets) {
            resealed = files.fileExists(atPath: state.path)
            try? files.removeItem(at: state)
        }
        do {
            return (try env.sidecar(key), resealed)
        } catch let error as TailnetError where error.wrongKey {
            HostLog.note("korenet", "tailnet state", "sealed under another key: dropped, started again")
            try? files.removeItem(at: state)
            return (try env.sidecar(key), true)
        }
    }

    static let signInAgainKey = "koreNetTailnetSignInAgain"
    package static let signInAgainLine = "Kore's tailnet needs signing in again after the key change"

    var tailnetSignInAgain: Bool {
        get {
            access(keyPath: \.tailnetSignInAgain)
            return defaults.bool(forKey: Self.signInAgainKey)
        }
        set {
            guard newValue != defaults.bool(forKey: Self.signInAgainKey) else { return }
            withMutation(keyPath: \.tailnetSignInAgain) { defaults.set(newValue, forKey: Self.signInAgainKey) }
        }
    }

    var tailnetNote: String? {
        guard tailnetSignInAgain, state == .sidecar, status?.backendState != .running else { return nil }
        return Self.signInAgainLine
    }

    var signInAgainNote: String? {
        guard tailnetSignInAgain, state == .sidecar || state == .installed else { return nil }
        return Self.signInAgainLine
    }

    private func signedInAgain() {
        noteOwn()
        guard state == .sidecar, status?.signedIn == true else { return }
        if tailnetSignInAgain { tailnetSignInAgain = false }
        if !ownReady { ownReady = true }
    }

    nonisolated package static let ownKey = "koreNetOwnTailnet"
    nonisolated static let ownExpiryKey = "koreNetOwnTailnetExpiry"

    package var ownHeard: NetNodeWire.Own? {
        get {
            access(keyPath: \.ownHeard)
            return defaults.data(forKey: Self.ownKey).flatMap { try? JSONDecoder().decode(NetNodeWire.Own.self, from: $0) }
        }
        set {
            guard newValue != ownHeard else { return }
            withMutation(keyPath: \.ownHeard) { defaults.set(newValue.flatMap { try? JSONEncoder().encode($0) }, forKey: Self.ownKey) }
        }
    }

    package var own: NetNodeWire.Own? {
        guard env != nil else { return nil }
        switch state {
        case .sidecar:
            return ownHeard
        case .installed:
            if ownReady { return ownHeard ?? .signedIn(nil) }
            let why: NetNodeWire.Own.Why = tailnetSignInAgain ? .unreadable : (ownHeard?.why ?? .never)
            return .signedOut(why, page: ownSignIn)
        default:
            return ownHeard
        }
    }

    @ObservationIgnored private var ownExpiry: DispatchWorkItem?

    private func noteOwn() {
        guard state == .sidecar, let status else { return }
        let page = status.authURL.flatMap { $0.hasPrefix("https://") ? $0 : nil }
        guard var next = NetNodeWire.Own.heard(
            running: status.backendState == .running, needsLogin: status.backendState == .needsLogin, login: status.login, page: page,
            keyExpiry: status.selfNode?.keyExpiry, before: ownHeard, now: Date()) else { return }
        if !next.signedIn, tailnetSignInAgain { next.why = .unreadable }
        ownSaid(next, expiry: next.signedIn ? status.selfNode?.keyExpiry : nil)
    }

    private func ownSaid(_ next: NetNodeWire.Own, expiry: Date? = nil) {
        if next != ownHeard {
            HostLog.note("korenet", "own tailnet", next.line)
            ownHeard = next
        }
        if !next.signedIn, next.why != .never, ownReady { ownReady = false }
        if next.signedIn, let expiry { defaults.set(expiry.timeIntervalSince1970, forKey: Self.ownExpiryKey) }
        if !next.signedIn { defaults.removeObject(forKey: Self.ownExpiryKey) }
        armOwnExpiry()
    }

    private func armOwnExpiry() {
        ownExpiry?.cancel()
        ownExpiry = nil
        let at = defaults.double(forKey: Self.ownExpiryKey)
        guard at > 0, ownHeard?.signedIn == true else { return }
        let wait = at - Date().timeIntervalSince1970
        guard wait > 0 else { return ownSaid(.signedOut(.expired)) }
        let item = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated {
                guard let self, self.ownHeard?.signedIn == true else { return }
                self.ownSaid(.signedOut(.expired))
                if self.state == .installed, let env = self.env { self.prepareOwn(env) }
            }
        }
        ownExpiry = item
        DispatchQueue.main.asyncAfter(deadline: .now() + min(wait, 400 * 86400), execute: item)
    }

    private func chose(_ choice: TailnetChooser.Choice, local: (any Tailnet)?, sidecar: Sidecar?, problem: String?, startFailed: Bool = false) {
        self.chosen = choice
        besideRetry = 0
        watchApp(choice == .sidecar ? nil : env)
        watchRunning(env)
        watchBeside(local, beside: choice == .beside)
        switch choice {
        case .installed:
            tailnet = local
            state = .installed
        case .stopped:
            tailnet = local
            state = .stopped
        case .signedOut:
            tailnet = local
            state = .signedOut
        case .sidecar, .beside:
            if let sidecar {
                tailnet = sidecar.tailnet
                stopSidecar = sidecar.stop
                state = .sidecar
            } else {
                state = .unavailable(problem ?? "no tailnet")
            }
        }
        if case .unavailable(let why) = state {
            HostLog.note("korenet", "chose unavailable", why)
        } else {
            HostLog.note("korenet", "chose", "\(state)")
        }
        if exitedWhileChoosing {
            exitedWhileChoosing = false
            if state == .sidecar {
                settled?("chose")
                return helperExited("ended as it started")
            }
        }
        if relaunching || startFailed { relaunched(startFailed: startFailed) }
        readStatus()
        if !holders.isEmpty { holdBus() }
        if state.reaches {
            let moved = relinkOnChoice
            relinkOnChoice = false
            for connection in connections() {
                if moved, connection.route == .net { connection.relink("this Mac moved tailnet nodes") } else { connection.peerOnline() }
            }
        }
        if state.reaches { upgrades?.switchedOn() }
        armOwnExpiry()
        if state == .installed, let env { prepareOwn(env) }
        settled?("chose")
    }

    @ObservationIgnored private var appWatch: (@Sendable () -> Void)?
    @ObservationIgnored package private(set) var rechosen = 0
    @ObservationIgnored private var relinkOnChoice = false
    @ObservationIgnored package var willMove: (@MainActor () -> Void)?

    private func watchApp(_ env: NetEnvironment?) {
        appWatch?()
        appWatch = nil
        guard let env else { return }
        let mine = generation
        appWatch = env.watchApp { [weak self] in
            Task { @MainActor in
                guard let self, self.generation == mine else { return }
                self.rechoose("tailscale app moved")
            }
        }
    }

    @ObservationIgnored private var chosen: TailnetChooser.Choice?

    nonisolated package static let ownReadyKey = "koreNetOwnTailnetReady"
    package var ownReady: Bool {
        get { defaults.bool(forKey: Self.ownReadyKey) }
        set { defaults.set(newValue, forKey: Self.ownReadyKey) }
    }
    package private(set) var ownSignIn: String?
    package static let signInHold = "signin"
    package typealias Sidecar = (tailnet: any Tailnet, stop: @Sendable () -> Void)
    @ObservationIgnored private var standby: Sidecar?
    @ObservationIgnored private var standbyWatch: Task<Void, Never>?
    @ObservationIgnored private var preparing = false

    private func prepareOwn(_ env: NetEnvironment) {
        guard state == .installed, !ownReady, standby == nil, !preparing else { return }
        preparing = true
        let mine = generation
        offMain {
            let started = try? Self.startSidecar(env)
            await MainActor.run {
                self.preparing = false
                guard let started else { return }
                if started.resealed { self.tailnetSignInAgain = true }
                guard self.generation == mine, self.state == .installed, self.standby == nil else {
                    self.offMain { started.sidecar.stop() }
                    return
                }
                self.standby = started.sidecar
                self.watchStandby(started.sidecar.tailnet, mine)
            }
        }
    }

    private func watchStandby(_ tailnet: any Tailnet, _ mine: Int) {
        let events = tailnet.events()
        let counting = counting
        standbyWatch = Task { [weak self] in
            let first = await Self.offMain(counting) { try? tailnet.status() }
            guard let self, !Task.isCancelled, self.generation == mine else { return }
            if self.standbyHeard(first) { return }
            for await event in events {
                guard !Task.isCancelled, self.generation == mine else { return }
                switch event {
                case .status(let status): if self.standbyHeard(status) { return }
                case .state:
                    let read = await Self.offMain(counting) { try? tailnet.status() }
                    if self.standbyHeard(read) { return }
                case .loginFinished:
                    for wait in [Duration.zero] + TailnetEvent.signInRereads {
                        if wait > .zero { try? await Task.sleep(for: wait) }
                        guard !Task.isCancelled, self.generation == mine else { return }
                        let read = await Self.offMain(counting) { try? tailnet.status() }
                        if self.standbyHeard(read) { return }
                        if let read, read.loggedIn {
                            self.ownSignedIn(read)
                            return
                        }
                    }
                default: break
                }
            }
        }
    }

    private func standbyHeard(_ status: TailnetStatus?) -> Bool {
        guard let status else { return false }
        if status.signedIn {
            ownSignedIn(status)
            return true
        }
        if let page = status.authURL, !page.isEmpty, page != ownSignIn { ownSignIn = page }
        return false
    }

    private func ownSignedIn(_ status: TailnetStatus? = nil) {
        ownSaid(.signedIn(status?.login ?? ownHeard?.login), expiry: status?.selfNode?.keyExpiry)
        ownReady = true
        tailnetSignInAgain = false
        HostLog.note("korenet", "own tailnet", "signed in · stopped while Tailscale runs")
        if let stop = stopStandby() { offMain { stop() } }
        settled?("own signed in")
    }

    private func stopStandby() -> (@Sendable () -> Void)? { takeStandby()?.stop }

    private func takeStandby() -> Sidecar? {
        standbyWatch?.cancel()
        standbyWatch = nil
        ownSignIn = nil
        defer { standby = nil }
        return standby
    }

    @ObservationIgnored private var runWatch: (@Sendable () -> Void)?
    @ObservationIgnored private var besideBus: Task<Void, Never>?
    @ObservationIgnored private var besideRetry = 0
    @ObservationIgnored private var besideRetryCancel: (() -> Void)?
    static let besideRetrySteps: [TimeInterval] = [2, 5, 15, 60]

    private func watchRunning(_ env: NetEnvironment?) {
        runWatch?()
        runWatch = nil
        guard let env else { return }
        let mine = generation
        runWatch = env.watchRunning { [weak self] in
            Task { @MainActor in
                guard let self, self.generation == mine else { return }
                self.besideRetry = 0
                self.rechoose("tailscale app launched or quit")
            }
        }
    }

    private func watchBeside(_ local: (any Tailnet)?, beside: Bool) {
        besideBus?.cancel()
        besideBus = nil
        besideRetryCancel?()
        besideRetryCancel = nil
        guard beside else { return }
        let mine = generation
        guard let local else { return lookAgainBeside(mine) }
        let events = local.events()
        besideBus = Task { [weak self] in
            for await event in events {
                guard let self, !Task.isCancelled, self.generation == mine else { return }
                if case .state(let backend) = event, TailnetChooser.chooseBeside(.state(backend)) == .installed {
                    self.rechoose("tailscale up again")
                    return
                }
            }
            guard let self, !Task.isCancelled, self.generation == mine else { return }
            self.besideBus = nil
            self.lookAgainBeside(mine)
        }
    }

    private func lookAgainBeside(_ mine: Int) {
        guard chosen == .beside || chosen == .stopped || chosen == .signedOut, besideRetry < Self.besideRetrySteps.count else { return }
        let seconds = Self.besideRetrySteps[besideRetry]
        besideRetry += 1
        besideRetryCancel = schedule(seconds) { [weak self] in
            guard let self, self.generation == mine else { return }
            self.besideRetryCancel = nil
            self.rechoose("tailscale looked at again")
        }
    }

    package func rechoose(_ why: String) {
        guard on, let env, state != .choosing else { return }
        let mine = generation
        offMain {
            let (installed, local) = env.installed()
            let next = TailnetChooser.chooseBeside(installed)
            await MainActor.run {
                guard self.generation == mine, self.env != nil else { return }
                guard !self.keeps(next) else {
                    if next.startsSidecar, self.chosen?.startsSidecar == true { self.chosen = next }
                    self.watchApp(next == .sidecar ? nil : env)
                    self.watchRunning(env)
                    self.watchBeside(local, beside: next == .beside)
                    self.settled?("choice kept")
                    return
                }
                HostLog.note("korenet", "choose again", why)
                self.willMove?()
                self.relinkOnChoice = true
                self.rechosen += 1
                self.generation += 1
                self.bus?.cancel()
                self.bus = nil
                self.cancelBusRetry()
                self.busRetry = 0
                let sidecarNet = self.state == .sidecar ? self.tailnet : nil
                self.tailnet = nil
                self.status = nil
                var keep = self.takeStandby()
                if let stop = self.stopSidecar {
                    self.stopSidecar = nil
                    if keep == nil, !self.ownReady, let own = sidecarNet {
                        keep = (own, stop)
                    } else {
                        self.offMain { stop() }
                    }
                }
                self.state = .choosing
                self.choose(env, self.generation, keep: keep)
            }
        }
    }

    private func keeps(_ next: TailnetChooser.Choice) -> Bool {
        guard let chosen else { return false }
        if next == chosen { return true }
        if next.startsSidecar, chosen.startsSidecar, state == .sidecar { return true }
        return next == .beside && (chosen == .stopped || chosen == .signedOut)
    }

    private func end() {
        graceCancel?()
        graceCancel = nil
        env?.sidecarExits.listen(nil)
        helperRestart?()
        helperRestart = nil
        helperSteadyCancel?()
        helperSteadyCancel = nil
        helperEnds = 0
        relaunching = false
        exitedWhileChoosing = false
        if helperKeepsStopping { helperKeepsStopping = false }
        unanswered = false
        let standby = stopStandby()
        if let standby { offMain { standby() } }
        watchApp(nil)
        watchRunning(nil)
        watchBeside(nil, beside: false)
        chosen = nil
        generation += 1
        if global, HostConnection.net === self {
            HostConnection.net = nil
            HostConnection.windowOpened = nil
        }
        bus?.cancel()
        bus = nil
        cancelBusRetry()
        holders.remove(Self.startHold)
        tailnet = nil
        status = nil
        env = nil
        upgrading = []
        if let stop = stopSidecar {
            stopSidecar = nil
            offMain { stop() }
        }
        state = .off
    }

    nonisolated package static let helperRestartWaits: [TimeInterval] = [1, 2, 5, 10, 30]
    nonisolated package static let helperSteady: TimeInterval = 60
    nonisolated package static let helperStopsShown = 3
    package static let helperStopsLine = "KoreNet's helper keeps stopping"
    package private(set) var helperKeepsStopping = false
    @ObservationIgnored private var helperEnds = 0
    @ObservationIgnored private var helperRestart: (() -> Void)?
    @ObservationIgnored private var helperSteadyCancel: (() -> Void)?
    @ObservationIgnored private var relaunching = false
    @ObservationIgnored private var exitedWhileChoosing = false
    @ObservationIgnored private(set) var helperRestarts = 0

    private func helperExited(_ how: String) {
        HostLog.note("korenet", "own tailnet helper ended", how)
        guard on, env != nil else { return }
        if state == .choosing { return exitedWhileChoosing = true }
        guard state == .sidecar, stopSidecar != nil else { return }
        helperSteadyCancel?()
        helperSteadyCancel = nil
        helperEnds += 1
        if helperEnds >= Self.helperStopsShown, !helperKeepsStopping { helperKeepsStopping = true }
        leaveHelper()
        restartHelper(after: Self.helperRestartWaits[min(helperEnds - 1, Self.helperRestartWaits.count - 1)])
    }

    private func leaveHelper() {
        generation += 1
        bus?.cancel()
        bus = nil
        cancelBusRetry()
        busRetry = 0
        tailnet = nil
        status = nil
        if let stop = stopSidecar {
            stopSidecar = nil
            offMain { stop() }
        }
        relinkOnChoice = true
        state = .choosing
        settled?("helper ended")
    }

    private func restartHelper(after wait: TimeInterval) {
        helperRestart?()
        let mine = generation
        HostLog.note("korenet", "own tailnet helper", "starting again in \(Int(wait))s")
        helperRestart = schedule(wait) { [weak self] in
            guard let self, self.generation == mine, self.on, let env = self.env else { return }
            self.helperRestart = nil
            self.helperRestarts += 1
            self.relaunching = true
            self.state = .choosing
            self.choose(env, mine)
        }
    }

    private func relaunched(startFailed: Bool = false) {
        relaunching = false
        if state == .sidecar {
            let mine = generation
            helperSteadyCancel = schedule(Self.helperSteady) { [weak self] in
                guard let self, self.generation == mine, self.state == .sidecar else { return }
                self.helperSteadyCancel = nil
                self.helperEnds = 0
                if self.helperKeepsStopping { self.helperKeepsStopping = false }
            }
        } else if startFailed || state.isUnavailable {
            helperEnds += 1
            if helperEnds >= Self.helperStopsShown, !helperKeepsStopping { helperKeepsStopping = true }
            restartHelper(after: Self.helperRestartWaits[min(helperEnds - 1, Self.helperRestartWaits.count - 1)])
        }
    }

    package func helperNow() {
        guard on, env != nil, helperRestart != nil else { return }
        HostLog.note("korenet", "own tailnet helper", "starting now · a window opened")
        restartHelper(after: 0)
    }

    package func restartHelper() {
        helperSteadyCancel?()
        helperSteadyCancel = nil
        helperEnds = 0
        if helperKeepsStopping { helperKeepsStopping = false }
        guard on, env != nil else { return }
        HostLog.note("korenet", "own tailnet helper", "restart pressed")
        if state == .sidecar, stopSidecar != nil {
            leaveHelper()
        } else if helperRestart == nil {
            guard case .unavailable = state else { return }
        }
        restartHelper(after: 0)
    }

    package func using(_ connection: HostConnection, _ inUse: Bool) {
        hold(connection.alias, inUse)
        if inUse { upgrades?.retryFailed(connection.alias) }
    }

    package func hold(_ key: String, _ held: Bool) {
        if held, key == Self.signInHold, state == .installed, let env { prepareOwn(env) }
        if held, holders.isEmpty { busRetry = 0 }
        if held { holders.insert(key) } else { holders.remove(key) }
        if holders.isEmpty {
            bus?.cancel()
            bus = nil
            cancelBusRetry()
        } else {
            holdBus()
        }
    }

    static let startHold = "korenet.start"

    private func holdWhileStarting(_ backend: BackendState) {
        let starting = backend == .noState || backend == .starting
        if starting, state.reaches, !holders.contains(Self.startHold) {
            hold(Self.startHold, true)
        } else if !starting, holders.contains(Self.startHold) {
            hold(Self.startHold, false)
        }
    }

    static let busRetrySteps: [TimeInterval] = [1, 5, 30, 120]
    @ObservationIgnored private var busRetry = 0
    @ObservationIgnored private var busRetryCancel: (() -> Void)?
    @ObservationIgnored package var schedule: @MainActor (TimeInterval, @escaping @MainActor () -> Void) -> () -> Void = { seconds, work in
        let item = DispatchWorkItem { MainActor.assumeIsolated { work() } }
        DispatchQueue.main.asyncAfter(deadline: .now() + seconds, execute: item)
        return { item.cancel() }
    }
    @ObservationIgnored private(set) var busesHeld = 0

    private func holdBus(again: Bool = false) {
        guard bus == nil, let tailnet else { return }
        cancelBusRetry()
        busesHeld += 1
        let events = tailnet.events()
        let mine = generation
        bus = Task { [weak self] in
            var first = true
            for await event in events {
                guard let self, !Task.isCancelled else { return }
                self.heard(event)
                if first, again { self.phonesLook?() }
                first = false
            }
            guard !Task.isCancelled, let self else { return }
            self.bus = nil
            self.busEnded(mine)
        }
    }

    private func busEnded(_ mine: Int) {
        guard mine == generation, !holders.isEmpty, tailnet != nil else { return }
        let seconds = Self.busRetrySteps[min(busRetry, Self.busRetrySteps.count - 1)]
        busRetry += 1
        HostLog.note("korenet", "bus ended", "retry-\(Int(seconds))s")
        busRetryCancel = schedule(seconds) { [weak self] in
            guard let self, self.generation == mine, !self.holders.isEmpty else { return }
            self.busRetryCancel = nil
            self.holdBus(again: true)
        }
    }

    private func cancelBusRetry() {
        busRetryCancel?()
        busRetryCancel = nil
    }

    package func readStatus() {
        guard let tailnet else { return }
        guard !reading else {
            readAgain = true
            return
        }
        reading = true
        let mine = generation
        offMain {
            let read = try? tailnet.status()
            await MainActor.run {
                self.reading = false
                defer {
                    if self.readAgain {
                        self.readAgain = false
                        self.readStatus()
                    }
                }
                guard self.generation == mine, self.env != nil else { return }
                guard let read else { return self.tailnetUnanswered() }
                self.tailnetAnswered()
                if read != self.status {
                    self.status = read
                    self.dialable()
                }
                self.learnPending()
                self.signedInAgain()
                self.follow(read.backendState)
                if read.backendState == .running { self.wakeLinks() }
                self.holdWhileStarting(read.backendState)
            }
        }
    }

    func tailnetUnanswered() {
        guard !unanswered, env != nil else { return }
        unanswered = true
        HostLog.note("korenet", "tailnet not answering", "box links stay on SSH")
    }

    private func tailnetAnswered() {
        guard unanswered else { return }
        unanswered = false
        HostLog.note("korenet", "tailnet answers again", nil)
        dialable()
    }

    private func heard(_ said: TailnetEvent) {
        if said.answers { tailnetAnswered() }
        let event = named(said)
        let before = status?.backendState
        var wasOnline: Bool?
        if case .peer(_, let key?, _) = event { wasOnline = peerOnline(key) }
        note(event)
        signedInAgain()
        switch event {
        case .state(.running): wakeLinks()
        case .status(let read) where read.backendState == .running: wakeLinks()
        default: break
        }
        switch event {
        case .state(let backend): holdWhileStarting(backend)
        case .status(let read): holdWhileStarting(read.backendState)
        default: break
        }
        switch event {
        case .peer(_, let key?, let online?) where online:
            for connection in connections() {
                guard let entry = directory.entry(forKey: connection.alias), isNode(key, of: entry) else { continue }
                if connection.route == .net, let on = linkNode[connection.alias], on != key, !peerOnline(on) {
                    connection.relink("\(entry.ssh ?? entry.name) is on another node")
                } else {
                    connection.peerOnline(cameOnline: wasOnline != true)
                }
            }
        case .peer(_, let key?, let online?) where !online:
            for connection in connections() where connection.route == .net && linkNode[connection.alias] == key {
                if let entry = directory.entry(forKey: connection.alias), entry.knownKeys.contains(where: { $0 != key && peerOnline($0) }) {
                    connection.relink("\(entry.ssh ?? entry.name) moved to another node")
                } else {
                    connection.probe("node offline")
                }
            }
        case .loginFinished, .peersChanged:
            readStatus()
        case .peer(_, nil, false?):
            for connection in connections() where connection.route == .net { connection.probe("a node left the tailnet") }
            readStatus()
        case .status where !held(parked: true).isEmpty:
            guard let status, let env else { break }
            let book = book(env)
            for connection in held(parked: true) {
                guard let entry = directory.entry(forKey: connection.alias), entry.enrolled,
                      !BoxNodes.candidates(keys: boxKeys(entry, book: book), names: boxNames(entry), status: status, others: otherKeys(entry, book: book)).isEmpty
                else { continue }
                connection.peerOnline()
            }
        case .state(let backend) where state == .sidecar:
            if backend != .running || before != .running { readStatus() }
        case .state(let backend):
            follow(backend)
        default:
            break
        }
    }

    private func named(_ event: TailnetEvent) -> TailnetEvent {
        guard case .peer(let id, nil, let online?) = event else { return event }
        guard let key = status?.peers.first(where: { $0.nodeID == id })?.publicKey else {
            if online { readStatus() }
            return event
        }
        if !online { readStatus() }
        return .peer(nodeID: id, key: key, online: online)
    }

    private func wakeLinks() {
        guard state.reaches else { return }
        for connection in connections() where !(connection.isOnline && connection.route == .net) { connection.peerOnline() }
    }

    private func follow(_ backend: BackendState) {
        guard state == .installed || state == .stopped || state == .signedOut else { return }
        if state == .installed, TailnetChooser.chooseBeside(.state(backend)) == .beside { return rechoose("tailscale went down") }
        let next: NetState = switch TailnetChooser.choose(.state(backend)) {
        case .installed: .installed
        case .stopped: .stopped
        case .signedOut, .sidecar, .beside: .signedOut
        }
        guard next != state else { return }
        state = next
        chosen = switch next {
        case .installed: .installed
        case .signedOut: .signedOut
        default: .stopped
        }
        if next.reaches { for connection in connections() { connection.peerOnline() } }
    }

    private func note(_ event: TailnetEvent) {
        switch event {
        case .status(let next):
            if next != status {
                status = next
                learnPending()
                dialable()
            }
        case .peer(_, let key?, let online?):
            guard var next = status, let i = next.peers.firstIndex(where: { $0.publicKey == key }), next.peers[i].online != online else { return }
            next.peers[i].online = online
            if !online { next.peers[i].lastSeen = Date() }
            status = next
        case .state(let backend):
            guard var next = status, next.backendState != backend else { return }
            next.backendState = backend
            status = next
        default:
            break
        }
    }

    private func dialable() {
        guard state.reaches else { return }
        for connection in connections() { connection.netDialable() }
    }

    package func book(_ env: NetEnvironment) -> DeviceBook { DeviceBook(url: env.support.appendingPathComponent("net/devices.json")) }

    package var book: DeviceBook {
        if let env { return book(env) }
        return DeviceBook(url: NodeMigration.standardRoot().appendingPathComponent("net/devices.json"))
    }

    package func boxChanged(_ key: String, name: String? = nil, paused: Bool? = nil, removed: Bool = false) {
        guard let entry = directory.entry(forKey: key) else { return }
        var changed = false, renamed = false
        _ = try? book.update { devices in
            guard let i = devices.firstIndex(where: { $0.id == entry.device && $0.kind == .box }) else { return }
            let before = devices[i]
            if removed {
                devices.remove(at: i)
            } else {
                if let name, !name.isEmpty { devices[i].name = String(name.prefix(64)) }
                if let paused { devices[i].paused = paused ? true : nil }
            }
            changed = removed || devices[i] != before
            renamed = !removed && devices[i].name != before.name
        }
        if changed { directoryChanged?() }
        if renamed { boxRenamed?() }
    }

    func forgetBox(_ keys: Set<String>) {
        for key in keys {
            upgrading.remove(key)
            nodeWatchers[key] = nil
            enrollWatchers[key] = nil
        }
    }

    func boxForgotten(issued: Bool) {
        directoryChanged?()
        if issued { issuedChanged?() }
    }

    private func learnKeys(_ entry: NodeDirectory.Entry, book: DeviceBook, readIfMissing: Bool = false) {
        let listed = { (key: String) in self.status?.peers.contains { $0.publicKey == key } == true }
        if entry.knownKeys.allSatisfy(listed) {
            toLearn[entry.device] = nil
        } else if readIfMissing {
            toLearn[entry.device] = 0
            readStatus()
        } else if let tries = toLearn[entry.device] {
            toLearn[entry.device] = tries >= 10 ? nil : tries + 1
        }
        guard let status, let me = status.selfNode?.userID else { return }
        let held = Set(((try? book.record(entry.device)) ?? nil)?.nodeKeys ?? [])
        let keys = entry.knownKeys.filter { key in
            !held.contains(key) && status.peers.contains { $0.publicKey == key && $0.userID == me && $0.tags.isEmpty && !$0.shared }
        }
        guard !keys.isEmpty else { return }
        var changed = false
        _ = try? book.update { devices in
            guard let i = devices.firstIndex(where: { $0.id == entry.device && $0.kind == .box }), !devices[i].sshOnly, devices[i].userId == me else { return }
            let taken = Set(devices.filter { $0.id != entry.device }.flatMap(\.nodeKeys))
            var next = devices[i].nodeKeys
            for key in keys.reversed() where !taken.contains(key) && !next.contains(key) {
                next.append(key)
                if next.count > DeviceRecord.maxNodeKeys {
                    if let old = next.firstIndex(where: { !keys.contains($0) }) { next.remove(at: old) } else { next.removeFirst() }
                }
            }
            guard next != devices[i].nodeKeys else { return }
            devices[i].nodeKeys = next
            changed = true
        }
        if changed {
            HostLog.note(entry.ssh ?? entry.id.raw, "korenet", "knows its nodes")
            directoryChanged?()
        }
    }

    @ObservationIgnored private var toLearn: [UUID: Int] = [:]

    private func learnPending() {
        guard !toLearn.isEmpty, let env else { return }
        let book = book(env)
        for id in Array(toLearn.keys) {
            guard let entry = directory.all[id.uuidString.lowercased()] else {
                toLearn[id] = nil
                continue
            }
            learnKeys(entry, book: book)
        }
    }

    package func boxKeys(_ entry: NodeDirectory.Entry, book: DeviceBook) -> [String] {
        var keys = entry.knownKeys
        for key in ((try? book.record(entry.device))??.nodeKeys ?? []).reversed() where key != Binding.Route.sshNodeKey && !keys.contains(key) { keys.append(key) }
        return keys
    }

    package func boxNames(_ entry: NodeDirectory.Entry) -> [String] {
        var names = [entry.name]
        if let ssh = entry.ssh, !names.contains(ssh) { names.append(ssh) }
        return names
    }

    private func otherKeys(_ entry: NodeDirectory.Entry, book: DeviceBook) -> Set<String> {
        var keys = Set(((try? book.read().devices) ?? []).filter { $0.id != entry.device }.flatMap(\.nodeKeys))
        for other in directory.all.values where other.device != entry.device { keys.formUnion(other.knownKeys) }
        return keys
    }

    @ObservationIgnored package private(set) var dialling: [String: String] = [:]
    @ObservationIgnored package private(set) var linkNode: [String: String] = [:]

    private func isNode(_ key: String, of entry: NodeDirectory.Entry) -> Bool {
        if entry.isPeer(key) { return true }
        guard let status, let env else { return false }
        let book = book(env)
        return BoxNodes.candidates(keys: boxKeys(entry, book: book), names: boxNames(entry), status: status, others: otherKeys(entry, book: book))
            .contains { $0.key == key }
    }

    private func held(parked: Bool) -> [HostConnection] { connections().filter { $0.inUse && $0.parked == parked && !$0.isOnline } }

    private func peerOnline(_ key: String) -> Bool { status?.peers.first { $0.publicKey == key }?.online ?? false }

    func notePath(_ connection: HostConnection, why: String) {
        guard let tailnet, let key = linkNode[connection.alias] ?? directory.entry(forKey: connection.alias)?.nodeKey else { return }
        let alias = connection.alias
        offMain {
            let peer = (try? tailnet.status())?.peers.first { $0.publicKey == key }
            let said = peer.map { $0.relayed ? "relayed (DERP), not direct" : "direct" } ?? "its node isn't in the status"
            await MainActor.run { HostLog.note(alias, why, said) }
        }
    }

    package func otherNodeOnline(_ connection: HostConnection) -> Bool {
        guard let entry = directory.entry(forKey: connection.alias) else { return false }
        let on = linkNode[connection.alias]
        return entry.knownKeys.contains { $0 != on && peerOnline($0) }
    }

    package func canDial(_ connection: HostConnection) -> Bool {
        guard state.reaches, tailnet != nil, !unanswered, let env, let entry = directory.entry(forKey: connection.alias), entry.enrolled else { return false }
        let book = book(env)
        let keys = boxKeys(entry, book: book)
        guard let status else { return !keys.isEmpty }
        guard status.backendState == .running else { return false }
        return !BoxNodes.candidates(keys: keys, names: boxNames(entry), status: status, others: otherKeys(entry, book: book), offline: true).isEmpty
    }

    package func transport(for connection: HostConnection) -> (any HostTransport)? {
        guard state.reaches, let tailnet, let env, let entry = directory.entry(forKey: connection.alias), entry.enrolled else { return nil }
        let book = book(env)
        let keys = boxKeys(entry, book: book)
        let names = boxNames(entry)
        let others = otherKeys(entry, book: book)
        if let status, BoxNodes.candidates(keys: keys, names: names, status: status, others: others, offline: true).isEmpty { return nil }
        guard !keys.isEmpty || status != nil else { return nil }
        if pinGone(entry, book: book, connection: connection) { return nil }
        let identities = identities
        let server = entry.device
        let alias = connection.alias
        let everyNode = connection.everyNode
        let clisHash = connection.clisHash
        let commandLists = connection.listsForHello()
        let beside = connection.dialsBeside
        let at = connection.boxAt
        let reached = Mutex<String?>(nil)
        return NetTransport(
            route: .tailnet,
            open: { [weak self] in
                let status: TailnetStatus
                do {
                    status = try tailnet.status()
                } catch {
                    Task { @MainActor in self?.tailnetUnanswered() }
                    throw error
                }
                Task { @MainActor in self?.tailnetAnswered() }
                guard status.backendState == .running, let me = status.selfNode else { throw TailnetError.notRunning(status.backendState) }
                let candidates = everyNode
                    ? BoxNodes.every(keys: keys, names: names, status: status, others: others)
                    : BoxNodes.candidates(keys: keys, names: names, status: status, others: others, offline: true)
                guard !candidates.isEmpty else { throw TailnetError.sidecar("the box is offline") }
                var dialled: (fd: Int32, who: TailnetWhoIs, node: BoxNodes.Candidate)?
                if everyNode {
                    let (made, node) = try BoxNodes.race(candidates, close: { Sockets.closeFD($0.fd) }) { node in
                        let who = try tailnet.whois(node.address)
                        return Opening(fd: try tailnet.dial(node.address, port: NetListener.port), who: who)
                    }
                    dialled = (made.fd, made.who, node)
                } else {
                    var lastError: (any Error)?
                    for node in candidates {
                        do {
                            let who = try tailnet.whois(node.address)
                            let fd = try tailnet.dial(node.address, port: NetListener.port)
                            dialled = (fd, who, node)
                            break
                        } catch {
                            lastError = error
                        }
                    }
                    if dialled == nil { throw lastError ?? TailnetError.sidecar("the box is offline") }
                }
                guard let dialled else { throw TailnetError.sidecar("the box is offline") }
                let name = dialled.node.name
                HostLog.note(alias, "korenet dial", "\(name) \(dialled.node.address)")
                Task { @MainActor in self?.dialling[alias] = name }
                if !dialled.node.known { HostLog.note(alias, "korenet", "trying \(name), a node named after it") }
                let who = dialled.who
                reached.withLock { $0 = who.node.key }
                let identity: MacIdentity
                do {
                    identity = try identities.get(env)
                } catch {
                    Sockets.closeFD(dialled.fd)
                    throw error
                }
                let fd = dialled.fd
                var setup = NetSession.Client(
                    local: NetLocal(device: identity.device, kind: .mac, nodeKey: me.publicKey, signer: identity.signer), route: .tailnet,
                    peer: NetPeerFacts(nodeKey: who.node.key, userId: who.userId, tags: who.node.tags), book: book, server: server, service: "link")
                setup.ownUser = me.owner
                setup.clisHash = clisHash
                setup.commandLists = commandLists
                setup.linkCaps = [LinkZip.cap] + (beside ? [LinkStandby.hint] : [])
                (setup.linkEpoch, setup.linkRev) = (at?.epoch, at?.rev)
                return NetTransport.Opened(fd: fd, setup: setup)
            },
            established: { [weak self, weak connection] _, append in
                Task { @MainActor in
                    guard let self, let connection else { return }
                    if case .appended? = append { self.directoryChanged?() }
                    if let key = reached.withLock({ $0 }) {
                        self.directory.know(key, device: entry.device)
                        self.linkNode[connection.alias] = key
                        SSHTailnetRoute.linked(connection.sshAlias, node: key)
                    }
                    await self.welcomed(connection, id: entry.id)
                }
            })
    }

    package func pipeDial(for connection: HostConnection) -> (@Sendable () throws -> NetTransport.Opened)? {
        guard state.reaches, let tailnet, let env, connection.route == .net, let key = linkNode[connection.alias],
              let entry = directory.entry(forKey: connection.alias), entry.enrolled
        else { return nil }
        let book = book(env)
        let identities = identities
        let server = entry.device
        return {
            let status = try tailnet.status()
            guard status.backendState == .running, let me = status.selfNode else { throw TailnetError.notRunning(status.backendState) }
            guard let address = status.peers.first(where: { $0.publicKey == key })?.tailscaleIPs.first else {
                throw TailnetError.sidecar("the box's node is gone from the tailnet")
            }
            let who = try tailnet.whois(address)
            guard who.node.key == key else { throw TailnetError.sidecar("another node answers at the box's address") }
            let identity = try identities.get(env)
            let fd = try tailnet.dial(address, port: NetListener.port)
            var setup = NetSession.Client(
                local: NetLocal(device: identity.device, kind: .mac, nodeKey: me.publicKey, signer: identity.signer), route: .tailnet,
                peer: NetPeerFacts(nodeKey: who.node.key, userId: who.userId, tags: who.node.tags), book: book, server: server, service: "pipe")
            setup.ownUser = me.owner
            return NetTransport.Opened(fd: fd, setup: setup)
        }
    }

    private struct Opening: Sendable {
        var fd: Int32
        var who: TailnetWhoIs
    }

    @ObservationIgnored private var sshEnvironment: NetEnvironment?

    package func sshTransport(for connection: HostConnection) -> (any HostTransport)? {
        guard let entry = directory.entry(forKey: connection.alias), entry.enrolled else { return nil }
        let env: NetEnvironment
        if let on = self.env {
            env = on
        } else if let made = sshEnvironment {
            env = made
        } else {
            env = environment()
            sshEnvironment = env
        }
        let book = book(env)
        if pinGone(entry, book: book, connection: connection) { return nil }
        let identities = identities
        let (alias, grant, command, server) = (connection.sshAlias, connection.grant, connection.sshCommand, entry.device)
        let routes = state == .installed
        let tailnet = routes ? self.tailnet : nil
        let noRoute = on && !routes
        let (keys, names, others) = (boxKeys(entry, book: book), boxNames(entry), otherKeys(entry, book: book))
        let key = connection.alias
        let at = connection.boxAt
        return NetTransport(route: .ssh) { [weak self] in
            let identity = try identities.get(env)
            if noRoute, let host = env.hostOf(alias), BoxNodes.overTailnet(host) {
                Task { @MainActor in self?.sshNoRoute.insert(key) }
                throw TailnetError.sidecar(Self.sshNeedsTailscale)
            }
            Task { @MainActor in self?.sshNoRoute.remove(key) }
            let via = tailnet.flatMap { Self.sshHost(alias: alias, env: env, tailnet: $0, keys: keys, names: names, others: others) }
            Task { @MainActor in self?.sshVia[key] = via }
            let (fd, onClose) = try via.map { try env.upgradeDialVia(alias, grant, command, $0) } ?? env.upgradeDial(alias, grant, command)
            var setup = NetSession.Client(
                local: NetLocal(device: identity.device, kind: .mac, nodeKey: Binding.Route.sshNodeKey, signer: identity.signer), route: .ssh, peer: .ssh,
                book: book, server: server, service: "link")
            setup.enroll = NetControl.Enroll(name: env.macName(), kind: .mac, identityKey: identity.signer.publicKey, enclaveKey: MacIdentity.isEnclave(identity.signer))
            setup.linkCaps = [LinkZip.cap]
            (setup.linkEpoch, setup.linkRev) = (at?.epoch, at?.rev)
            return NetTransport.Opened(fd: fd, setup: setup, onClose: onClose)
        }
    }

    nonisolated static func sshHost(
        alias: String, env: NetEnvironment, tailnet: any Tailnet, keys: [String], names: [String], others: Set<String>
    ) -> String? {
        guard let host = env.hostOf(alias), BoxNodes.overTailnet(host), let status = try? tailnet.status(), status.backendState == .running else { return nil }
        let known = BoxNodes.candidates(keys: keys, names: names, status: status, others: others)
        return SSHTailnetRoute.route(host: host, jump: false, keyAlias: true, status: status, known: known).target
    }

    nonisolated static let sshNeedsTailscale = "SSH goes over Tailscale, which isn't running on this Mac"
    @ObservationIgnored package private(set) var sshNoRoute: Set<String> = []

    @ObservationIgnored private(set) var sshVia: [String: String?] = [:]

    private func pinGone(_ entry: NodeDirectory.Entry, book: DeviceBook, connection: HostConnection) -> Bool {
        do {
            guard try book.record(entry.device) == nil else { return false }
        } catch {
            return false
        }
        directory.update { $0[entry.id.raw]?.enrolled = false }
        HostLog.note(connection.alias, "korenet", "box record missing · re-enrolling")
        directoryChanged?()
        upgrades?.repin(connection.alias)
        settled?("repin")
        return true
    }

    private func welcomed(_ connection: HostConnection, id: NodeID) async {
        guard !NodeDirectory.isNodeKey(connection.alias) else { return }
        let outcome = await rekey(connection, to: id)
        settled?("rekey \(outcome)")
    }

    package func ready(_ connection: HostConnection) {
        if let handover = identities.current?.handover, let device = directory.entry(forKey: connection.alias)?.device,
           handover.trying(device), handover.waits(device)
        {
            handover.taken(by: device)
        }
        guard connection.route == .net, !handingOver.contains(ObjectIdentifier(connection)) else { return }
        handingOver.insert(ObjectIdentifier(connection))
        Task { @MainActor [weak self] in
            await self?.handOver(connection)
            self?.handingOver.remove(ObjectIdentifier(connection))
        }
    }

    private func handOver(_ connection: HostConnection) async {
        guard let env, connection.route == .net, let device = directory.entry(forKey: connection.alias)?.device,
              let handover = (try? identities.get(env))?.handover, handover.waits(device)
        else { return connection.noteKey(nil) }
        guard connection.caps.contains(RekeyWire.cap) else {
            settled?("handover old")
            return connection.noteKey(Self.oldHostKeyLine)
        }
        guard let ask = try? handover.ask(at: Date()) else { return }
        guard let result = await connection.rekey(ask, taken: { handover.taken(by: device) }) else { return }
        if result.ok {
            connection.noteKey(nil)
            HostLog.note(connection.alias, "korenet", "took this Mac's enclave key")
        } else {
            connection.noteKey(result.message ?? "refused this Mac's new key")
            HostLog.note(connection.alias, "korenet", "refused this Mac's new key: \(result.message ?? "")")
        }
        settled?("handover \(result.ok ? "ok" : "refused")")
    }

    package static func takenOverLine(_ box: String, mac: UUID?) -> String {
        let remove = mac.map { "kore-host devices remove '\(DeviceRecord.code($0))'" } ?? "kore-host devices remove <this Mac>"
        return "\(box) now trusts another key for this Mac. If this wasn't you, on \(box) run \(remove)"
    }

    package static let oldHostKeyLine = "update kore-host to finish moving this Mac's key"
    @ObservationIgnored private var handingOver: Set<ObjectIdentifier> = []

    private func rekey(_ connection: HostConnection, to id: NodeID) async -> NodeMigration.Outcome {
        let old = connection.alias
        if let key = linkNode[old] { linkNode[id.raw] = key }
        let outcome = await rekeyer.rekey(connection, to: id, directory: directory)
        if connection.alias != old { linkNode[old] = nil }
        return outcome
    }

    package func forgotten(_ connection: HostConnection) -> Bool {
        guard let entry = directory.entry(forKey: connection.alias), entry.enrolled else { return false }
        directory.update { $0[entry.id.raw]?.enrolled = false }
        HostLog.note(connection.alias, "korenet", "the box forgot this Mac")
        directoryChanged?()
        upgrades?.reached(connection.alias, fresh: true)
        return true
    }

    package func oldKeyOnNet(_ connection: HostConnection) -> String? {
        guard let entry = directory.entry(forKey: connection.alias) else { return nil }
        if let env, let handover = identities.current?.handover ?? (try? identities.get(env))?.handover, handover.waits(entry.device) {
            guard handover.trying(entry.device) else {
                handover.tryNew(entry.device)
                HostLog.note(connection.alias, "korenet", "refused this Mac's file key · trying its enclave key")
                return nil
            }
            return Self.takenOverLine(NodeNames.name(connection.alias), mac: defaults.string(forKey: MacIdentity.deviceKey).flatMap(UUID.init(uuidString:)))
        }
        guard entry.ssh == nil else { return nil }
        let device = defaults.string(forKey: MacIdentity.deviceKey).flatMap(UUID.init(uuidString:))
        return Self.oldKeyLine(NodeNames.name(connection.alias), mac: device)
    }

    package static func oldKeyLine(_ box: String, mac: UUID?) -> String {
        let remove = mac.map { "kore-host devices remove '\(DeviceRecord.code($0))'" } ?? "kore-host devices remove <this Mac>"
        return "\(box) has this Mac's old key · on \(box) run \(remove), then kore-host join, and Allow it here"
    }

    func watchNode(_ key: String, _ watcher: (@MainActor (NetNodeWire.Node) -> Void)?) { nodeWatchers[key] = watcher }
    func watchesNode(_ key: String) -> Bool { nodeWatchers[key] != nil }
    func watchEnroll(_ key: String, _ watcher: (@MainActor (Bool) -> Void)?) { enrollWatchers[key] = watcher }

    package func said(_ node: NetNodeWire.Node, on connection: HostConnection) {
        guard let env else { return }
        defer { nodeWatchers[connection.alias]?(node) }
        let heard = NodeDirectory.heard(
            node, before: directory.entry(forKey: connection.alias), own: directory.all[node.device.uuidString.lowercased()], ssh: connection.sshAlias)
        let entry = heard.entry
        let ownBefore = directory.entry(forKey: connection.alias)?.own
        defer {
            if entry.own != ownBefore { nodeRevision += 1 }
            BoxOwnFollow.shared.heard([connection.alias, entry.id.raw], own: entry.own)
        }
        if heard.refused {
            if directory.all[entry.id.raw] != entry { directory.upsert(entry) }
            HostLog.note(connection.alias, "korenet refused", "the box's identity key changed")
            return
        }
        directory.update { entries in
            if let old = heard.replaced { entries[old.id.raw] = nil }
            entries[entry.id.raw] = entry
        }
        if let old = heard.replaced {
            HostLog.audit("replaced", ["alias": connection.sshAlias, "old": old.id.raw, "device": entry.id.raw])
            _ = try? book(env).update { $0.removeAll { $0.id == old.device } }
            directoryChanged?()
            if connection.alias == old.id.raw { Task { _ = await rekey(connection, to: entry.id) } }
        }
        learnKeys(entry, book: book(env), readIfMissing: true)
        let viaSSH = connection.route.map { !$0.isNet } ?? false
        defer { if viaSSH { upgrades?.reached(connection.alias, fresh: false) } }
        if entry.enrolled {
            if entry.listening { connection.preferNet() }
            return
        }
        guard connection.boxMinor >= 12, connection.control == .full, case .ssh(let alias, let grant)? = connection.route,
              upgrading.insert(connection.alias).inserted
        else { return }
        let book = book(env)
        let identities = identities
        let command = connection.sshCommand
        let key = connection.alias
        offMain {
            let outcome = await Self.enroll(env: env, identities: identities, book: book, node: node, alias: alias, grant: grant, command: command)
            await MainActor.run {
                self.upgraded(key, connection: connection, device: node.device, outcome: outcome)
            }
        }
    }

    package enum Enrolled: Equatable, Sendable {
        case enrolled
        case already
        case failed(String)
    }

    private func upgraded(_ key: String, connection: HostConnection, device: UUID, outcome: Enrolled) {
        guard upgrading.remove(key) != nil, directory.all[device.uuidString.lowercased()] != nil else {
            if let env, connection.forgotten { _ = try? book(env).update { $0.removeAll { $0.id == device && $0.kind == .box } } }
            settled?("enroll forgotten")
            return
        }
        HostLog.note(key, "korenet enroll", "\(outcome)")
        if outcome == .enrolled || outcome == .already {
            directory.update { $0[device.uuidString.lowercased()]?.enrolled = true }
            directoryChanged?()
            connection.keyTaken()
            if outcome == .enrolled { connection.ownRouteCameUp() }
            let moving = directory.all[device.uuidString.lowercased()]?.nodeKey != nil && connection.preferNet()
            if !moving, outcome == .enrolled { connection.relink("enrolled") }
        }
        settled?("enroll \(outcome)")
        enrollWatchers[key]?(outcome == .enrolled || outcome == .already)
    }

    package nonisolated static func enroll(
        env: NetEnvironment, identities: NetIdentityBox, book: DeviceBook, node: NetNodeWire.Node, alias: String, grant: String, command: String
    ) async -> Enrolled {
        let identity: MacIdentity
        do {
            identity = try identities.get(env)
            try book.update { devices in
                if let i = devices.firstIndex(where: { $0.id == node.device }) {
                    guard devices[i].identityKey == node.identityKey else { throw TrustError.refused("identity key differs") }
                    return
                }
                devices.append(
                    DeviceRecord(
                        id: node.device, name: node.name, kind: .box, abilities: [.read, .ask, .run], identityKey: node.identityKey,
                        nodeKeys: [Binding.Route.sshNodeKey], userId: nil, fqdn: "", added: Date()))
            }
        } catch {
            return .failed("\(error)")
        }
        if node.enrolled == identity.device { return .already }
        let first = await enrollOnce(env: env, identity: identity, book: book, node: node, alias: alias, grant: grant, command: command)
        guard case .failed(let why) = first, Self.mayEnrollAgain(why) else { return first }
        return await enrollOnce(env: env, identity: identity, book: book, node: node, alias: alias, grant: grant, command: command)
    }

    package nonisolated static func mayEnrollAgain(_ why: String) -> Bool {
        why == "closed" || why == "bye " + NetControl.Reason.timeout
    }

    private nonisolated static func enrollOnce(
        env: NetEnvironment, identity: MacIdentity, book: DeviceBook, node: NetNodeWire.Node, alias: String, grant: String, command: String
    ) async -> Enrolled {
        let transport = NetTransport(route: .ssh) {
            let (fd, onClose) = try env.upgradeDial(alias, grant, command)
            var setup = NetSession.Client(
                local: NetLocal(device: identity.device, kind: .mac, nodeKey: Binding.Route.sshNodeKey, signer: identity.signer), route: .ssh,
                peer: .ssh, book: book, server: node.device, service: "link")
            setup.enroll = NetControl.Enroll(name: env.macName(), kind: .mac, identityKey: identity.signer.publicKey, enclaveKey: MacIdentity.isEnclave(identity.signer))
            return NetTransport.Opened(fd: fd, setup: setup, onClose: onClose)
        }
        try? transport.start()
        for await event in transport.events {
            switch event {
            case .frame:
                transport.close()
                return .enrolled
            case .closed(let why):
                return .failed(why ?? "closed")
            }
        }
        return .failed("closed")
    }
}

@MainActor
package final class NodeRekeyer {
    package var migration: NodeMigration
    package var center: NotificationCenter
    package var usage: @Sendable (String, String) async -> Void = { old, new in await KoreUsage.shared.rekeyBox(from: old, to: new) }
    private var running: Set<String> = []

    package init(migration: NodeMigration, center: NotificationCenter = .default) {
        self.migration = migration
        self.center = center
    }

    package func rekey(_ connection: HostConnection, to id: NodeID, directory: NodeDirectory) async -> NodeMigration.Outcome {
        let old = connection.alias
        let new = id.raw
        guard old != new, running.insert(old).inserted else { return .nothing }
        defer { running.remove(old) }
        center.post(name: .koreNodeWillRekey, object: nil, userInfo: ["old": old, "new": new])
        connection.holdCache()
        await usage(old, new)
        let migration = Unchecked(migration)
        let outcome = await Task.detached { (try? migration.value.rekey(from: old, to: id)) ?? .waiting }.value
        guard outcome != .waiting else {
            connection.releaseCache()
            center.post(name: .koreNodeRekeyed, object: nil, userInfo: ["old": old, "new": old])
            return .waiting
        }
        directory.update { $0[new]?.rekeyed = true }
        connection.rekey(to: new)
        await usage(old, new)
        center.post(name: .koreNodeRekeyed, object: nil, userInfo: ["old": old, "new": new])
        return outcome
    }
}

struct Unchecked<T>: @unchecked Sendable {
    let value: T
    init(_ value: T) { self.value = value }
}
