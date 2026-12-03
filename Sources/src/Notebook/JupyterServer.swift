#if canImport(Darwin)  // Kore's notebooks run on the Mac; kore-host (Linux) has none
import Darwin
import Foundation
import KoreCore

/// The `jupyter server` process and its REST API. Started with Kore's own config and runtime
/// folders, extensions off (Kore needs only kernels and sessions), the notary in memory (Kore saves
/// notebooks itself), on 127.0.0.1 at a port Kore picked (`--port 0` is reported as 0), with a
/// random token. The token is in a 0600 config file only while the server starts, never in its
/// arguments. Its root is a folder of Kore's holding one link per open notebook's folder, so the
/// server sees those folders only and a kernel starts in its notebook's folder. It records
/// itself and its kernels in `home`, so a launch after a crash can stop what a SIGKILL left (a
/// kernel's own child processes outlive a killed server).
package final class JupyterServer: @unchecked Sendable {
    package let port: Int
    let token: String
    let home: URL
    /// The server's root: links to the open notebooks' folders (`sessionPath(for:)`).
    let root: URL
    private let process: Process
    private let child: ProcessChild?
    /// Its REST API and kernel channels.
    let api: JupyterAPI

    private init(port: Int, token: String, home: URL, process: Process) {
        self.port = port
        self.token = token
        self.home = home
        root = Self.root(home)
        self.process = process
        child = ProcessChild(process.processIdentifier)
        api = JupyterAPI(base: URL(string: "http://127.0.0.1:\(port)/")!, token: token)
    }

    package var pid: pid_t { process.processIdentifier }
    package var isAlive: Bool { child?.alive ?? process.isRunning }

    // MARK: Starting

    static func start(python: String, home: URL, environment: [String: String]) async throws -> JupyterServer {
        let files = FileManager.default
        for dir in ["config", "runtime"] { try files.createDirectory(at: home.appendingPathComponent(dir), withIntermediateDirectories: true) }
        // A fresh root each start: no links left from notebooks of an earlier run.
        let root = Self.root(home)
        // Each entry unlinked, never followed: they're links to the owner's folders.
        for name in (try? files.contentsOfDirectory(atPath: root.path)) ?? [] { unlink(root.appendingPathComponent(name).path) }
        try files.createDirectory(at: root, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let configFile = home.appendingPathComponent("config/jupyter_server_config.json")
        var lastError = "it didn't start"
        for _ in 0..<2 {  // a second port if another process took the first between pick and bind
            guard let port = freePort() else { throw NotebookEngineError("Kore found no free local port for Jupyter.") }
            let token = randomToken()
            try writePrivate(Data(config(token: token).utf8), to: configFile)
            // Read once at start: the token leaves the file once the server has it (or failed).
            defer { try? writePrivate(Data(config(token: nil).utf8), to: configFile) }
            let log = home.appendingPathComponent("server.log")
            files.createFile(atPath: log.path, contents: nil)
            let handle = try FileHandle(forWritingTo: log)
            let p = Process()
            let (exe, args) = Disclaim.wrap(python, ["-m", "jupyter_server", "--no-browser", "--ServerApp.ip=127.0.0.1",
                                                     "--ServerApp.port=\(port)", "--ServerApp.port_retries=0",
                                                     "--ServerApp.root_dir=\(root.path)"])
            p.executableURL = URL(fileURLWithPath: exe)
            p.arguments = args
            p.environment = environment
            p.standardOutput = handle
            p.standardError = handle
            p.standardInput = FileHandle.nullDevice
            try p.run()
            let server = JupyterServer(port: port, token: token, home: home, process: p)
            server.recordSelf()
            if try await server.waitReady(timeout: 60) { return server }
            lastError = Self.lastLine(of: log) ?? lastError
            server.terminate()
            if !lastError.localizedCaseInsensitiveContains("address already in use") { break }
        }
        throw NotebookEngineError("Jupyter's server didn't start: \(lastError)")
    }

    /// Server config in Kore's own config folder: only what kernels need, and the token while
    /// the server starts.
    static func config(token: String?) -> String {
        let identity = token.map { #", "IdentityProvider": {"token": "\#($0)"}"# } ?? ""
        return #"{"ServerApp": {"jpserver_extensions": {"jupyterlab": false, "notebook": false, "jupyter_lsp": false, "jupyter_server_terminals": false, "notebook_shim": false}, "terminals_enabled": false, "open_browser": false}, "ContentsManager": {"allow_hidden": true}, "NotebookNotary": {"db_file": ":memory:"}"#
            + identity + "}"
    }

    /// Written whole, 0600 from the first byte (created with that mode, then renamed over).
    static func writePrivate(_ data: Data, to file: URL) throws {
        let temp = file.deletingLastPathComponent().appendingPathComponent(".\(file.lastPathComponent).\(getpid()).tmp")
        unlink(temp.path)
        let fd = Darwin.open(temp.path, O_WRONLY | O_CREAT | O_EXCL, 0o600)
        guard fd >= 0 else { throw NotebookEngineError("Kore can't write Jupyter's config.") }
        let ok = data.withUnsafeBytes { Darwin.write(fd, $0.baseAddress, $0.count) } == data.count
        Darwin.close(fd)
        guard ok, rename(temp.path, file.path) == 0 else {
            unlink(temp.path)
            throw NotebookEngineError("Kore can't write Jupyter's config.")
        }
    }

    // MARK: The root

    static func root(_ home: URL) -> URL { home.appendingPathComponent("root", isDirectory: true) }

    /// The notebook's path on the server: `<link>/<name>`, where `<link>` in the root points at
    /// the notebook's folder (made here, kept while the server runs). The kernel starts in that
    /// folder; the server reaches no other folder than those linked.
    /// `restricted` (the folder isn't trusted, `FolderTrust`): the link points at Kore's scratch
    /// folder instead, so the kernel doesn't start in the folder (its `json.py` can't shadow
    /// the standard library's).
    func sessionPath(for notebook: URL, restricted: Bool = false) -> String {
        guard restricted else { return Self.sessionPath(for: notebook, root: root) }
        let scratch = Self.scratch(home)
        try? FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let path = Self.sessionPath(for: notebook, root: root, cwd: scratch.path)
        restrictedFolders[String(path.split(separator: "/")[0])] = notebook.deletingLastPathComponent().standardizedFileURL.path
        return path
    }
    static func sessionPath(for notebook: URL, root: URL, cwd: String? = nil) -> String {
        let folder = notebook.deletingLastPathComponent().standardizedFileURL.path
        let link = Self.linkName(folder) + (cwd == nil ? "" : "-r")
        let target = cwd ?? folder
        let at = root.appendingPathComponent(link).path
        if (try? FileManager.default.destinationOfSymbolicLink(atPath: at)) != target {
            unlink(at)
            symlink(target, at)
        }
        return link + "/" + notebook.lastPathComponent
    }

    /// Where a restricted folder's kernel starts: Kore's own, empty.
    static func scratch(_ home: URL) -> URL { home.appendingPathComponent("scratch", isDirectory: true) }
    /// Restricted links → their notebooks' folders (`notebookPath`).
    private var restrictedFolders: [String: String] = [:]

    /// A session's path back to the notebook's own path (`runningKernels`).
    func notebookPath(_ sessionPath: String) -> String? {
        let parts = sessionPath.split(separator: "/", maxSplits: 1).map(String.init)
        if parts.count == 2, let folder = restrictedFolders[parts[0]] { return folder + "/" + parts[1] }
        return Self.notebookPath(sessionPath, root: root)
    }
    static func notebookPath(_ sessionPath: String, root: URL) -> String? {
        let parts = sessionPath.split(separator: "/", maxSplits: 1).map(String.init)
        guard parts.count == 2, let folder = try? FileManager.default.destinationOfSymbolicLink(atPath: root.appendingPathComponent(parts[0]).path) else { return nil }
        return folder + "/" + parts[1]
    }

    /// The folder's name (letters, digits, `-_.` only, no leading dot) and a hash of its path.
    static func linkName(_ folder: String) -> String {
        let last = (folder as NSString).lastPathComponent
        let name = String(last.map { $0.isASCII && ($0.isLetter || $0.isNumber || "-_.".contains($0)) ? $0 : "_" }.drop { $0 == "." }.prefix(40))
        var hash: UInt64 = 0xcbf2_9ce4_8422_2325  // FNV-1a
        for b in folder.utf8 { hash = (hash ^ UInt64(b)) &* 0x100_0000_01b3 }
        return (name.isEmpty ? "folder" : name) + "-" + String(hash, radix: 16)
    }

    private func waitReady(timeout: Double) async throws -> Bool {
        let end = Date().addingTimeInterval(timeout)
        while Date() < end {
            guard isAlive else { return false }
            if (try? await api.call("GET", "api/status", timeout: 2)) != nil { return true }
            try await Task.sleep(for: .milliseconds(50))
        }
        return false
    }

    static func freePort() -> Int? {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { return nil }
        defer { close(fd) }
        var addr = sockaddr_in()
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_addr.s_addr = inet_addr("127.0.0.1")
        addr.sin_port = 0
        var len = socklen_t(MemoryLayout<sockaddr_in>.size)
        let bound = withUnsafeMutablePointer(to: &addr) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, len) } }
        guard bound == 0 else { return nil }
        let named = withUnsafeMutablePointer(to: &addr) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(fd, $0, &len) } }
        guard named == 0 else { return nil }
        return Int(UInt16(bigEndian: addr.sin_port))
    }

    static func randomToken() -> String {
        var bytes = [UInt8](repeating: 0, count: 24)
        arc4random_buf(&bytes, bytes.count)
        return bytes.map { String(format: "%02x", $0) }.joined()
    }

    private static func lastLine(of log: URL) -> String? {
        guard let text = try? String(contentsOf: log, encoding: .utf8) else { return nil }
        return text.split(separator: "\n").last { !$0.trimmingCharacters(in: .whitespaces).isEmpty }.map { String($0.suffix(200)) }
    }

    // MARK: Stopping

    /// Shuts down via the API (kernels first), then SIGTERM, then SIGKILL; then any kernel group left.
    func stop() async {
        await api.shutdownServer()
        for _ in 0..<50 where isAlive { try? await Task.sleep(for: .milliseconds(100)) }
        if isAlive { kill(pid, SIGTERM) }
        for _ in 0..<30 where isAlive { try? await Task.sleep(for: .milliseconds(100)) }
        if isAlive { kill(pid, SIGKILL) }
        Self.killKernelGroups(home: home)
        Self.forget(home: home)
    }

    /// SIGTERM and return: Jupyter shuts its kernels down itself (Kore is quitting).
    func terminate() {
        if isAlive { kill(pid, SIGTERM) }
    }

    // MARK: Crash safety

    private struct Record: Codable {
        var pid: Int32
        var started: Double
        var kernels: [KernelRecord]
    }
    private struct KernelRecord: Codable {
        var pid: Int32
        var started: Double
    }

    private static func recordURL(_ home: URL) -> URL { home.appendingPathComponent("server.json") }

    private func recordSelf() {
        let r = Record(pid: pid, started: Self.startTime(pid) ?? 0, kernels: [])
        try? JSONEncoder().encode(r).write(to: Self.recordURL(home), options: .atomic)
    }

    /// The server's kernel processes (its children), each the leader of its own process group.
    func recordKernels() {
        guard var r = (try? Data(contentsOf: Self.recordURL(home))).flatMap({ try? JSONDecoder().decode(Record.self, from: $0) }) else { return }
        r.kernels = Self.children(of: pid).map { KernelRecord(pid: $0, started: Self.startTime($0) ?? 0) }
        try? JSONEncoder().encode(r).write(to: Self.recordURL(home), options: .atomic)
    }

    /// At the first notebook after a launch: a server a crash left running is stopped, and the
    /// process groups of its kernels (their children outlive a SIGKILL'd server) are ended.
    static func sweep(home: URL) {
        guard let r = (try? Data(contentsOf: recordURL(home))).flatMap({ try? JSONDecoder().decode(Record.self, from: $0) }) else { return }
        if r.pid > 1, startTime(r.pid) == r.started, arguments(r.pid).contains(where: { $0.contains("jupyter_server") }) {
            kill(r.pid, SIGTERM)
            for _ in 0..<30 where startTime(r.pid) == r.started { usleep(100_000) }
            if startTime(r.pid) == r.started { kill(r.pid, SIGKILL) }
        }
        killKernelGroups(home: home)
        forget(home: home)
    }

    /// Each recorded kernel's process group: ended when the leader is still that kernel, or gone
    /// (a pid isn't reused while its group exists, so a leaderless group is the kernel's children).
    private static func killKernelGroups(home: URL) {
        guard let r = (try? Data(contentsOf: recordURL(home))).flatMap({ try? JSONDecoder().decode(Record.self, from: $0) }) else { return }
        for k in r.kernels where k.pid > 1 {
            let leader = startTime(k.pid)
            guard leader == nil || leader == k.started else { continue }  // the pid now belongs to another process
            if killpg(k.pid, SIGTERM) == 0 {
                usleep(200_000)
                killpg(k.pid, SIGKILL)
            }
        }
    }

    private static func forget(home: URL) {
        try? FileManager.default.removeItem(at: recordURL(home))
        // jupyter_server's own runtime files, stale after a kill.
        let runtime = home.appendingPathComponent("runtime")
        for name in (try? FileManager.default.contentsOfDirectory(atPath: runtime.path)) ?? []
        where name.hasPrefix("jpserver-") || name.hasPrefix("kernel-") {
            try? FileManager.default.removeItem(at: runtime.appendingPathComponent(name))
        }
    }

    static func startTime(_ pid: pid_t) -> Double? {
        var info = proc_bsdinfo()
        let size = Int32(MemoryLayout<proc_bsdinfo>.size)
        guard proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) == size, info.pbi_status != SZOMB else { return nil }
        return Double(info.pbi_start_tvsec) + Double(info.pbi_start_tvusec) / 1e6
    }

    static func children(of pid: pid_t) -> [pid_t] {
        var pids = [pid_t](repeating: 0, count: 256)
        let n = proc_listchildpids(pid, &pids, Int32(pids.count * MemoryLayout<pid_t>.size))
        return n > 0 ? Array(pids.prefix(Int(n))).filter { $0 > 0 } : []
    }

    /// A process's arguments (KERN_PROCARGS2), for telling Kore's server from anything else.
    static func arguments(_ pid: pid_t) -> [String] {
        var mib: [Int32] = [CTL_KERN, KERN_PROCARGS2, pid]
        var size = 0
        guard sysctl(&mib, 3, nil, &size, nil, 0) == 0, size > 4 else { return [] }
        var buffer = [UInt8](repeating: 0, count: size)
        guard sysctl(&mib, 3, &buffer, &size, nil, 0) == 0 else { return [] }
        let argc = Int(buffer.withUnsafeBytes { $0.load(as: Int32.self) })
        var parts = buffer[4..<size].split(separator: 0, omittingEmptySubsequences: true).map { String(decoding: $0, as: UTF8.self) }
        if !parts.isEmpty { parts.removeFirst() }  // the executable path
        return Array(parts.prefix(argc))
    }
}

extension ISO8601DateFormatter {
    nonisolated(unsafe) static let fractional: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return f
    }()
}
#endif
