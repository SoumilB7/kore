import Foundation
import LinkProtocol

#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#elseif canImport(Musl)
import Musl
#endif

/// `host.job` (0.3.10): a full-grant Mac's setup jobs on a box linked on KoreNet, so none goes
/// over SSH beside a live link. Each is named (`JobWire.Job`); the box builds its script itself
/// (`BoxMachine`, `BoxAgent`, `BoxMachine.installable`) or runs its own `kore-host upgrade`.
package enum HostJobs {
    /// Runs `executable` with `arguments` in `environment`, ended past `limit`: its status and
    /// what it printed (stdout and stderr, the end of it). 124 when it ran past `limit`.
    package typealias Run = @Sendable (_ executable: String, _ arguments: [String], _ limit: Duration, _ environment: [String: String]) async -> (
        status: Int32, output: String
    )

    /// The status a job that ran past its bound ends with (`timeout`'s).
    static let timedOut: Int32 = 124

    /// How long a job's process group has to go after SIGTERM before SIGKILL.
    static let grace: Duration = .seconds(5)

    package static let process: Run = { executable, arguments, limit, environment in
        await withCheckedContinuation { continuation in
            Thread.detachNewThread {
                continuation.resume(returning: group(executable, arguments, limit: limit, grace: grace, environment: environment))
            }
        }
    }

    /// What a job printed, kept to its end (`JobWire.outputMax`), as its own thread reads it.
    final class Tail: @unchecked Sendable {
        private let lock = NSLock()
        private var data = Data()

        func add(_ bytes: UnsafeRawBufferPointer) {
            lock.lock()
            defer { lock.unlock() }
            data.append(contentsOf: bytes)
            if data.count > 2 * JobWire.outputMax { data = data.suffix(JobWire.outputMax) }
        }

        var text: String {
            lock.lock()
            defer { lock.unlock() }
            return String(decoding: data.suffix(JobWire.outputMax), as: UTF8.self)
        }
    }

    /// `executable` in a process group of its own, with its children (an installer's curl, npm):
    /// stdin /dev/null, stdout and stderr one pipe, nothing else of the daemon's open. Past
    /// `limit` the whole group gets SIGTERM, and SIGKILL `grace` later when any of it is left.
    /// It returns once the program itself ended, never waiting on a child holding the pipe.
    static func group(_ executable: String, _ arguments: [String], limit: Duration, grace: Duration, environment: [String: String]) -> (status: Int32, output: String) {
        var ends: [Int32] = [0, 0]
        guard pipe(&ends) == 0 else { return (127, "no pipe for the job: \(String(cString: strerror(errno)))") }
        let (reading, writing) = (ends[0], ends[1])
        #if canImport(Darwin)
        var actions: posix_spawn_file_actions_t?
        var attr: posix_spawnattr_t?
        #else
        var actions = posix_spawn_file_actions_t()
        var attr = posix_spawnattr_t()
        #endif
        posix_spawn_file_actions_init(&actions)
        posix_spawnattr_init(&attr)
        defer {
            posix_spawn_file_actions_destroy(&actions)
            posix_spawnattr_destroy(&attr)
        }
        posix_spawn_file_actions_addopen(&actions, 0, "/dev/null", O_RDONLY, 0)
        posix_spawn_file_actions_adddup2(&actions, writing, 1)
        posix_spawn_file_actions_adddup2(&actions, writing, 2)
        posix_spawnattr_setpgroup(&attr, 0)
        // The daemon ignores SIGTERM, SIGINT, SIGHUP, SIGPIPE (it handles them itself): the job's
        // signals are the defaults again, none blocked, so SIGTERM ends it and a pipe's reader
        // going ends its writer.
        var defaults = sigset_t()
        sigemptyset(&defaults)
        for signal: Int32 in 1..<32 where signal != SIGKILL && signal != SIGSTOP { sigaddset(&defaults, signal) }
        posix_spawnattr_setsigdefault(&attr, &defaults)
        var unblocked = sigset_t()
        sigemptyset(&unblocked)
        posix_spawnattr_setsigmask(&attr, &unblocked)
        let flags = POSIX_SPAWN_SETPGROUP | POSIX_SPAWN_SETSIGDEF | POSIX_SPAWN_SETSIGMASK
        #if canImport(Darwin)
        // Only stdio goes with it: none of the daemon's sockets.
        posix_spawnattr_setflags(&attr, Int16(flags | POSIX_SPAWN_CLOEXEC_DEFAULT))
        #else
        let open = ((try? FileManager.default.contentsOfDirectory(atPath: "/proc/self/fd")) ?? []).compactMap { Int32($0) }
        for fd in Set(open) where fd > 2 { posix_spawn_file_actions_addclose(&actions, fd) }
        posix_spawnattr_setflags(&attr, Int16(flags))
        #endif
        let argv = ([executable] + arguments).map { strdup($0) } + [nil]
        let envp = environment.map { strdup("\($0.key)=\($0.value)") } + [nil]
        defer { for item in argv + envp { free(item) } }
        var pid: pid_t = 0
        let spawned = posix_spawn(&pid, executable, &actions, &attr, argv, envp)
        close(writing)
        guard spawned == 0 else {
            close(reading)
            return (127, "\(executable) didn't start: \(String(cString: strerror(spawned)))")
        }

        let tail = Tail()
        let drained = DispatchSemaphore(value: 0)
        Thread.detachNewThread {
            var buffer = [UInt8](repeating: 0, count: 16 << 10)
            while true {
                let count = buffer.withUnsafeMutableBytes { read(reading, $0.baseAddress, $0.count) }
                if count > 0 {
                    buffer.withUnsafeBytes { tail.add(UnsafeRawBufferPointer(rebasing: $0[0..<count])) }
                } else if count < 0, errno == EINTR {
                    continue
                } else {
                    break
                }
            }
            close(reading)
            drained.signal()
        }

        let clock = ContinuousClock()
        let started = clock.now
        var status: Int32 = 0
        func reaped() -> Bool {
            let said = waitpid(pid, &status, WNOHANG)
            return said == pid || (said < 0 && errno != EINTR)
        }
        var late = false
        var closed = false
        var nap = 0.01
        while !reaped() {
            if clock.now - started >= limit {
                late = true
                break
            }
            Thread.sleep(forTimeInterval: nap)
            nap = min(nap * 2, 0.25)
        }
        if late {
            kill(-pid, SIGTERM)
            let termed = clock.now
            var gone = false
            while clock.now - termed < grace {
                if !gone { gone = reaped() }
                // The program gone, and its group with it (nothing left, or nothing holding its
                // output): no SIGKILL to wait for.
                if gone {
                    if kill(-pid, 0) != 0 { break }
                    if drained.wait(timeout: .now()) == .success {
                        closed = true
                        break
                    }
                }
                Thread.sleep(forTimeInterval: 0.05)
            }
            kill(-pid, SIGKILL)
            if !gone { while waitpid(pid, &status, 0) < 0, errno == EINTR {} }
        }
        // Its output once the pipe closes, or a moment after: a child keeping it isn't waited on.
        if !closed { _ = drained.wait(timeout: .now() + 1) }
        let text = tail.text
        if late {
            let seconds = Double(limit.components.seconds) + Double(limit.components.attoseconds) / 1e18
            return (timedOut, text + (text.hasSuffix("\n") || text.isEmpty ? "" : "\n") + "ran past \(max(1, Int(seconds.rounded(.up)))) s")
        }
        return (status & 0x7f == 0 ? (status >> 8) & 0xff : 128 + (status & 0x7f), text)
    }

    /// An sh script run by `run`, from a private file (never on a pipe's stdin: a script that
    /// ends early would leave a write to nowhere).
    static func script(_ text: String, limit: Duration, environment: [String: String], run: Run) async -> (status: Int32, output: String) {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("kore-job-\(UUID().uuidString.prefix(8))", isDirectory: true)
        let file = folder.appendingPathComponent("job.sh")
        defer { try? FileManager.default.removeItem(at: folder) }
        do {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            try Data(text.utf8).write(to: file)
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
        } catch {
            return (1, "no room for the job here: \(error.localizedDescription)")
        }
        return await run("/bin/sh", [file.path], limit, environment)
    }

    /// Words a tool says when the disk filled under it.
    package static func diskFull(_ said: String) -> Bool {
        let text = said.lowercased()
        return ["no space left on device", "disk quota exceeded", "enospc"].contains { text.contains($0) }
    }

    /// A job's output as the Mac shows it (its last line): one that failed on a full disk ends with
    /// that, plainly, after the tool's own words.
    package static func plain(_ status: Int32, _ output: String) -> String {
        status != 0 && diskFull(output) ? output + (output.hasSuffix("\n") || output.isEmpty ? "" : "\n") + "the box's disk is full" : output
    }

    /// What the job does here: its status and output, as `JobWire.Result` carries them.
    static func perform(_ ask: JobWire.Ask, executable: String, environment: [String: String], run: Run) async -> (status: Int32, output: String) {
        let limit = JobWire.limit(ask.job)
        switch ask.job {
        case .detect:
            return await script(BoxMachine.script(deep: ask.deep ?? true), limit: limit, environment: environment, run: run)
        case .git:
            return await script(BoxMachine.path + "\n" + BoxMachine.gitScript(name: ask.name, email: ask.email), limit: limit, environment: environment, run: run)
        case .upgrade:
            return await run(executable, ["upgrade"] + (ask.relogin == true ? ["--relogin"] : []), limit, environment)
        case .agent, .tool:
            // What this box has now decides the script, as the Mac's look at it would.
            let looked = await script(BoxMachine.script(deep: false), limit: JobWire.limit(.detect), environment: environment, run: run)
            guard looked.status == 0, let machine = BoxMachine.parse(looked.output) else { return (1, "couldn't look at this box first") }
            let name = ask.name ?? ""
            if ask.job == .tool {
                guard let text = machine.toolScript(name) else { return (1, "\(name) needs a password to install here") }
                return await script(text, limit: limit, environment: environment, run: run)
            }
            guard let agent = BoxAgent(rawValue: name) else { return (1, "not a CLI Kore installs") }
            switch agent.script(on: machine) {
            case .success(let text):
                return await script(BoxMachine.path + "\n" + text, limit: limit, environment: environment, run: run)
            case .failure(.tool(let tool)):
                return (1, "\(tool) isn't on this box · \(name)'s install needs it")
            case .failure(.noBuild):
                return (1, "\(name) has no build for \(machine.kind)")
            }
        }
    }
}

extension HostDaemon {
    /// `host.job`: a full-grant Mac's (never a phone's, never a lesser grant's) setup job, named,
    /// checked (`JobWire.check`), audited, run apart from the daemon, its end answered. One
    /// install at a time.
    func job(_ data: Data, from client: LinkClient) {
        guard let ask = try? JSONDecoder().decode(JobWire.Ask.self, from: data) else { return }
        func answer(_ status: Int32, _ output: String, refused: Bool? = nil) {
            client.sendRaw(StreamWire.encode(JobWire.Result(id: ask.id, status: status, output: String(output.suffix(JobWire.outputMax)), refused: refused)))
        }
        guard client.current() == .full, client.device?.kind != .phone else {
            client.denied(JobWire.ask)
            return answer(1, "Setting this box up needs a Mac with full control.", refused: true)
        }
        if let why = JobWire.check(ask) { return answer(1, why, refused: true) }
        let installs = ask.job == .agent || ask.job == .tool || ask.job == .upgrade
        if installs {
            guard !installing else { return answer(1, "another install is running on this box", refused: true) }
            installing = true
        }
        HostJournal.audit("job", [
            "device": client.deviceId.map { $0.uuidString.lowercased() }, "job": ask.job.rawValue,
            "name": ask.job == .agent || ask.job == .tool ? ask.name : nil, "relogin": ask.relogin == true ? "1" : nil,
        ])
        var environment = sessionEnv
        environment["HOME"] = HostPaths.home(sessionEnv).path
        let (run, executable) = (jobRun, HostService.executable())
        Task { [weak self] in
            let done = await HostJobs.perform(ask, executable: executable, environment: environment, run: run)
            if installs { self?.installing = false }
            HostJournal.note("job done", ["job": ask.job.rawValue, "status": "\(done.status)"])
            answer(done.status, HostJobs.plain(done.status, done.output))
        }
    }
}
