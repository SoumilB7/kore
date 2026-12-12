import Foundation
import KoreCore
import KoreTrust
import Tailnet
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#elseif canImport(Musl)
import Musl
#endif

package struct HostUpgrade {
    package enum Tailscale: Equatable, Sendable {
        case running(node: String?, account: String? = nil)
        case stopped(BackendState, login: String?)
        case notRunning
        case absent
        case denied
        case kore(BoxTailnet.Kore)
    }

    package enum Service: Equatable, Sendable {
        case running, stopped, missing
    }

    package var paths: HostPaths
    package var home = HostPaths.home().path
    package var version = HostVersion.string
    package var link = HostVersion.link
    package var update: () throws -> String?
    package var service: () -> Service
    package var installService: () throws -> [String]
    package var startDaemon: () -> Bool
    package var linger: () -> Bool?
    package var tailscale: (_ relogin: Bool) -> Tailscale
    package var os = BoxOS.here
    package var reload: () -> Void
    package var listen: (_ since: Date?) -> String?
    var portHolder: () -> UInt32?
    package var now: () -> Date = Date.init

    package init(
        paths: HostPaths, update: @escaping () throws -> String?, service: @escaping () -> Service, installService: @escaping () throws -> [String],
        startDaemon: @escaping () -> Bool, linger: @escaping () -> Bool?, tailscale: @escaping (Bool) -> Tailscale, reload: @escaping () -> Void,
        listen: @escaping (Date?) -> String?, portHolder: @escaping () -> UInt32? = { nil }
    ) {
        self.paths = paths
        self.update = update
        self.service = service
        self.installService = installService
        self.startDaemon = startDaemon
        self.linger = linger
        self.tailscale = tailscale
        self.reload = reload
        self.listen = listen
        self.portHolder = portHolder
    }

    package struct Report: Equatable, Sendable {
        package var lines: [(key: String, value: String)] = []
        package var exit: Int32 = 0
        package var updated = false

        package mutating func add(_ key: String, _ value: String) { lines.append((key, value)) }
        package func value(_ key: String) -> String? { lines.last { $0.key == key }?.value }
        package var text: [String] { lines.map { "\($0.key): \($0.value)" } }

        package static func == (a: Report, b: Report) -> Bool { a.text == b.text && a.exit == b.exit && a.updated == b.updated }
    }

    package enum Exit {
        package static let done: Int32 = 0
        package static let failed: Int32 = 1
        package static let person: Int32 = 2
    }

    package static let sudoLine = "sudo tailscale up"
    package static let installLine = "curl -fsSL https://tailscale.com/install.sh | sh"
    package static let daemonLine = "sudo systemctl enable --now tailscaled"
    package static let loginLine = "sudo tailscale login"

    package static func person(_ seen: Tailscale, os: BoxOS) -> (error: String, action: String?)? {
        let linux = os == .linux
        switch seen {
        case .running, .kore(.running): return nil
        case .stopped(let state, _):
            return ("tailscale " + (state == .needsLogin ? "signed out" : "stopped"), linux ? sudoLine : nil)
        case .notRunning: return ("tailscale stopped", linux ? daemonLine : nil)
        case .absent, .kore(.unavailable): return ("tailscale absent", linux ? installLine : nil)
        case .denied: return ("no sudo", linux ? sudoLine : nil)
        case .kore(.signIn): return ("tailscale signed out", nil)
        }
    }

    package func run(want: String?, grant: String?, relogin: Bool = false) -> Report {
        var report = Report()
        var failure: String?
        var person: (error: String, action: String?)?
        report.add("version", version)
        report.add("link", link)

        if let want, ReleaseManifest.newer(want, than: version) {
            do {
                if let swapped = try update() {
                    report.add("update", swapped)
                    report.updated = true
                    return report
                }
                report.add("update", "no newer release")
            } catch {
                report.add("update", "failed \(error)")
                failure = "update failed"
            }
        } else {
            report.add("update", "current")
        }

        switch service() {
        case .running:
            report.add("service", "running")
        case .stopped:
            if startDaemon() {
                report.add("service", "started")
            } else {
                report.add("service", "failed to start")
                failure = failure ?? "service didn't start"
            }
        case .missing:
            do {
                _ = try installService()
                report.add("service", "installed")
            } catch {
                report.add("service", "failed \(error)")
                failure = failure ?? "service didn't install"
            }
        }
        if let linger = linger() { report.add("linger", linger ? "on" : "off") }

        let identity: BoxIdentity
        do {
            identity = try BoxIdentity.loadOrCreate(paths)
        } catch {
            report.add("error", "identity: \(error)")
            report.add("state", "failed")
            report.exit = Exit.failed
            return report
        }
        report.add("device", identity.device.uuidString.lowercased())
        report.add("code", identity.code)
        if let grant {
            let grants = GrantStore(paths.grants)
            let held = grants.load(grant)
            let forgotten = held?.device.map { device in !DeviceStore(paths: paths).all().contains { $0.id == device } } ?? false
            if let held, !forgotten {
                report.add("mac", held.device == nil ? "allowed" : "enrolled")
            } else {
                do {
                    try grants.allow(grant, control: .full, socket: paths.socket) { _ in !forgotten }
                    HostJournal.audit("allow", ["grant": grant, "how": forgotten ? "upgrade, its Mac forgotten" : "upgrade"])
                    report.add("mac", "allowed")
                } catch {
                    report.add("mac", "failed \(error)")
                    failure = failure ?? "grant: \(error)"
                }
            }
        }

        var config = HostConfig.load(paths.config, home: home)
        let wasOn = config.netOn
        if !wasOn {
            config.net = true
            do {
                try config.save(paths.config)
                HostJournal.audit("net", ["on": "1", "how": "upgrade"])
            } catch {
                report.add("net", "failed \(error)")
                report.add("error", "config: \(error)")
                report.add("state", "failed")
                report.exit = Exit.failed
                return report
            }
        }
        if !DeviceStore(paths: paths).claimed { _ = try? NetJoin.mark(paths, at: now()) }
        report.add("net", "on")
        report.add("os", os.rawValue)
        let since = stateTime()
        var said: String?
        if !wasOn || !listening() {
            reload()
            said = listen(since)
        } else {
            said = currentState()
        }
        let seen = tailscale(relogin)
        switch seen {
        case .running(let node, let account):
            report.add("tailnet", "tailscale")
            report.add("tailscale", "running")
            if let node { report.add("node", node) }
            if let account { report.add("account", account) }
        case .stopped(let state, let login):
            report.add("tailnet", "tailscale")
            report.add("tailscale", state == .needsLogin ? "signed out" : "stopped")
            if let login { report.add("login", login) }
        case .notRunning:
            report.add("tailnet", "tailscale")
            report.add("tailscale", "stopped")
        case .absent:
            report.add("tailscale", "absent")
        case .denied:
            report.add("tailnet", "tailscale")
            report.add("tailscale", "no access")
        case .kore(let kore):
            report.add("tailscale", "absent")
            switch kore {
            case .running(let node, let account):
                report.add("tailnet", "kore")
                if let node { report.add("node", node) }
                if let account { report.add("account", account) }
            case .signIn(let page):
                report.add("tailnet", "kore")
                if let page { report.add("login", page) }
            case .unavailable(let why):
                report.add("tailnet", "unavailable " + why)
            }
        }
        person = Self.person(seen, os: os)
        var running = false
        if case .running = seen { running = true }
        if case .kore(.running) = seen { running = true }
        if running, said?.hasPrefix("listening") != true {
            said = listening() ? currentState() : (listen(stateTime()) ?? said)
        }
        if let said { report.add("listen", said) }
        if running, let said, !said.hasPrefix("listening") {
            if said.contains("in use") {
                let uid = portHolder()
                person = person ?? ("port held" + (uid.map { " by uid \($0)" } ?? ""), nil)
            } else if failure == nil, person == nil {
                person = ("not listening", nil)
            }
        }

        if let person {
            report.add("error", person.error)
            if let action = person.action { report.add("action", action) }
            report.add("state", "needs you")
            report.exit = Exit.person
        } else if let failure {
            report.add("error", failure)
            report.add("state", "failed")
            report.exit = Exit.failed
        } else {
            report.add("state", "done")
            report.exit = Exit.done
        }
        return report
    }

    private func currentState() -> String? {
        (try? String(contentsOf: paths.netState, encoding: .utf8))?.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func listening() -> Bool { currentState()?.hasPrefix("listening") == true }

    private func stateTime() -> Date? {
        (try? FileManager.default.attributesOfItem(atPath: paths.netState.path))?[.modificationDate] as? Date
    }
}

extension HostUpgrade {
    package static func standard(paths: HostPaths, home: URL) -> HostUpgrade {
        var upgrade = HostUpgrade(
            paths: paths,
            update: {
                let updater = HostUpdate(target: URL(fileURLWithPath: HostService.executable()))
                let scratch = FileManager.default.temporaryDirectory.appendingPathComponent("kore-host-upgrade-\(getpid())")
                defer { try? FileManager.default.removeItem(at: scratch) }
                try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
                let file = try updater.download(into: scratch)
                switch try updater.apply(file, force: false) {
                case .same: return nil
                case .updated(let from, let to):
                    if let manifest = try? updater.manifest(beside: file) { _ = updater.placeTailnet(manifest, folder: scratch, base: HostUpdate.latest, pin: paths.tailnetPin) }
                    _ = HostUpdate.restart(paths: paths, home: home)
                    return "\(from) → \(to)"
                }
            },
            service: {
                let installed = HostService.installed(paths) != nil || FileManager.default.fileExists(atPath: HostService.unitFile(home: home).path)
                guard installed else { return .missing }
                return HostLock.held(paths.lock) ? .running : .stopped
            },
            installService: {
                try HostService.install(HostService.kind(), executable: HostService.executable(), home: home, user: HostService.user(), paths: paths)
            },
            startDaemon: {
                HostService.start(HostService.installed(paths), executable: HostService.executable(), home: home, paths: paths)
                    && HostService.waitForDaemon(paths)
            },
            linger: {
                #if os(Linux)
                let said = HostService.system(["loginctl", "show-user", HostService.user(), "--property=Linger", "--value"])
                return said.ok ? said.lastLine == "yes" : nil
                #else
                return nil
                #endif
            },
            tailscale: { relogin in
                let box = BoxTailnet.standard(paths)
                if box.choice().startsSidecar, box.helper() == nil, fetchTailnet(pin: paths.tailnetPin) {
                    let since = (try? FileManager.default.attributesOfItem(atPath: paths.netState.path))?[.modificationDate] as? Date
                    signal(paths)
                    _ = waitForState(paths, since: since, seconds: 5)
                }
                return look(paths: paths, box: box, relogin: relogin)
            },
            reload: { signal(paths) },
            listen: { since in waitForState(paths, since: since, seconds: 5) },
            portHolder: { PortHolder.uid(port: HostNet.port).flatMap { $0 == getuid() ? nil : $0 } })
        upgrade.home = home.path
        return upgrade
    }

    static func signal(_ paths: HostPaths) {
        guard HostLock.held(paths.lock), let text = try? String(contentsOf: paths.pid, encoding: .utf8),
              let pid = Int32(text.trimmingCharacters(in: .whitespacesAndNewlines)), pid > 1
        else { return }
        kill(pid, SIGHUP)
    }

    static func fetchTailnet(base: String = ProcessInfo.processInfo.environment["KORE_RELEASE_URL"] ?? HostUpdate.latest, pin: URL) -> Bool {
        let updater = HostUpdate(target: URL(fileURLWithPath: HostService.executable()))
        let scratch = FileManager.default.temporaryDirectory.appendingPathComponent("kore-host-tailnet-\(getpid())")
        defer { try? FileManager.default.removeItem(at: scratch) }
        guard (try? FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)) != nil,
              (try? updater.fetchManifest(into: scratch, from: base)) != nil,
              let manifest = try? updater.manifest(beside: scratch.appendingPathComponent("SHA256SUMS"))
        else { return false }
        _ = updater.placeTailnet(manifest, folder: scratch, base: base, pin: pin)
        return FileManager.default.isExecutableFile(atPath: updater.tailnetTarget.path)
    }

    static func look(paths: HostPaths, box: BoxTailnet, relogin: Bool, kore: (HostPaths, Bool) -> BoxTailnet.Kore = { BoxTailnet.read($0, relogin: $1) }) -> Tailscale {
        let (found, local) = box.installed()
        let choice = box.forced ? .sidecar : TailnetChooser.chooseBeside(found)
        if choice == .sidecar || (choice == .beside && box.helper() != nil) { return .kore(kore(paths, relogin)) }
        guard let local else { return .notRunning }
        do {
            let status = try local.status()
            if status.backendState == .running { return .running(node: status.selfNode?.publicKey, account: status.login) }
            return .stopped(status.backendState, login: status.authURL.flatMap { $0.isEmpty ? nil : $0 })
        } catch TailnetError.unauthorized {
            return .denied
        } catch {
            return .notRunning
        }
    }

    static func waitForState(_ paths: HostPaths, since: Date?, seconds: Double) -> String? {
        let end = Date().addingTimeInterval(seconds)
        func read() -> (Date?, String?) {
            let at = (try? FileManager.default.attributesOfItem(atPath: paths.netState.path))?[.modificationDate] as? Date
            let text = (try? String(contentsOf: paths.netState, encoding: .utf8))?.trimmingCharacters(in: .whitespacesAndNewlines)
            return (at, text)
        }
        while Date() < end {
            let (at, text) = read()
            if let at, text?.isEmpty == false, since.map({ at > $0 }) ?? true { return text }
            usleep(100_000)
        }
        return read().1
    }
}
