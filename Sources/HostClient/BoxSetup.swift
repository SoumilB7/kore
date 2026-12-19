import Foundation
import KoreCore
import LinkProtocol
import SystemConfiguration

package struct BoxRan: Sendable, Equatable {
    package var status: Int32
    package var output: String

    package init(status: Int32, output: String = "") {
        self.status = status
        self.output = output
    }

    package var ok: Bool { status == 0 }
    package static let timedOut: Int32 = 124
    static let noAnswer = "no answer over SSH in time"
    package var lastLine: String {
        output.split(whereSeparator: \.isNewline).last.map { String($0).trimmingCharacters(in: .whitespaces) } ?? ""
    }
}

package struct BoxShell: Sendable {
    package var ssh: String
    package var scp: String

    package init(ssh: String = SSHTransport.ssh, scp: String = SSHTransport.scp) {
        self.ssh = ssh
        self.scp = scp
    }

    static let options = [
        "-T", "-o", "BatchMode=yes", "-o", "ConnectTimeout=10", "-o", "ServerAliveInterval=5", "-o", "ServerAliveCountMax=3",
    ]
    package var quick: Duration = .seconds(30)
    package var reach: Duration = .seconds(20)

    package func run(_ alias: String, _ command: String, input: String? = nil) async -> BoxRan {
        let argv = await BoxSSH.argv(alias, program: ssh, options: Self.options, [command])
        return await Self.process(ssh, Array(argv.dropFirst()), input: input)
    }

    package func script(_ alias: String, _ script: String, limit: Duration? = nil, answer: Duration? = nil) async -> BoxRan {
        let argv = await BoxSSH.argv(alias, program: ssh, options: Self.options, ["sh -s"])
        let mark = "kore-began-" + UUID().uuidString.prefix(8)
        let said = answer == nil ? script : "echo \(mark)\n" + script
        var ran = await Self.process(ssh, Array(argv.dropFirst()), input: said, limit: limit, answer: answer.map { ($0, mark) })
        if answer != nil { ran.output = ran.output.replacingOccurrences(of: mark + "\n", with: "") }
        return ran
    }

    package func run(install script: String, on alias: String, limit: Duration) async -> BoxRan {
        await self.script(alias, script, limit: limit, answer: reach)
    }

    package func copy(_ file: URL, to alias: String, path: String) async -> BoxRan {
        let head = await BoxSSH.head(alias, program: scp, options: ["-q", "-o", "BatchMode=yes", "-o", "ConnectTimeout=10"])
        return await Self.process(scp, Array(head.dropFirst()) + ["--", file.path, BoxSSH.host(alias) + ":" + path])
    }

    func process(_ arguments: [String], input: String?) async -> BoxRan { await Self.process(ssh, arguments, input: input) }

    // A ProxyCommand child can hold ssh's output pipe open after ssh exits; don't wait for EOF past the limit.
    static func process(
        _ executable: String, _ arguments: [String], input: String? = nil, limit: Duration? = nil, answer: (within: Duration, mark: String)? = nil
    ) async -> BoxRan {
        return await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                let process = Process()
                process.executableURL = URL(fileURLWithPath: executable)
                process.arguments = arguments
                let out = Pipe()
                process.standardOutput = out
                process.standardError = out
                let stdin = input.map { _ in Pipe() }
                process.standardInput = stdin ?? FileHandle.nullDevice
                do { try process.run() } catch {
                    return continuation.resume(returning: BoxRan(status: 127, output: error.localizedDescription))
                }
                if let stdin, let input {
                    _ = fcntl(stdin.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1)
                    try? stdin.fileHandleForWriting.write(contentsOf: Data(input.utf8))
                    try? stdin.fileHandleForWriting.close()
                }
                let clock = ContinuousClock()
                let started = clock.now
                var data = Data()
                var late = false
                var silent = false
                var began = answer == nil
                var gone: ContinuousClock.Instant?
                var buffer = [UInt8](repeating: 0, count: 16 << 10)
                let fd = out.fileHandleForReading.fileDescriptor
                reading: while true {
                    let now = clock.now
                    if !late, !silent, process.isRunning {
                        if let limit, now - started >= limit { late = true }
                        else if !began, let answer, now - started >= answer.within { silent = true }
                        if late || silent {
                            process.terminate()
                            gone = now
                        }
                    }
                    if let gone, now - gone >= .seconds(1) {
                        if process.isRunning { kill(process.processIdentifier, SIGKILL) }
                        if now - gone >= .seconds(2) { break reading }
                    }
                    if gone == nil, let limit, !process.isRunning, now - started >= limit { gone = now }
                    var ready = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
                    let bounded = limit != nil || answer != nil
                    guard poll(&ready, 1, bounded ? 100 : -1) > 0 else { continue }
                    let n = read(fd, &buffer, buffer.count)
                    if n < 0, errno == EINTR { continue }
                    guard n > 0 else { break }
                    data.append(contentsOf: buffer[0..<n])
                    if !began, let answer, data.range(of: Data(answer.mark.utf8)) != nil { began = true }
                }
                process.waitUntilExit()
                let output = String(decoding: data, as: UTF8.self)
                if silent { return continuation.resume(returning: BoxRan(status: AttachExit.sshFailed, output: output + "\n" + BoxRan.noAnswer)) }
                if late, let limit {
                    let minutes = Int(limit.components.seconds) / 60
                    let took = minutes >= 1 ? "\(minutes) min" : "\(Int(limit.components.seconds)) s"
                    return continuation.resume(returning: BoxRan(status: BoxRan.timedOut, output: output + "\nit took longer than \(took), so Kore stopped it"))
                }
                continuation.resume(returning: BoxRan(status: process.terminationStatus, output: output))
            }
        }
    }
}

package enum BoxFix: Equatable, Sendable {
    case setUp
    case start
    case update
    case setUpAnyway, updateAnyway
    case updateOlder(String)
    case setUpAgents
    case differences(Int)
    case tryAgain
    case copy(String)
    case install(String)
    case installLinuxKit(update: Bool)
    case showLog(String)
    case signIn(String)
    case relogin
    case trust(BoxHostKey.Offer)
    case checkAgain

    package var title: String {
        switch self {
        case .setUp: "Set up"
        case .start: "Start"
        case .update: "Update"
        case .setUpAnyway: "Set up anyway"
        case .updateAnyway: "Update anyway"
        case .updateOlder(let version): "Put \(version) there"
        case .setUpAgents: "Set up agents"
        case .differences: "Fix"
        case .tryAgain: "Try again"
        case .copy: "Copy"
        case .install, .installLinuxKit: "Install"
        case .showLog: "Show log"
        case .signIn: "Sign in ↗"
        case .relogin: "Sign in again ↗"
        case .trust: "Trust"
        case .checkAgain: "Check again"
        }
    }
}

package struct BoxSetup: Sendable {
    package var alias: String
    package var grant: String
    package var shell: BoxShell
    package var binary: @Sendable (BoxBinary.Request) async throws -> (url: URL, temporary: Bool)
    package var mayInstallKit = false
    package var tailnet: @Sendable (_ platform: String) async -> (url: URL, temporary: Bool)?
    package var signInOwn = false
    package var openURL: @MainActor @Sendable (URL) -> Void = { _ in }
    package var signInWait: TimeInterval = 300

    package init(
        alias: String, grant: String, shell: BoxShell = BoxShell(),
        binary: @escaping @Sendable (BoxBinary.Request) async throws -> (url: URL, temporary: Bool) = { try await BoxBinary.local($0) },
        tailnet: @escaping @Sendable (String) async -> (url: URL, temporary: Bool)? = { KoreLog.isTestProcess ? nil : await BoxTailnetBinary.local($0) }
    ) {
        self.alias = alias
        self.grant = grant
        self.shell = shell
        self.binary = binary
        self.tailnet = tailnet
    }

    package static let kitLine = "Building kore-host needs Swift's Linux kit (about 2 GB)"
    static let target = ".local/bin/kore-host"
    static let tailnetTarget = ".local/bin/kore-tailnet"
    static let room = 150 * 1024

    package struct Failure: Error, Equatable, Sendable {
        package var message: String
        package var fix: BoxFix?
        package init(message: String, fix: BoxFix? = nil) {
            self.message = message
            self.fix = fix
        }
    }

    package struct Done: Sendable, Equatable {
        package var machine: BoxMachine
        package var warning: String?
        package var own: NetNodeWire.Own?

        package init(machine: BoxMachine, warning: String? = nil, own: NetNodeWire.Own? = nil) {
            self.machine = machine
            self.warning = warning
            self.own = own
        }
    }

    package func detect(deep: Bool = true) async throws(Failure) -> BoxMachine {
        let ran = await shell.script(alias, BoxMachine.script(deep: deep), limit: shell.quick)
        if let why = await Self.dead(alias, ran) { throw why }
        guard let machine = BoxMachine.parse(ran.output) else {
            throw Failure(message: "\(NodeNames.name(alias)) didn't answer like a shell" + (ran.lastLine.isEmpty ? "" : ": " + ran.lastLine), fix: .tryAgain)
        }
        return machine
    }

    @discardableResult
    package func run(allow: Bool, step: @escaping @MainActor @Sendable (String) -> Void) async throws(Failure) -> Done {
        let retry: BoxFix = allow ? .setUp : .update
        await step("Checking \(NodeNames.name(alias))…")
        let machine = try await detect()
        if let why = machine.unsupported(alias) { throw Failure(message: why) }
        guard let platform = machine.platform else { throw Failure(message: "\(NodeNames.name(alias)) runs \(machine.uname)") }
        if let free = machine.freeKB, free < Self.room {
            throw Failure(message: "\(NodeNames.name(alias)) has \(free / 1024) MB free · kore-host needs about \(Self.room / 1024) MB", fix: .tryAgain)
        }

        await step("Getting kore-host for \(machine.kind)…")
        let file: (url: URL, temporary: Bool)
        do {
            file = try await binary(BoxBinary.Request(platform: platform, mayInstallKit: mayInstallKit) { await step($0) })
        } catch is BoxHostBuild.KitNeeded {
            throw Failure(message: Self.kitLine, fix: .installLinuxKit(update: !allow))
        } catch let why as Failure {
            throw why
        } catch {
            throw Failure(message: "Couldn't get kore-host for \(NodeNames.name(alias)): \(error.localizedDescription)", fix: retry)
        }
        defer { if file.temporary { try? FileManager.default.removeItem(at: file.url) } }

        await step("Copying kore-host to \(NodeNames.name(alias))…")
        let folder = await shell.run(alias, "mkdir -p .local/bin")
        guard folder.ok else { throw fail(folder, "Couldn't make ~/.local/bin on \(NodeNames.name(alias))", retry) }
        let copied = await shell.copy(file.url, to: alias, path: Self.target + ".new")
        guard copied.ok else { throw fail(copied, "Couldn't copy kore-host to \(NodeNames.name(alias))", retry) }
        let checked = await shell.run(alias, "chmod 755 \(Self.target).new && \(Self.target).new --version")
        guard checked.ok, checked.output.contains("kore-host ") else {
            _ = await shell.run(alias, "rm -f \(Self.target).new")
            throw fail(checked, "That kore-host doesn't run on \(NodeNames.name(alias))", nil)
        }
        let moved = await shell.run(alias, "mv -f \(Self.target).new \(Self.target)")
        guard moved.ok else { throw fail(moved, "Couldn't put kore-host in place on \(NodeNames.name(alias))", retry) }
        await putTailnet(platform, step: step)

        await step("Starting kore-host (\(machine.service))…")
        let installed = await shell.run(alias, "\(Self.target) install-service")
        guard installed.ok else { throw fail(installed, "kore-host didn't start on \(NodeNames.name(alias))", retry) }
        if allow {
            await step("Letting this Mac in…")
            let allowed = await shell.run(alias, "\(Self.target) allow '\(grant)' --control full")
            guard allowed.ok else { throw fail(allowed, "\(NodeNames.name(alias)) didn't let this Mac in", retry) }
        }
        var found = machine
        found.koreHost = checked.output.split(whereSeparator: \.isNewline).first { $0.hasPrefix("kore-host ") }.map(String.init)
        let warning = installed.output.contains("linger is off") ? "\(NodeNames.name(alias)) doesn't start kore-host at boot · sudo loginctl enable-linger" : nil
        let own = signInOwn ? await ownStep(step: step) : nil
        return Done(machine: found, warning: warning, own: own)
    }

    private func ownStep(step: @escaping @MainActor @Sendable (String) -> Void) async -> NetNodeWire.Own? {
        let name = NodeNames.name(alias)
        await step("Kore's tailnet on \(name)…")
        let first = await shell.run(alias, "\(Self.target) net on >/dev/null && \(Self.target) tailnet --within 25")
        guard first.ok, var own = NetNodeWire.Own.parse(report: first.output) else { return nil }
        if !own.signedIn, own.page == nil {
            let again = await shell.run(alias, "\(Self.target) tailnet --within 25")
            if again.ok, let later = NetNodeWire.Own.parse(report: again.output) { own = later }
        }
        if !own.signedIn, let page = own.page, let url = URL(string: page) {
            await openURL(url)
            await step("Kore's tailnet on \(name) · finish signing in, it's open in your browser")
            let second = await shell.run(alias, "\(Self.target) tailnet --until-in --within \(Int(signInWait))")
            if second.ok, let after = NetNodeWire.Own.parse(report: second.output) { own = after }
        }
        return own
    }

    private func putTailnet(_ platform: String, step: @escaping @MainActor @Sendable (String) -> Void) async {
        guard let file = await tailnet(platform) else { return }
        defer { if file.temporary { try? FileManager.default.removeItem(at: file.url) } }
        guard let hash = try? ReleaseManifest.sha256(file.url) else { return }
        let target = Self.tailnetTarget
        let there = await shell.run(alias, "sha256sum \(target) 2>/dev/null || shasum -a 256 \(target) 2>/dev/null")
        if there.ok, there.output.hasPrefix(hash) { return }
        await step("Copying kore-tailnet to \(NodeNames.name(alias))…")
        let copied = await shell.copy(file.url, to: alias, path: target + ".new")
        guard copied.ok else { return }
        let checked = await shell.run(
            alias, "chmod 755 \(target).new && case \"$(\(target).new 2>&1)\" in *'usage: kore-tailnet'*) mv -f \(target).new \(target) ;; *) rm -f \(target).new; exit 1 ;; esac")
        if !checked.ok { HostLog.note(alias, "kore-tailnet", "didn't run there: " + checked.lastLine) }
    }

    package func start() async throws(Failure) {
        let started = await shell.run(alias, "\(Self.target) start")
        guard started.ok else { throw fail(started, "kore-host didn't start on \(NodeNames.name(alias))", .tryAgain) }
    }

    private func fail(_ ran: BoxRan, _ fallback: String, _ fix: BoxFix?) -> Failure {
        if ran.status == AttachExit.sshFailed { return Self.sshFailure(alias, ran.output) }
        return ran.lastLine.isEmpty ? Failure(message: fallback, fix: fix) : Failure(message: fallback + ": " + ran.lastLine, fix: fix)
    }

    package static func sshFailure(_ name: String, _ said: String) -> Failure {
        let address = BoxAddress(name)
        let ssh = address?.command() ?? "ssh \(name)"
        let text = said.lowercased()
        if text.contains("remote host identification has changed") {
            let reset = "ssh-keygen -R \(address?.host ?? name)"
            return Failure(message: "This could be an attack: \(name)'s host key changed, so Kore won't trust it · check with the box, then \(reset)", fix: .copy(reset))
        }
        if text.contains("host key verification failed") || text.contains("host key is known") {
            return Failure(message: newKeyLine(name, ssh), fix: .copy(ssh))
        }
        if text.contains("permission denied") || text.contains("too many authentication failures") {
            let copyID = address?.command("ssh-copy-id") ?? "ssh-copy-id \(name)"
            return Failure(message: "\(name) needs a key · \(copyID)", fix: .copy(copyID))
        }
        if text.contains("could not resolve hostname") || text.contains("name or service not known") {
            return Failure(message: "Can't find \(name) · check the name", fix: .tryAgain)
        }
        if text.contains("connection refused") { return Failure(message: "\(name) refused SSH", fix: .tryAgain) }
        return Failure(message: "Can't reach \(name)", fix: .tryAgain)
    }

    @MainActor package static func dead(_ alias: String, _ ran: BoxRan) -> Failure? {
        guard ran.status == AttachExit.sshFailed || ran.status == BoxRan.timedOut else { return nil }
        let name = NodeDirectory.shared.sshAlias(forKey: alias) ?? alias
        let why = sshFailure(name, ran.status == BoxRan.timedOut ? "" : ran.output)
        guard why.fix == .tryAgain, HostConnection.live(alias)?.isOnline == true else { return why }
        return Failure(message: "\(NodeNames.name(alias)) is connected, but this goes over SSH, and SSH doesn't answer", fix: .tryAgain)
    }

    static func newKeyLine(_ name: String, _ ssh: String) -> String { "\(name)'s host key is new · \(ssh) once in Terminal" }

    static func isNewKey(_ line: String) -> Bool { line.contains("'s host key is new · ") && line.hasSuffix(" once in Terminal") }

    package static func macGrantName() -> String {
        let name = (SCDynamicStoreCopyLocalHostName(nil) as String?) ?? ProcessInfo.processInfo.hostName
        let first = name.split(separator: ".").first.map(String.init) ?? name
        let kept = String(first.unicodeScalars.filter { $0.isASCII && (CharacterSet.alphanumerics.contains($0) || "_-".unicodeScalars.contains($0)) }.prefix(64))
        return kept.isEmpty ? "mac" : kept
    }

    private static func grantKey(_ alias: String) -> String { "boxGrant." + alias }
    private static func commandKey(_ alias: String) -> String { "boxKoreHost." + alias }

    package static func grant(for alias: String, defaults: UserDefaults? = .standard) -> String {
        defaults?.string(forKey: grantKey(alias)) ?? macGrantName()
    }

    static func setGrant(_ grant: String, for alias: String, defaults: UserDefaults? = .standard) {
        defaults?.set(grant, forKey: grantKey(alias))
    }

    package static func command(for alias: String, defaults: UserDefaults? = .standard) -> String {
        defaults?.string(forKey: commandKey(alias)) ?? SSHTransport.defaultCommand
    }

    package static func forget(_ alias: String, defaults: UserDefaults?) {
        defaults?.removeObject(forKey: grantKey(alias))
        defaults?.removeObject(forKey: commandKey(alias))
    }
}

package enum BoxBinary {
    package static let overrideKey = "koreHostBinary"

    package struct Request: Sendable {
        package var platform: String
        package var mayInstallKit: Bool
        package var step: @Sendable (String) async -> Void
        var mayBuild = true

        package init(platform: String, mayInstallKit: Bool = false, step: @escaping @Sendable (String) async -> Void = { _ in }) {
            self.platform = platform
            self.mayInstallKit = mayInstallKit
            self.step = step
        }
    }

    package static func arch(uname: String) -> String? {
        let words = uname.split(separator: " ").map(String.init)
        guard words.first == "Linux", let machine = words.last else { return nil }
        switch machine {
        case "x86_64", "amd64": return "x86_64"
        case "aarch64", "arm64": return "aarch64"
        default: return nil
        }
    }

    package static var here: String {
        #if arch(arm64)
        "macos-arm64"
        #else
        "macos-x86_64"
        #endif
    }

    package static func local(
        _ request: Request, override: String? = UserDefaults.standard.string(forKey: overrideKey),
        beside: URL? = Bundle.main.executableURL?.deletingLastPathComponent(), build: BoxHostBuild = .here
    ) async throws -> (url: URL, temporary: Bool) {
        let platform = request.platform
        let name = "kore-host-" + platform
        var found: URL?
        if let path = override, !path.isEmpty {
            let url = URL(fileURLWithPath: (path as NSString).expandingTildeInPath)
            var isDir: ObjCBool = false
            if FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir), isDir.boolValue {
                found = [name + ".xz", name].map { url.appendingPathComponent($0) }.first { FileManager.default.fileExists(atPath: $0.path) }
            } else {
                found = url
            }
        }
        if found == nil { found = build.cached(platform) }
        if found == nil, platform == here, let beside {
            let built = beside.appendingPathComponent("kore-host")
            if FileManager.default.isExecutableFile(atPath: built.path) { found = built }
        }
        let file: URL
        if let found {
            file = found
        } else if !request.mayBuild {
            throw BoxBinary.NotBuilt(platform: platform)
        } else {
            file = URL(fileURLWithPath: try await BoxBuilds.shared.once("build-" + platform) {
                try await build.build(platform, mayInstallKit: request.mayInstallKit, step: request.step).path
            })
        }
        guard file.pathExtension == "xz" else { return (file, false) }
        let data = try unxz(Data(contentsOf: file))
        let temp = FileManager.default.temporaryDirectory.appendingPathComponent("\(name)-\(UUID().uuidString.prefix(8))")
        try data.write(to: temp)
        return (temp, true)
    }

    struct NotBuilt: Error, CustomStringConvertible {
        var platform: String
        var description: String { "no kore-host build for \(platform) on this Mac" }
    }

    package static func unxz(_ data: Data) throws -> Data {
        try (data as NSData).decompressed(using: .lzma) as Data
    }
}
