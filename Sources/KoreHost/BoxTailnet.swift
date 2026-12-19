import Foundation
import KoreCore
import KoreNet
import KoreTrust
import Tailnet
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#elseif canImport(Musl)
import Musl
#endif

extension HostPaths {
    var tailnetFolder: URL { state.appendingPathComponent("tailnet") }
    var tailnetSocket: URL { tailnetFolder.appendingPathComponent("kt.sock") }
    package var tailnetKey: URL { state.appendingPathComponent("tailnet.key") }
}

package enum BoxOS: String, Equatable, Sendable {
    case linux, macos

    package static var here: BoxOS {
        #if os(macOS)
        .macos
        #else
        .linux
        #endif
    }
}

package struct BoxTailnet: Sendable {
    package enum Pick: @unchecked Sendable {
        case installed(any Tailnet, TailnetChooser.Choice)
        case kore(any Tailnet, alive: @Sendable () -> Bool, stop: @Sendable () -> Void, beside: (any Tailnet)? = nil)
        case unavailable(String)
    }

    package var installed: @Sendable () -> (TailnetChooser.Installed, (any Tailnet)?)
    package var helper: @Sendable () -> URL?
    package var start: @Sendable (_ helper: URL, _ key: Data) throws -> (tailnet: any Tailnet, alive: @Sendable () -> Bool, stop: @Sendable () -> Void)
    package var key: @Sendable () throws -> Data
    package var forced = false
    package var appears: @Sendable (@escaping @Sendable () -> Void) -> (@Sendable () -> Void)? = { _ in nil }
    var comingUp: @Sendable () -> Bool = { false }
    static let bootGrace: TimeInterval = 45
    package var exits = SidecarExits()

    package init(
        installed: @escaping @Sendable () -> (TailnetChooser.Installed, (any Tailnet)?), helper: @escaping @Sendable () -> URL?,
        start: @escaping @Sendable (URL, Data) throws -> (tailnet: any Tailnet, alive: @Sendable () -> Bool, stop: @Sendable () -> Void),
        key: @escaping @Sendable () throws -> Data, forced: Bool = false,
        appears: @escaping @Sendable (@escaping @Sendable () -> Void) -> (@Sendable () -> Void)? = { _ in nil },
        comingUp: @escaping @Sendable () -> Bool = { false }, exits: SidecarExits = SidecarExits()
    ) {
        self.exits = exits
        self.appears = appears
        self.installed = installed
        self.helper = helper
        self.start = start
        self.key = key
        self.forced = forced
        self.comingUp = comingUp
    }

    package static let helperName = NetSidecar.helperName
    package static let noHelper = "no kore-tailnet beside kore-host"

    package func choice() -> TailnetChooser.Choice {
        forced ? .sidecar : TailnetChooser.chooseBeside(installed().0)
    }

    package func choose() -> Pick {
        var (found, local) = installed()
        // At boot tailscaled may lack its socket or answer NoState briefly: treat as starting, else two nodes run.
        let starting: (TailnetChooser.Installed) -> Bool = { $0 == .state(.stopped) || $0 == .state(.noState) }
        if !forced, starting(found), comingUp() {
            let end = Date().addingTimeInterval(Self.bootGrace)
            HostJournal.note("korenet tailscale starting", ["wait": "\(Int(Self.bootGrace))s"])
            while Date() < end {
                usleep(250_000)
                (found, local) = installed()
                if !starting(found) || !comingUp() { break }
            }
        }
        let choice = forced ? .sidecar : TailnetChooser.chooseBeside(found)
        guard choice.startsSidecar else { return .installed(local ?? TailnetLocal(), choice) }
        let waitForInstalled = Pick.installed(local ?? TailnetLocal(), TailnetChooser.fallback(found))
        guard let helper = helper() else { return choice == .beside ? waitForInstalled : .unavailable(Self.noHelper) }
        do {
            let made = try start(helper, try key())
            return .kore(made.tailnet, alive: made.alive, stop: made.stop, beside: choice == .beside ? (local ?? TailnetLocal()) : nil)
        } catch {
            return choice == .beside ? waitForInstalled : .unavailable("\(error)")
        }
    }

    package static func standard(_ paths: HostPaths, environment: [String: String] = ProcessInfo.processInfo.environment) -> BoxTailnet {
        let extra = arguments(environment)
        let exits = SidecarExits()
        return BoxTailnet(
            installed: { TailnetChooser.installed(LocalAPIClient()) },
            helper: { helper(executable: URL(fileURLWithPath: HostService.executable()), environment: environment) },
            start: { helper, key in
                try verify(helper, pin: paths.tailnetPin)
                let sidecar: NetSidecar
                do {
                    sidecar = try NetSidecar.start(helper: helper, folder: paths.tailnetFolder, key: key, arguments: extra, exited: { exits.fire($0) })
                } catch let error as TailnetError where error.wrongKey {
                    HostJournal.note("korenet own", ["state": "unreadable", "action": "started afresh"])
                    try? FileManager.default.removeItem(at: paths.tailnetFolder.appendingPathComponent("state"))
                    BoxOwnRecord.unreadable(paths)
                    sidecar = try NetSidecar.start(helper: helper, folder: paths.tailnetFolder, key: key, arguments: extra, exited: { exits.fire($0) })
                }
                return (sidecar.tailnet, { sidecar.running }, { sidecar.stop() })
            },
            key: { try key(paths) },
            forced: forced(environment), appears: { TailscaledAppears.watch($0) }, comingUp: { tailscaledStarting() }, exits: exits)
    }

    static func tailscaledStarting(
        run: (String) -> String = { HostService.system(["systemctl", "is-active", $0]).output },
        enabled: (String) -> String = { HostService.system(["systemctl", "is-enabled", $0]).output }, uptime: () -> Double? = bootUptime
    ) -> Bool {
        #if os(Linux)
        let active = run("tailscaled.service").trimmingCharacters(in: .whitespacesAndNewlines)
        if active == "activating" || active == "reloading" || active == "active" { return true }
        guard active == "inactive", enabled("tailscaled.service").trimmingCharacters(in: .whitespacesAndNewlines) == "enabled" else { return false }
        return (uptime() ?? .infinity) < 180
        #else
        return false
        #endif
    }

    static func bootUptime() -> Double? {
        (try? String(contentsOfFile: "/proc/uptime", encoding: .utf8)).flatMap { $0.split(separator: " ").first.flatMap { Double($0) } }
    }

    package static func verify(_ helper: URL, pin: URL) throws {
        let have = try ReleaseManifest.sha256(helper)
        guard let want = (try? String(contentsOf: pin, encoding: .utf8))?.trimmingCharacters(in: .whitespacesAndNewlines), !want.isEmpty else {
            try self.pin(have, to: pin)
            HostJournal.note("korenet helper pinned", ["sha256": String(have.prefix(16))])
            return
        }
        guard want == have else {
            HostJournal.note("korenet helper refused", ["want": String(want.prefix(16)), "have": String(have.prefix(16))])
            throw TailnetError.sidecar(changedHelper)
        }
    }

    static let changedHelper = "kore-tailnet changed since kore-host put it there: run `kore-host update --force`"

    static func pinBeside(executable: String, to file: URL) {
        guard let helper = helper(executable: URL(fileURLWithPath: executable), environment: [:]), let have = try? ReleaseManifest.sha256(helper) else { return }
        guard (try? String(contentsOf: file, encoding: .utf8))?.trimmingCharacters(in: .whitespacesAndNewlines) != have, (try? pin(have, to: file)) != nil else { return }
        HostJournal.note("korenet helper pinned", ["sha256": String(have.prefix(16)), "by": "install-service"])
    }

    package static func pin(_ sha256: String, to pin: URL) throws {
        try HostPaths.privateFolder(pin.deletingLastPathComponent())
        try HostPaths.privateFile(Data((sha256 + "\n").utf8), to: pin)
    }

    package static func helper(executable: URL, environment: [String: String]) -> URL? {
        let files = FileManager.default
        let beside = executable.resolvingSymlinksInPath().deletingLastPathComponent().appendingPathComponent(helperName)
        if files.isExecutableFile(atPath: beside.path) { return beside }
        if let set = environment["KORE_TAILNET_BIN"], !set.isEmpty, files.isExecutableFile(atPath: set) { return URL(fileURLWithPath: set) }
        return nil
    }

    package static func forced(_ environment: [String: String]) -> Bool { environment["KORE_HOST_TAILNET"] == "kore" }

    package static func arguments(_ environment: [String: String], host: String = ProcessInfo.processInfo.hostName) -> [String] {
        var out: [String] = []
        if let name = environment["KORE_HOST_TAILNET_NAME"], !name.isEmpty, name.count <= 63,
           name.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-") }) {
            out += ["-hostname", name]
        } else {
            out += ["-hostname", NetSidecar.nodeName(host)]
        }
        if environment["KORE_HOST_TAILNET_EPHEMERAL"] == "1" { out.append("-ephemeral") }
        return out + NetListener.helperArguments(NetListener.configured(environment))
    }

    package static func key(_ paths: HostPaths) throws -> Data {
        try HostPaths.privateFolder(paths.state)
        if let kept = try PrivateFile.read(paths.tailnetKey), kept.count == 32 { return kept }
        let made = secureRandom(32)
        try PrivateFile.write(made, to: paths.tailnetKey)
        return made
    }

    package enum Kore: Equatable, Sendable {
        case running(node: String?, account: String?)
        case signIn(String?)
        case unavailable(String)
    }

    static let unavailablePrefix = "not listening: kore-tailnet unavailable: "

    package static func read(
        _ paths: HostPaths, within: TimeInterval = 10, relogin: Bool = false, now: () -> Date = Date.init, pause: () -> Void = { usleep(200_000) }
    ) -> Kore {
        let sidecar = TailnetSidecar(path: paths.tailnetSocket.path, answerWait: 3000)
        if relogin { try? sidecar.logout() }
        let end = now().addingTimeInterval(within)
        var last: TailnetStatus?
        while true {
            if let said = (try? String(contentsOf: paths.netState, encoding: .utf8))?.trimmingCharacters(in: .whitespacesAndNewlines),
               said.hasPrefix(unavailablePrefix) {
                return .unavailable(String(said.dropFirst(unavailablePrefix.count)))
            }
            if let status = try? sidecar.status() {
                last = status
                if status.backendState == .running { return .running(node: status.selfNode?.publicKey, account: status.login) }
                if let page = status.authURL, page.hasPrefix("https://") { return .signIn(page) }
            }
            guard now() < end else { break }
            pause()
        }
        if let last { return last.backendState == .running ? .running(node: last.selfNode?.publicKey, account: last.login) : .signIn(nil) }
        return .unavailable("kore-tailnet isn't running")
    }
}
