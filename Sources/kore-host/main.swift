import Foundation
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#elseif canImport(Musl)
import Musl
#endif
import AgentTools
import KoreCore
import KoreHost
import KoreNet
import KoreTrust
import LinkProtocol
import Tailnet

Disclaim.execIfAsked()

HostMemory.smallPages()

let usage = """
    usage: kore-host run
           kore-host join
           kore-host upgrade [--want <version>] [--grant <name>] [--relogin]
           kore-host tailnet [--within <seconds>] [--until-in]
           kore-host net on|off
           kore-host devices [allow [--owner] <id|code> | remove <id|code|name> | rekey [<code>] [--yes] | forget-approval <code|name>]   (a code: "0009 a0e9", or "0009")
           kore-host status
           kore-host attach --as <name> [--proto 2]
           kore-host allow <name> [--control watch|act|full] | allow <name> --service [--to <chat id>] [--from <program>]
           kore-host revoke <name>
           kore-host grants
           kore-host side reset <folder>   (the folder's window runs on this box again; ends a switch under way)
           kore-host mcp
           kore-host kore <command>     (Kore's chat commands for a box chat: kore help)
           kore-host install-service
           kore-host start
           kore-host uninstall [--purge]
           kore-host facts
           kore-host update [--check | --file <kore-host-linux-ARCH.xz>] [--now] [--force]
           kore-host verify <file>
           kore-host --version
    """

setenv("KORE_LOG_DIR", "off", 0)

func fail(_ message: String, code: Int32 = 2) -> Never {
    FileHandle.standardError.write(Data((message + "\n").utf8))
    exit(code)
}

let arguments = Array(CommandLine.arguments.dropFirst())
if URL(fileURLWithPath: CommandLine.arguments.first ?? "").lastPathComponent == "kore" { exit(HostCommand.run(arguments)) }
let paths = HostPaths()
let grants = GrantStore(paths.grants)
let inChat = ProcessInfo.processInfo.environment[KoreReach.chatVariable] != nil
let home = HostPaths.home()
var keep: [Any] = []

func releaseUpdater() -> HostUpdate {
    #if DEBUG
    var updater = HostUpdate(target: URL(fileURLWithPath: HostService.executable()))
    let test = ProcessInfo.processInfo.environment
    if let key = test["KORE_TEST_RELEASE_KEY"] { updater.key = key }
    if let version = test["KORE_TEST_VERSION"] { updater.current = version }
    if let platform = test["KORE_TEST_PLATFORM"] { updater.platform = platform }
    return updater
    #else
    return HostUpdate(target: URL(fileURLWithPath: HostService.executable()))
    #endif
}

func setNet(_ on: Bool) {
    var config = HostConfig.load(paths.config, home: home.path)
    config.net = on
    do { try config.save(paths.config) } catch { fail("kore-host: \(error)") }
    if HostLock.held(paths.lock), let text = try? String(contentsOf: paths.pid, encoding: .utf8),
       let pid = Int32(text.trimmingCharacters(in: .whitespacesAndNewlines)) {
        kill(pid, SIGHUP)
    }
}

func runningPid() -> String {
    let pid = (try? String(contentsOf: paths.pid, encoding: .utf8))?.trimmingCharacters(in: .whitespacesAndNewlines)
    return pid.map { " (pid \($0))" } ?? ""
}

switch arguments.first {
case "pipe":
    exit(PipeClient.run(Array(arguments.dropFirst())))
case "run":
    signal(SIGPIPE, SIG_IGN)
    // Drop inherited agent credentials: started from a chat shell they would leak to every terminal and helper.
    HostDaemon.dropInheritedAgentCredentials()
    HostMemory.keepPrivate()
    if let problem = paths.runtimeProblem { fail("kore-host: \(problem)") }
    if HostLock.held(paths.lock) { fail("kore-host is already running\(runningPid()); this one stops here") }
    // Children start through this binary to reset signals the daemon ignores and blocks, so they stay killable.
    Disclaim.trampoline = Bundle.main.executablePath
    HostAskHook.install()
    HostDaemon.keepSenders(paths)
    let host = HostDaemon(paths: paths)
    // Ignore SIGHUP before start: its default action would kill a daemon still starting.
    signal(SIGHUP, SIG_IGN)
    let reload = DispatchSource.makeSignalSource(signal: SIGHUP, queue: .main)
    reload.setEventHandler { MainActor.assumeIsolated { host.reloadNet() } }
    reload.resume()
    keep.append(reload)
    signal(SIGUSR1, SIG_IGN)
    let devicesChanged = DispatchSource.makeSignalSource(signal: SIGUSR1, queue: .main)
    devicesChanged.setEventHandler { MainActor.assumeIsolated { host.devicesChanged() } }
    devicesChanged.resume()
    keep.append(devicesChanged)
    #if DEBUG
    let test = ProcessInfo.processInfo.environment
    if let hold = test["KORE_TEST_HOLD_START"] {
        HostDaemon.startHeld = {
            close(open(hold + ".reached", O_WRONLY))
            close(open(hold, O_RDONLY))
        }
    }
    if let said = test["KORE_TEST_RELOADED"] { HostDaemon.reloaded = { close(open(said, O_WRONLY)) } }
    #endif
    do {
        try host.start()
    } catch HostLockError.held {
        fail("kore-host is already running\(runningPid()); this one stops here")
    } catch {
        fail("\(error)")
    }
    HostService.notifyReady()
    for number in [SIGTERM, SIGINT] {
        signal(number, SIG_IGN)
        let source = DispatchSource.makeSignalSource(signal: number, queue: .main)
        source.setEventHandler {
            MainActor.assumeIsolated {
                host.stop(restarting: number == SIGTERM && HostDaemon.restarting(paths))
                SocketEnd.settle()
                exit(0)
            }
        }
        source.resume()
        keep.append(source)
    }
    keep.append(host)
    dispatchMain()
case "allow" where arguments.contains("--service"):
    exit(ServiceCommands.allow(Array(arguments.dropFirst()), inChat: inChat, sendWith: "kore-host kore") { HostServiceCommands.ask($0, paths: paths) })
case "allow":
    guard arguments.count >= 2 else { fail(usage) }
    guard ServiceGrantStore(grants: paths.grants).load(arguments[1]) == nil else {
        fail("A service grant is named \(arguments[1]): pick another name, or kore-host revoke \(arguments[1]) first.")
    }
    var control = GrantControl.act
    if let at = arguments.firstIndex(of: "--control") {
        guard at + 1 < arguments.count, let picked = GrantControl(rawValue: arguments[at + 1]) else { fail("--control is watch, act or full") }
        control = picked
    }
    let replacing = grants.load(arguments[1]) != nil
    do {
        let book = DeviceStore(paths: paths).book
        let grant = try grants.allow(arguments[1], control: control, socket: paths.socket) { id in
            do { return try book.record(id) != nil } catch { return true }
        }
        print("allowed \(grant.name) (\(grant.control.rawValue))" + (replacing ? ": its old connection ends at its next command" : ""))
    } catch { fail("\(error)") }
case "revoke":
    guard arguments.count >= 2 else { fail(usage) }
    let revoked = ServiceCommands.revoke(arguments[1], ServiceGrantStore(grants: paths.grants), inChat: inChat, other: { grants.revoke($0) })
    if revoked == 0, HostLock.held(paths.lock), let text = try? String(contentsOf: paths.pid, encoding: .utf8),
        let pid = Int32(text.trimmingCharacters(in: .whitespacesAndNewlines))
    {
        kill(pid, SIGUSR1)
    }
    exit(revoked)
case "side":
    guard arguments.count >= 3, arguments[1] == "reset" else { fail(usage) }
    let reset = HostDaemon.sideReset(arguments[2], paths: paths)
    guard reset.ok else { fail(reset.line, code: 1) }
    print(reset.line)
case "grants":
    for grant in grants.all() { print("\(grant.name)\t\(grant.control.rawValue)") }
    for line in HostServiceCommands.lines(paths: paths) { print(line) }
case "status":
    for line in HostStatus.lines(paths: paths, home: home.path, tailnet: { HostStatus.tailnet(paths) }) { print(line) }
case "join":
    let box = BoxTailnet.standard(paths)
    switch box.choice() {
    case .installed:
        let status = try? TailnetLocal().status()
        print("Using Tailscale on this box" + (status?.selfNode.map { " (" + $0.tailscaleIPs.joined(separator: ", ") + ")" } ?? ""))
    case .stopped, .signedOut:
        fail(BoxOS.here == .macos
            ? "Tailscale on this Mac is stopped or signed out: open Tailscale and sign in, then `kore-host join` again."
            : "Tailscale is stopped or signed out on this box: run `sudo tailscale up`, then `kore-host join` again.")
    case .sidecar, .beside:
        if box.helper() == nil {
            print(BoxOS.here == .macos
                ? "No Tailscale here and no kore-tailnet beside kore-host: install the Tailscale app and sign in, or set this box up again from Kore."
                : "No Tailscale here and no kore-tailnet beside kore-host: run `kore-host update`, or install Tailscale and run `sudo tailscale up`.")
        } else {
            print("Using Kore's own tailnet (kore-tailnet): kore-host starts it, and its sign-in page shows here.")
        }
    }
    do {
        let me = try BoxIdentity.loadOrCreate(paths)
        var code = try NetJoin.mark(paths, at: Date())
        setNet(true)
        print("KoreNet is on for this box (kore-host net off turns it off)")
        if case let choice = box.choice(), choice == .sidecar || choice == .beside, box.helper() != nil {
            guard BoxOwnRecord.join(wait: { BoxOwnRecord.wait(paths, within: $0, untilSignedIn: $1) }, say: { print($0) }) else { exit(1) }
            code = try NetJoin.mark(paths, at: Date())
        }
        print("device      \(me.device.uuidString.lowercased())")
        print("key         \(KeyPrint.groups(me.signer.publicKey))")
        print("claim code  \(ClaimCode.shown(ClaimCode.printed(secret: code, key: me.signer.publicKey)))")
        print("Within 10 minutes, open Devices in Kore on your Mac, check the key matches, and type the claim code on its card.")
        print("Only a Mac that types this code can claim this box.")
    } catch { fail("kore-host: \(error)") }
case "upgrade":
    func option(_ name: String) -> String? {
        guard let at = arguments.firstIndex(of: name) else { return nil }
        guard at + 1 < arguments.count else { fail(usage) }
        return arguments[at + 1]
    }
    let want = option("--want"), grant = option("--grant")
    if let grant, !Grant.valid(grant) { fail("kore-host: \(GrantError.badName)") }
    let relogin = arguments.contains("--relogin")
    let report = HostUpgrade.standard(paths: paths, home: home).run(want: want, grant: grant, relogin: relogin)
    for line in report.text { print(line) }
    if report.updated {
        fflush(stdout)
        let next = ["kore-host", "upgrade"] + (grant.map { ["--grant", $0] } ?? []) + (relogin ? ["--relogin"] : [])
        let argv = next.map { strdup($0) } + [nil]
        execv(HostService.executable(), argv)
        fail("kore-host: the new kore-host didn't start (\(String(cString: strerror(errno))))", code: 1)
    }
    exit(report.exit)
case "tailnet":
    let within = arguments.firstIndex(of: "--within").flatMap { at in at + 1 < arguments.count ? TimeInterval(arguments[at + 1]) : nil } ?? 0
    guard BoxTailnet.helper(executable: URL(fileURLWithPath: HostService.executable()), environment: ProcessInfo.processInfo.environment) != nil else {
        print("own: none")
        exit(0)
    }
    let record = BoxOwnRecord.wait(paths, within: max(0, min(within, 900)), untilSignedIn: arguments.contains("--until-in"))
    for line in (record?.own ?? .signedOut(.never)).report { print(line) }
case "net":
    switch arguments.dropFirst().first {
    case "on":
        setNet(true)
        print("KoreNet on: kore-host listens on this box's Tailscale addresses (port \(HostNet.port))")
    case "off":
        setNet(false)
        print("KoreNet off: no port, no Tailscale watching; SSH attach keeps working")
    case nil:
        print(HostConfig.load(paths.config, home: home.path).netOn ? "on" : "off")
    default:
        fail(usage)
    }
case "devices":
    let store = DeviceStore(paths: paths)
    if let what = arguments.dropFirst().first, ["allow", "remove", "rekey", "forget-approval"].contains(what), !(what == "rekey" && arguments.count < 3),
        let refused = HostServiceCommands.adminRefusal(what, paths: paths, inChat: inChat)
    {
        fail("kore-host: " + refused)
    }
    switch arguments.dropFirst().first {
    case nil:
        let devices = store.all()
        if devices.isEmpty { print("no devices yet") }
        for device in devices {
            print([DeviceRecord.code(device.id), device.name, device.kind.rawValue, device.abilities.names.joined(separator: "+"), device.owner ? "owner" : ""]
                .filter { !$0.isEmpty }.joined(separator: "\t"))
        }
        for waiting in store.pending() {
            print(["pending", waiting.code ?? "-", waiting.name, waiting.kind?.rawValue ?? "?", waiting.login, waiting.claim ? "claim" : ""]
                .filter { !$0.isEmpty }.joined(separator: "\t"))
        }
        for gone in (try? store.book.revoked()) ?? [] {
            print(["removed here", DeviceRecord.code(gone.id), gone.name, gone.kind.rawValue, "epoch \(gone.epoch)"].joined(separator: "\t"))
        }
    case "allow":
        guard arguments.count >= 3 else { fail(usage) }
        do {
            let owner = arguments.contains("--owner")
            let which = arguments[2...].filter { $0 != "--owner" }.joined(separator: " ")
            let record: DeviceRecord
            do {
                record = try store.allow(which, owner: owner, at: Date())
            } catch DeviceStore.StoreError.noSuch {
                let gone = try store.reallow(which)
                HostJournal.audit("reallow", ["device": gone.id.uuidString.lowercased(), "kind": gone.kind.rawValue, "how": "cli"])
                print("allowed \(gone.name) again here: no longer kept out; its Mac's next push brings it back")
                exit(0)
            }
            HostJournal.audit("allow", ["device": record.id.uuidString.lowercased(), "kind": record.kind.rawValue, "how": "cli"])
            let can = record.kind == .mac && !record.owner ? "read+ask, not an owner" : record.abilities.names.joined(separator: "+") + (record.owner ? ", owner" : "")
            print("allowed \(record.name) (\(record.kind.rawValue), \(can))")
        } catch { fail("kore-host: \(error)") }
    case "forget-approval":
        guard arguments.count >= 3 else { fail(usage) }
        do {
            let record = try store.forgetApproval(arguments[2...].joined(separator: " "))
            let held = record.approvalKey.map(ServiceApproval.keyPrint)
            HostJournal.audit("service approval key", ["device": record.id.uuidString.lowercased(), "how": "forgotten", "print": held])
            print(record.approvalKey == nil
                ? "\(record.name) had no approval key here"
                : "forgot \(record.name)'s approval key (print \(held ?? "")): its next Allow sets it again, and its card says so; services it allowed with the old one stop")
        } catch { fail("kore-host: \(error)") }
    case "remove":
        guard arguments.count >= 3 else { fail(usage) }
        do {
            switch try store.remove(arguments[2...].joined(separator: " ")) {
            case .device(let record, let dropped):
                HostJournal.audit("revoke", ["device": record.id.uuidString.lowercased(), "kind": record.kind.rawValue, "how": "cli"])
                if HostLock.held(paths.lock), let text = try? String(contentsOf: paths.pid, encoding: .utf8),
                    let pid = Int32(text.trimmingCharacters(in: .whitespacesAndNewlines))
                {
                    kill(pid, SIGUSR1)
                }
                print("removed \(record.name)" + (dropped.isEmpty ? "" : " and what it added: " + dropped.map(\.name).joined(separator: ", ")))
            case .pending(let entry):
                HostJournal.audit("deny", ["node": entry.nodeKey, "device": entry.device.map { $0.uuidString.lowercased() }, "how": "cli"])
                print("denied \(entry.name)")
            }
        } catch { fail("kore-host: \(error)") }
    case "rekey":
        let asked = HostRekeys.asked(paths)
        let typed = arguments.dropFirst(2).filter { $0 != "--yes" }.joined(separator: " ")
        guard !typed.isEmpty else {
            if asked.isEmpty { print("no key changes waiting") }
            for ask in asked {
                print([DeviceRecord.code(ask.device), ask.name, "was " + KeyPrint.groups(ask.oldKey), "now " + KeyPrint.groups(ask.newKey)].joined(separator: "\t"))
            }
            break
        }
        guard let digits = DeviceRecord.codePrefix(typed),
              let ask = asked.last(where: { DeviceRecord.code($0.device).replacingOccurrences(of: " ", with: "").hasPrefix(digits) })
        else { fail("kore-host: no key change waiting for \(typed) · kore-host devices rekey lists them") }
        guard let record = try? store.book.record(ask.device), record.identityKey == ask.oldKey else {
            HostRekeys.dropAsk(ask.device, paths: paths)
            fail("kore-host: \(ask.name)'s key changed since it asked · nothing done")
        }
        print("\(ask.name) (\(DeviceRecord.code(ask.device))) asks to change its key")
        print("  was \(KeyPrint.groups(ask.oldKey))")
        print("  now \(KeyPrint.groups(ask.newKey))")
        if !arguments.contains("--yes") {
            print("Change it? Only if you just set this Mac up again. [y/N] ", terminator: "")
            guard let answer = readLine(), answer.lowercased().hasPrefix("y") else {
                print("left as it was")
                break
            }
        }
        do {
            try store.book.swapKey(ask.device, from: ask.oldKey, to: ask.newKey, enclave: true)
        } catch { fail("kore-host: \(error)") }
        HostJournal.rekey(device: ask.device, how: "console", old: ask.oldKey, new: ask.newKey)
        HostRekeys.note(ask.name, grant: "", at: Date(), paths: paths, how: "console", device: ask.device)
        HostRekeys.dropAsk(ask.device, paths: paths)
        if HostLock.held(paths.lock), let text = try? String(contentsOf: paths.pid, encoding: .utf8),
            let pid = Int32(text.trimmingCharacters(in: .whitespacesAndNewlines))
        {
            kill(pid, SIGUSR1)
        }
        print("\(ask.name)'s key changed")
    case "logs":
        fail("kore-host: a phone sends its log to its Mac only · in Kore: Devices, the phone's ⋯, Get logs")
    default:
        fail(usage)
    }
case "attach":
    guard arguments.count >= 3, arguments[1] == "--as" else { fail(usage, code: AttachExit.usage.rawValue) }
    if let problem = paths.runtimeProblem { fail("kore-host: \(problem)", code: AttachExit.noRuntime.rawValue) }
    let proto2: Bool
    if let at = arguments.firstIndex(of: "--proto") {
        guard at + 1 < arguments.count, ["1", "2"].contains(arguments[at + 1]) else { fail(usage, code: AttachExit.usage.rawValue) }
        proto2 = arguments[at + 1] == "2"
    } else {
        proto2 = false
    }
    guard let grant = grants.load(arguments[2]), NetAttach.admits(grant, proto2: proto2, at: Date()) else {
        fail("kore-host: no grant named \(arguments[2])", code: AttachExit.noGrant.rawValue)
    }
    signal(SIGPIPE, SIG_IGN)
    MainActor.assumeIsolated {
        if proto2 {
            @MainActor func dial() -> NetAttach? { try? NetAttach(grant: grant, socket: paths.netSocket) { code in exit(code) } }
            var net = dial()
            if net == nil, let kind = HostService.installed(paths) {
                HostService.start(kind, executable: HostService.executable(), home: home, paths: paths)
                if HostService.waitForDaemon(paths) { net = dial() }
            }
            guard let net else { fail("kore-host isn't running", code: AttachExit.notRunning.rawValue) }
            net.start()
            keep.append(net)
            return
        }
        @MainActor func connect() -> Attach? { try? Attach(grant: grant, socket: paths.socket) { code in exit(code) } }
        var attach = connect()
        if attach == nil, let kind = HostService.installed(paths) {
            HostService.start(kind, executable: HostService.executable(), home: home, paths: paths)
            if HostService.waitForDaemon(paths) { attach = connect() }
        }
        guard let attach else {
            let how = HostService.installed(paths) == nil ? " (systemctl --user start kore-host)" : " (see \(paths.state.path)/kore-host.log)"
            fail("kore-host isn't running" + how, code: AttachExit.notRunning.rawValue)
        }
        attach.start()
        keep.append(attach)
    }
    dispatchMain()
case "kore":
    exit(HostCommand.run(Array(arguments.dropFirst())))
case "hook" where arguments.dropFirst().first == "pretool":
    exit(HostAskHook.run(Array(arguments.dropFirst(2))))
case "mcp":
    exit(HostToolServer.run())
case "install-service":
    do {
        let kind = HostService.kind()
        for line in try HostService.install(kind, executable: HostService.executable(), home: home, user: HostService.user(), paths: paths) { print(line) }
    } catch { fail("kore-host: \(error)") }
case "start":
    let kind = HostService.installed(paths)
    guard HostService.start(kind, executable: HostService.executable(), home: home, paths: paths) else {
        fail("kore-host: systemctl --user start kore-host failed (see `journalctl --user -u kore-host`)")
    }
    print(HostService.waitForDaemon(paths) ? "kore-host is running" : "kore-host is starting")
case "facts":
    var facts = AgentFacts.read(home: home)
    let rekeyed = HostRekeys.lines(paths)
    facts.rekeyed = rekeyed.isEmpty ? nil : rekeyed
    print(String(decoding: facts.json(), as: UTF8.self))
case "uninstall":
    var lines = HostService.uninstall(home: home, paths: paths)
    if arguments.contains("--purge") { lines += HostService.purge(paths) }
    for line in lines { print(line) }
    print("the binary stays at \(HostService.executable()): delete it to finish")
case "update":
    let updater = releaseUpdater()
    func value(_ flag: String) -> String? {
        guard let at = arguments.firstIndex(of: flag) else { return nil }
        guard at + 1 < arguments.count else { fail(usage) }
        return arguments[at + 1]
    }
    let scratch = FileManager.default.temporaryDirectory.appendingPathComponent("kore-host-update-\(getpid())")
    try? FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
    let oldPid = (try? String(contentsOf: paths.pid, encoding: .utf8))?.trimmingCharacters(in: .whitespacesAndNewlines)
    let flow = UpdateFlow(
        updater: updater, paths: paths, base: ProcessInfo.processInfo.environment["KORE_RELEASE_URL"] ?? HostUpdate.latest,
        scratch: scratch, tty: isatty(1) == 1, say: { print($0) }, chats: { HostUpdate.chats(paths) },
        restart: {
            let wasRunning = HostLock.held(paths.lock)
            let byExit = HostUpdate.byExit(paths: paths, home: home)
            let said = HostUpdate.restart(paths: paths, home: home)
            if byExit { return (false, said.split(separator: "\n").last.map(String.init) ?? said) }
            let kind = HostService.installed(paths)
            if kind == .onDemand { return (false, "kore-host starts on the new one when Kore connects") }
            if !wasRunning, kind == nil, !FileManager.default.fileExists(atPath: HostService.unitFile(home: home).path) { return (false, said) }
            for _ in 0..<100 {
                let pid = (try? String(contentsOf: paths.pid, encoding: .utf8))?.trimmingCharacters(in: .whitespacesAndNewlines)
                if HostLock.held(paths.lock), pid != oldPid, FileManager.default.fileExists(atPath: paths.socket.path) { return (true, "") }
                usleep(100_000)
            }
            return (false, said.split(separator: "\n").last.map(String.init) ?? "restart it: kore-host start")
        })
    if let file = value("--unsigned") {
        guard let want = value("--want"), let sha = value("--sha256"), let by = value("--by") else { fail(usage) }
        let code = flow.updateUnsigned(
            file: URL(fileURLWithPath: file), want: want, sha256: sha, commit: value("--commit"), by: by, device: value("--device"),
            downgrade: arguments.contains("--downgrade"))
        try? FileManager.default.removeItem(at: scratch)
        exit(code)
    }
    let code = arguments.contains("--check")
        ? flow.check()
        : flow.update(file: value("--file").map { URL(fileURLWithPath: $0) }, now: arguments.contains("--now"), force: arguments.contains("--force"), by: value("--by"))
    try? FileManager.default.removeItem(at: scratch)
    exit(code)
case "verify":
    guard arguments.count == 2 else { fail(usage) }
    do {
        for line in try releaseUpdater().verify(URL(fileURLWithPath: arguments[1])) { print(line) }
    } catch { fail("kore-host: \(error)", code: 1) }
case "--version", "-v", "version":
    print("kore-host \(HostVersion.string) (link \(HostVersion.link))")
default:
    fail(usage)
}
