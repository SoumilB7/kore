#if canImport(Darwin)
import Foundation
import KoreCore

@MainActor
package final class JupyterEngine: NotebookEngine {
    package static let shared = JupyterEngine()

    package var grace: Duration { get { life.grace } set { life.grace = newValue } }
    private let home: URL
    private var own: JupyterServer?
    private var starting: Task<JupyterServer, Error>?
    private var sessions: [String: (session: JupyterKernel, sessionID: String?)] = [:]
    let remotes: JupyterRemotes
    private var life: ServerLifetime!
    private var python: String?

    package init(home: URL = KoreFolders.caches.appendingPathComponent("jupyter", isDirectory: true),
                 grace: Duration = .seconds(60),
                 sleep: @escaping @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) },
                 remotes: JupyterRemotes? = nil) {
        self.home = home
        self.remotes = remotes ?? JupyterRemotes()
        life = ServerLifetime(grace: grace, sleep: sleep) { [weak self] in await self?.stopServer() }
    }

    package var isServerRunning: Bool { own != nil }

    package nonisolated static func sweepAfterCrash(home: URL = KoreFolders.caches.appendingPathComponent("jupyter", isDirectory: true)) {
        guard FileManager.default.fileExists(atPath: home.appendingPathComponent("server.json").path) else { return }
        DispatchQueue.global(qos: .utility).async { JupyterServer.sweep(home: home) }
    }

    package var server: URL? { nil }

    package func availability() async -> JupyterAvailability {
        let result = await JupyterLocator.availability()
        if case .ready(let python, _, _) = result { self.python = python }
        return result
    }

    package func kernelSpecs() async throws -> [KernelSpecInfo] {
        if let own { return try await own.api.kernelSpecs() }
        guard let python = try await pythonPath() else { throw NotebookEngineError("Jupyter isn't installed.") }
        return try await JupyterLocator.kernelSpecs(python: python, environment: environment())
    }

    package func runningKernels() async throws -> [RunningKernelInfo] {
        guard let own else { return [] }
        return try await own.api.runningKernels().map {
            RunningKernelInfo(id: $0.id, specName: $0.specName, notebookPath: $0.notebookPath.flatMap { own.notebookPath(String($0.dropFirst())) },
                              state: $0.state, lastActivity: $0.lastActivity)
        }
    }

    package func open(notebook path: URL, spec: String) async throws -> any KernelSession {
        if FolderTrust.shared.isRestricted(containing: path) { throw NotebookEngineError("This folder is restricted.") }
        life.opened()
        let server: JupyterServer
        do { server = try await startedServer() } catch { life.closed(); throw error }
        let sessionID: String, kernelID: String
        do { (sessionID, kernelID) = try await server.api.createSession(path: server.sessionPath(for: path), kernel: spec) } catch { life.closed(); throw error }
        let specs = (try? await server.api.kernelSpecs()) ?? []
        let info = specs.first { $0.name == spec } ?? KernelSpecInfo(name: spec, displayName: spec, language: "")
        let kernel = JupyterKernel(id: kernelID, spec: info, api: server.api) { [weak server] in server?.isAlive ?? false }
        sessions[kernelID] = (kernel, sessionID)
        server.recordKernels()
        do { try await kernel.connect() } catch {
            await close(kernel)
            throw error
        }
        return kernel
    }

    package func open(notebook path: URL, running kernelID: String) async throws -> any KernelSession {
        guard let server = own, server.isAlive else { throw NotebookEngineError("That kernel isn't running anymore.") }
        guard let info = try await server.api.runningKernels().first(where: { $0.id == kernelID }) else {
            throw NotebookEngineError("That kernel isn't running anymore.")
        }
        let specs = (try? await server.api.kernelSpecs()) ?? []
        let spec = specs.first { $0.name == info.specName } ?? KernelSpecInfo(name: info.specName, displayName: info.specName, language: "")
        let kernel = JupyterKernel(id: kernelID, spec: spec, api: server.api, owned: false) { [weak server] in server?.isAlive ?? false }
        life.opened()
        sessions[kernel.id + "#" + UUID().uuidString] = (kernel, nil)
        do { try await kernel.connect() } catch {
            await close(kernel)
            throw error
        }
        return kernel
    }

    package func install() async throws {
        guard case .missing(_, _, let command) = await JupyterLocator.availability() else { return }
        var env = await CLIExecutable.environment()
        env["PIP_DISABLE_PIP_VERSION_CHECK"] = "1"
        let (ok, tail) = await JupyterLocator.runShell(command, environment: env, timeout: 900)
        guard ok else { throw NotebookEngineError("Jupyter didn't install: \(tail ?? "the command failed")") }
        python = nil
        guard case .ready = await availability() else { throw NotebookEngineError("Jupyter installed, but Kore can't find it on the login shell's PATH.") }
    }

    package func otherKernels(near folder: URL?, trusted: Bool) async -> [KernelSpecInfo] {
        let envs = JupyterLocator.environments(near: trusted ? folder : nil)
        var out: [KernelSpecInfo] = []
        for python in envs {
            guard let version = await JupyterLocator.ipykernelPython(python) else { continue }
            let spec = KernelSpecInfo(name: JupyterLocator.specName(python), displayName: "Python \(version) (\(JupyterLocator.envLabel(python)))",
                                      language: "python", interpreter: python)
            JupyterLocator.writeSpec(spec, home: home)
            out.append(spec)
        }
        return out
    }

    package func close(_ session: any KernelSession) async {
        guard let key = sessions.first(where: { $0.value.session === session })?.key, let entry = sessions.removeValue(forKey: key) else {
            await session.shutdown()
            return
        }
        entry.session.disconnect()
        if let id = entry.sessionID { try? await own?.api.deleteSession(id) }
        life.closed()
    }

    package func connect(server address: String, token: String?, remember: Bool) async throws -> any NotebookEngine {
        try await remotes.connect(address, token: token, remember: remember)
    }

    package func knownServers() -> [URL] { remotes.known() }
    package func forget(server: URL) { remotes.forget(server) }

    private func startedServer() async throws -> JupyterServer {
        if let own, own.isAlive { return own }
        own = nil
        if let starting { return try await starting.value }
        let home = home
        let task = Task { [weak self] () throws -> JupyterServer in
            guard let self, let python = try await self.pythonPath() else { throw NotebookEngineError("Jupyter isn't installed.") }
            JupyterServer.sweep(home: home)
            return try await JupyterServer.start(python: python, home: home, environment: await self.environment())
        }
        starting = task
        defer { starting = nil }
        let s = try await task.value
        own = s
        return s
    }

    func stopServer() async {
        life.reset()
        for (_, entry) in sessions { entry.session.disconnect() }
        sessions = [:]
        guard let server = own else { return }
        own = nil
        await server.stop()
    }

    package func terminate() {
        own?.terminate()
        own = nil
        remotes.endKoreSessions(within: 1)
    }

    private func pythonPath() async throws -> String? {
        if let python { return python }
        if case .ready(let p, _, _) = await availability() { return p }
        return nil
    }

    private func environment() async -> [String: String] {
        var env = await CLIExecutable.environment()
        env["JUPYTER_CONFIG_DIR"] = home.appendingPathComponent("config").path
        env["JUPYTER_RUNTIME_DIR"] = home.appendingPathComponent("runtime").path
        env["JUPYTER_PLATFORM_DIRS"] = nil
        env["PYTHONUNBUFFERED"] = "1"
        env["JUPYTER_PATH"] = ([home.appendingPathComponent("data").path] + (env["JUPYTER_PATH"].map { [$0] } ?? [])).joined(separator: ":")
        return env
    }
}

enum JupyterLocator {
    package static func candidates(home: URL = FileManager.default.homeDirectoryForCurrentUser, path: String) -> [String] {
        var out = [home.appendingPathComponent(".venvs/kore/bin/python").path]
        for dir in path.split(separator: ":") { out.append(String(dir) + "/python3") }
        return out.filter { FileManager.default.isExecutableFile(atPath: $0) }
    }

    package static func installCommand(python: String, externallyManaged: Bool) -> String {
        externallyManaged
            ? "\(python) -m venv ~/.venvs/kore && ~/.venvs/kore/bin/python -m pip install jupyter_server ipykernel"
            : "\(python) -m pip install --user jupyter_server ipykernel"
    }

    static let probe = """
        import sys, sysconfig, os
        managed = os.path.exists(os.path.join(sysconfig.get_paths()['stdlib'], 'EXTERNALLY-MANAGED'))
        try:
            import jupyter_server, ipykernel
            print('ready', sys.executable, jupyter_server.__version__, ipykernel.__version__, sep='\\t')
        except Exception:
            print('missing', sys.executable, '%d.%d.%d' % sys.version_info[:3], int(managed), sep='\\t')
        """

    package static func availability() async -> JupyterAvailability {
        let env = await CLIExecutable.environment()
        var firstMissing: JupyterAvailability?
        for python in candidates(path: env["PATH"] ?? "") {
            guard let out = await run(python, ["-I", "-c", probe], environment: env, timeout: 10) else { continue }
            let f = out.trimmingCharacters(in: .whitespacesAndNewlines).split(separator: "\t").map(String.init)
            if f.count == 4, f[0] == "ready" { return .ready(python: f[1], jupyterServer: f[2], ipykernel: f[3]) }
            if f.count == 4, f[0] == "missing", firstMissing == nil {
                firstMissing = .missing(python: f[1], pythonVersion: f[2], installCommand: installCommand(python: f[1], externallyManaged: f[3] == "1"))
            }
        }
        return firstMissing ?? .noPython
    }

    package static func kernelSpecs(python: String, environment: [String: String]) async throws -> [KernelSpecInfo] {
        guard let out = await run(python, ["-m", "jupyter", "kernelspec", "list", "--json"], environment: environment, timeout: 20),
              let specs = (try? NotebookJSON.parse(Data(out.utf8)))?["kernelspecs"]?.object else {
            throw NotebookEngineError("Jupyter couldn't list its kernels.")
        }
        return parseSpecs(specs)
    }

    static func parseSpecs(_ specs: [String: NotebookJSON]) -> [KernelSpecInfo] {
        specs.compactMap { name, value -> KernelSpecInfo? in
            guard let spec = value["spec"]?.object else { return nil }
            return KernelSpecInfo(name: name, displayName: spec["display_name"]?.string ?? name,
                                  language: spec["language"]?.string ?? "", interpreter: spec["argv"]?.array?.first?.string)
        }.sorted { $0.name < $1.name }
    }

    package static func environments(near folder: URL?, home: URL = FileManager.default.homeDirectoryForCurrentUser) -> [String] {
        let files = FileManager.default
        var dirs: [URL] = []
        var f = folder
        while let d = f, d.path != "/", dirs.count < 12 {
            dirs += [d.appendingPathComponent(".venv"), d.appendingPathComponent("venv")]
            f = d.deletingLastPathComponent()
        }
        for root in [".venvs", "miniconda3/envs", "anaconda3/envs", "miniforge3/envs", ".conda/envs"] {
            let r = home.appendingPathComponent(root)
            for name in (try? files.contentsOfDirectory(atPath: r.path)) ?? [] { dirs.append(r.appendingPathComponent(name)) }
        }
        var seen = Set<String>()
        return dirs.map { $0.appendingPathComponent("bin/python").path }
            .filter { files.isExecutableFile(atPath: $0) && seen.insert(($0 as NSString).resolvingSymlinksInPath).inserted }
    }

    static func ipykernelPython(_ python: String) async -> String? {
        let out = await run(python, ["-I", "-c", "import ipykernel, sys; print('%d.%d' % sys.version_info[:2])"], environment: ProcessInfo.processInfo.environment, timeout: 10)
        return out?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
    }

    static func specName(_ python: String) -> String {
        let label = envLabel(python).lowercased().filter { $0.isLetter || $0.isNumber || $0 == "-" }
        var h: UInt64 = 1469598103934665603
        for b in python.utf8 { h = (h ^ UInt64(b)) &* 1099511628211 }
        return "kore-\(label.prefix(24))-\(String(h % 0xFFFFFF, radix: 16))"
    }

    static func envLabel(_ python: String) -> String {
        let env = URL(fileURLWithPath: python).deletingLastPathComponent().deletingLastPathComponent()
        return [".venv", "venv"].contains(env.lastPathComponent) ? env.deletingLastPathComponent().lastPathComponent : env.lastPathComponent
    }

    static func writeSpec(_ spec: KernelSpecInfo, home: URL) {
        guard let python = spec.interpreter else { return }
        let dir = home.appendingPathComponent("data/kernels/\(spec.name)")
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let json: NotebookJSON = .object([
            "argv": .array([python, "-m", "ipykernel_launcher", "-f", "{connection_file}"].map { .string($0) }),
            "display_name": .string(spec.displayName), "language": .string("python"),
            "metadata": .object(["debugger": .bool(true)]),
        ])
        try? Data(json.pythonJSON().utf8).write(to: dir.appendingPathComponent("kernel.json"), options: .atomic)
    }

    static func runShell(_ command: String, environment: [String: String], timeout: Double) async -> (Bool, String?) {
        await withCheckedContinuation { done in
            DispatchQueue.global(qos: .userInitiated).async {
                let p = Process()
                p.executableURL = URL(fileURLWithPath: "/bin/zsh")
                p.arguments = ["-c", command]
                p.environment = environment
                let out = Pipe()
                p.standardOutput = out
                p.standardError = out
                p.standardInput = FileHandle.nullDevice
                do { try p.run() } catch { done.resume(returning: (false, "\(error.localizedDescription)")); return }
                let killer = DispatchWorkItem { if p.isRunning { p.terminate() } }
                DispatchQueue.global().asyncAfter(deadline: .now() + timeout, execute: killer)
                let data = out.fileHandleForReading.readDataToEndOfFile()
                p.waitUntilExit()
                killer.cancel()
                let last = String(decoding: data, as: UTF8.self).split(separator: "\n").last { !$0.trimmingCharacters(in: .whitespaces).isEmpty }
                done.resume(returning: (p.terminationStatus == 0, last.map { String($0.suffix(200)) }))
            }
        }
    }

    static func run(_ executable: String, _ arguments: [String], environment: [String: String], timeout: Double) async -> String? {
        await withCheckedContinuation { done in
            DispatchQueue.global(qos: .userInitiated).async {
                let p = Process()
                p.executableURL = URL(fileURLWithPath: executable)
                p.arguments = arguments
                p.environment = environment
                let out = Pipe()
                p.standardOutput = out
                p.standardError = FileHandle.nullDevice
                p.standardInput = FileHandle.nullDevice
                do { try p.run() } catch { done.resume(returning: nil); return }
                let killer = DispatchWorkItem { if p.isRunning { p.terminate() } }
                DispatchQueue.global().asyncAfter(deadline: .now() + timeout, execute: killer)
                let data = out.fileHandleForReading.readDataToEndOfFile()
                p.waitUntilExit()
                killer.cancel()
                done.resume(returning: p.terminationStatus == 0 ? String(decoding: data, as: UTF8.self) : nil)
            }
        }
    }
}

extension String {
    fileprivate var nilIfEmpty: String? { isEmpty ? nil : self }
}

@MainActor
final class ServerLifetime {
    package var grace: Duration
    package private(set) var open = 0
    private let sleep: @Sendable (Duration) async throws -> Void
    private let stop: () async -> Void
    private var pending: Task<Void, Never>?

    package init(grace: Duration, sleep: @escaping @Sendable (Duration) async throws -> Void, stop: @escaping () async -> Void) {
        self.grace = grace
        self.sleep = sleep
        self.stop = stop
    }

    package var stopping: Bool { pending != nil }

    package func opened() {
        open += 1
        pending?.cancel()
        pending = nil
    }

    package func closed() {
        open = max(0, open - 1)
        guard open == 0 else { return }
        pending?.cancel()
        let grace = grace, sleep = sleep
        pending = Task { [weak self] in
            do { try await sleep(grace) } catch { return }
            guard let self, !Task.isCancelled, self.open == 0 else { return }
            self.pending = nil
            await self.stop()
        }
    }

    package func reset() {
        pending?.cancel()
        pending = nil
        open = 0
    }
}
#endif
