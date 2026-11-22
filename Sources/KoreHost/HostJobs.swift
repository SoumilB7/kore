import Foundation
import LinkProtocol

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

    package static let process: Run = { executable, arguments, limit, environment in
        await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .utility).async {
                let process = Process()
                process.executableURL = URL(fileURLWithPath: executable)
                process.arguments = arguments
                process.environment = environment
                process.standardInput = FileHandle.nullDevice
                let out = Pipe()
                process.standardOutput = out
                process.standardError = out
                do { try process.run() } catch {
                    return continuation.resume(returning: (127, "\(executable) didn't start: \(error.localizedDescription)"))
                }
                let started = DispatchTime.now()
                let seconds = Double(limit.components.seconds) + Double(limit.components.attoseconds) / 1e18
                let late = DispatchWorkItem { if process.isRunning { process.terminate() } }
                DispatchQueue.global().asyncAfter(deadline: started + seconds, execute: late)
                let data = out.fileHandleForReading.readDataToEndOfFile()
                process.waitUntilExit()
                late.cancel()
                let text = String(decoding: data.suffix(JobWire.outputMax), as: UTF8.self)
                let ran = Double(DispatchTime.now().uptimeNanoseconds - started.uptimeNanoseconds) / 1e9
                if process.terminationReason == .uncaughtSignal, ran >= seconds {
                    return continuation.resume(returning: (timedOut, text + (text.hasSuffix("\n") || text.isEmpty ? "" : "\n") + "ran past \(max(1, Int(seconds.rounded(.up)))) s"))
                }
                continuation.resume(returning: (process.terminationStatus, text))
            }
        }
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
            answer(done.status, done.output)
        }
    }
}
