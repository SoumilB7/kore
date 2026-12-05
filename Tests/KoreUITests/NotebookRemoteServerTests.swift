import Darwin
import Foundation
import Testing

@testable import src

/// "Select another kernel… → Existing Jupyter server" (design §3a): Kore uses a server it didn't
/// start, by URL and token. On a fake server (a URLProtocol answering Jupyter's REST API): what
/// Kore asks it, that it lists its specs and kernels, ends only kernels it started, never shuts
/// the server down, and keeps the token in memory or a 0600 file. One live probe (gated) runs a
/// real `jupyter server` the test starts itself.
@Suite("Notebook remote server")
@MainActor
struct NotebookRemoteServerTests {
    func scratch() throws -> URL {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("kore-nb-remote-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    /// A JupyterEngine (Kore's own server never started) whose remotes talk to fake servers.
    func engine(_ dir: URL) -> JupyterEngine {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [FakeJupyterProtocol.self]
        return JupyterEngine(home: dir.appendingPathComponent("jupyter"),
                             remotes: JupyterRemotes(file: dir.appendingPathComponent("jupyter-servers.json"), configuration: config,
                                                     connectKernel: { _ in }))
    }

    @Test func pastedAddressesBecomeTheServersBaseAndToken() throws {
        func parse(_ s: String) -> String? { JupyterAddress.parse(s).map { "\($0.base.absoluteString) \($0.token ?? "-")" } }
        #expect(parse("http://127.0.0.1:8888/lab?token=abc123") == "http://127.0.0.1:8888/ abc123")
        #expect(parse("  localhost:8888  ") == "http://localhost:8888/ -")
        #expect(parse("https://hub.example.org/user/sb/lab/tree/work/a.ipynb?token=t#x") == "https://hub.example.org/user/sb/ t")
        #expect(parse("http://box:9999/tree?token=") == "http://box:9999/ -")
        #expect(parse("ftp://box/") == nil && parse("") == nil && parse("http://") == nil)
        #expect(JupyterAddress.label(URL(string: "https://hub.example.org/user/sb/")!) == "hub.example.org/user/sb")
    }

    @Test func aServerIsUsedOnlyWithItsToken() async throws {
        let dir = try scratch()
        defer { try? FileManager.default.removeItem(at: dir) }
        let fake = FakeJupyter(host: "tok-\(UUID().uuidString.prefix(8)).test", token: "s3cret")
        let engine = engine(dir)
        await #expect(throws: NotebookEngineError("The Jupyter server refused the token.")) {
            _ = try await engine.connect(server: "http://\(fake.host):8888", token: "wrong", remember: false)
        }
        await #expect(throws: NotebookEngineError("That Jupyter server needs its token.")) {
            _ = try await engine.connect(server: "http://\(fake.host):8888", token: nil, remember: false)
        }
        await #expect(throws: NotebookEngineError("That isn't a Jupyter server's address (http://host:8888).")) {
            _ = try await engine.connect(server: "ftp://\(fake.host)", token: nil, remember: false)
        }
        do {
            _ = try await engine.connect(server: "http://down-\(UUID().uuidString.prefix(6)).test:8888", token: "x", remember: false)
            Issue.record("connected to a server that isn't there")
        } catch {
            #expect("\(error)".hasPrefix("Kore can't reach down-"))
        }
        #expect(engine.knownServers().isEmpty)
        #expect(!FileManager.default.fileExists(atPath: dir.appendingPathComponent("jupyter-servers.json").path))
    }

    @Test func itListsTheServersKernelsAndEndsOnlyWhatKoreStarted() async throws {
        let dir = try scratch()
        defer { try? FileManager.default.removeItem(at: dir) }
        let fake = FakeJupyter(host: "own-\(UUID().uuidString.prefix(8)).test", token: "s3cret", basePath: "/user/sb/")
        let engine = engine(dir)
        let remote = try await engine.connect(server: "http://\(fake.host):8888/user/sb/lab?token=s3cret", token: nil, remember: false)
        #expect(remote.server?.absoluteString == "http://\(fake.host):8888/user/sb/")
        let again = try await engine.connect(server: "\(fake.host):8888/user/sb/", token: nil, remember: false)
        #expect(again === remote)
        guard case .ready(let label, "2.14.0", _) = await remote.availability() else { Issue.record("not ready"); return }
        #expect(label == "\(fake.host):8888/user/sb")
        #expect(try await remote.kernelSpecs().map(\.name) == ["ir", "python3"])
        let before = try await remote.runningKernels()
        #expect(before.map(\.id) == ["owner-k"] && before[0].notebookPath == "/analysis.ipynb")

        // A kernel Kore starts: its own session, a path no one else has; closing ends that session only.
        let mine = try await remote.open(notebook: URL(fileURLWithPath: "/Users/x/work/analysis.ipynb"), spec: "python3")
        let created = try #require(fake.sessionPaths.last)
        #expect(created.hasPrefix("kore-") && created.hasSuffix("/analysis.ipynb") && created != "analysis.ipynb")
        #expect(try await remote.runningKernels().count == 2)
        await remote.close(mine)

        // The owner's running kernel, joined: closing only disconnects.
        let joined = try await remote.open(notebook: URL(fileURLWithPath: "/Users/x/work/b.ipynb"), running: "owner-k")
        #expect(joined.spec.displayName == "Python 3 (ipykernel)")
        await remote.close(joined)
        await #expect(throws: NotebookEngineError("That kernel isn't running anymore.")) {
            _ = try await remote.open(notebook: URL(fileURLWithPath: "/b.ipynb"), running: "gone")
        }

        let writes = fake.log.filter { !$0.hasPrefix("GET ") }
        #expect(writes == ["POST api/sessions", "DELETE api/sessions/s1"])
        #expect(try await remote.runningKernels().map(\.id) == ["owner-k"])
        #expect(fake.log.allSatisfy { !$0.contains("shutdown") })
        await #expect(throws: NotebookEngineError.self) { try await remote.install() }
        #expect(await remote.otherKernels(near: nil, trusted: true).isEmpty)
        #expect(!engine.isServerRunning)  // Kore's own server never started
    }

    @Test func aRememberedTokenIsKeptOnlyInA0600File() async throws {
        let dir = try scratch()
        defer { try? FileManager.default.removeItem(at: dir) }
        let fake = FakeJupyter(host: "mem-\(UUID().uuidString.prefix(8)).test", token: "s3cret")
        let file = dir.appendingPathComponent("jupyter-servers.json")
        let first = engine(dir)
        let url = try #require(try await first.connect(server: "http://\(fake.host):8888/?token=s3cret", token: nil, remember: false).server)
        #expect(first.knownServers() == [url])
        #expect(!FileManager.default.fileExists(atPath: file.path))
        // In memory: the same launch reconnects without the token.
        _ = try await first.connect(server: "http://\(fake.host):8888", token: nil, remember: true)
        let mode = try #require(try FileManager.default.attributesOfItem(atPath: file.path)[.posixPermissions] as? Int)
        #expect(mode == 0o600)
        #expect(try String(contentsOf: file, encoding: .utf8).contains("s3cret"))
        // After a relaunch: offered again, and connects with the kept token.
        let second = engine(dir)
        #expect(second.knownServers() == [url])
        _ = try await second.connect(server: url.absoluteString, token: nil, remember: false)
        second.forget(server: url)
        #expect(second.knownServers().isEmpty && !FileManager.default.fileExists(atPath: file.path))
        let leftovers = try FileManager.default.contentsOfDirectory(atPath: dir.path).filter { $0.hasSuffix(".tmp") }
        #expect(leftovers.isEmpty)
    }

    @Test func theFakeEngineStandsInForStorylines() async throws {
        let mac = FakeNotebookEngine()
        let box = FakeNotebookEngine()
        box.server = URL(string: "http://box:8888/")
        mac.servers["box:8888"] = ("t", box)
        await #expect(throws: NotebookEngineError.self) { _ = try await mac.connect(server: "box:8888", token: "no", remember: false) }
        let remote = try await mac.connect(server: "box:8888", token: "t", remember: false)
        #expect(remote === box && mac.knownServers() == [URL(string: "http://box:8888/")!])
        let started = try await remote.open(notebook: URL(fileURLWithPath: "/a.ipynb"), spec: "python3")
        let joined = try await remote.open(notebook: URL(fileURLWithPath: "/b.ipynb"), running: started.id)
        await remote.close(joined)
        #expect(box.shutDown.isEmpty && joined.state.isLive)
        await remote.close(started)
        #expect(box.shutDown == [started.id])
    }

    @Test func atQuitKoreEndsOnlyItsOwnKernelsWithinASecond() async throws {
        let dir = try scratch()
        defer { try? FileManager.default.removeItem(at: dir) }
        let fake = FakeJupyter(host: "quit-\(UUID().uuidString.prefix(8)).test", token: "s3cret")
        let slow = FakeJupyter(host: "slow-\(UUID().uuidString.prefix(8)).test", token: "s3cret", delay: 5)
        let engine = engine(dir)
        let remote = try await engine.connect(server: "http://\(fake.host):8888", token: "s3cret", remember: false)
        let far = try await engine.connect(server: "http://\(slow.host):8888", token: "s3cret", remember: false)
        _ = try await remote.open(notebook: URL(fileURLWithPath: "/a.ipynb"), spec: "python3")
        _ = try await remote.open(notebook: URL(fileURLWithPath: "/b.ipynb"), spec: "python3")
        _ = try await remote.open(notebook: URL(fileURLWithPath: "/c.ipynb"), running: "owner-k")
        _ = try await far.open(notebook: URL(fileURLWithPath: "/d.ipynb"), spec: "python3")
        let start = Date()
        engine.terminate()
        let waited = Date().timeIntervalSince(start)
        #expect(waited < 1.5)
        #expect(fake.sessionIDs == ["owner-s"])  // Kore's two ended; the owner's session and kernel stay
        #expect(fake.log.filter { $0.hasPrefix("DELETE") }.sorted() == ["DELETE api/sessions/s1", "DELETE api/sessions/s2"])
        #expect(slow.log.contains("DELETE api/sessions/s1"))  // asked; it answers after Kore is gone
        #expect((fake.log + slow.log).allSatisfy { !$0.contains("shutdown") && !$0.contains("api/kernels/") })
    }

    @Test func theNextConnectEndsWhatAQuitKoreLeft() async throws {
        let dir = try scratch()
        defer { try? FileManager.default.removeItem(at: dir) }
        let fake = FakeJupyter(host: "left-\(UUID().uuidString.prefix(8)).test", token: "s3cret")
        fake.add(session: "left", path: "kore-0a1b2c3d/old.ipynb", connections: 0)    // a Kore that quit
        fake.add(session: "live", path: "kore-99aa88bb/new.ipynb", connections: 1)    // another Kore, still open
        fake.add(session: "mine", path: "kore-notes/plan.ipynb", connections: 0)      // the owner's folder
        fake.add(session: "idle", path: "work/kore-0a1b2c3d.ipynb", connections: 0)   // the owner's, idle
        _ = try await engine(dir).connect(server: "http://\(fake.host):8888", token: "s3cret", remember: false)
        #expect(fake.log.filter { $0.hasPrefix("DELETE") } == ["DELETE api/sessions/left"])
        #expect(fake.sessionIDs == ["owner-s", "live", "mine", "idle"])
        #expect(RemoteJupyterEngine.isKoreSession("kore-\(NotebookCell.newID())/x.ipynb"))
        #expect(!RemoteJupyterEngine.isKoreSession("kore-0A1B2C3D/x.ipynb") && !RemoteJupyterEngine.isKoreSession("kore-0a1b2c3d"))
    }

    // MARK: One live probe (KORE_LIVE_JUPYTER=1): a jupyter server this test starts, no model

    @Test(.enabled(if: ProcessInfo.processInfo.environment["KORE_LIVE_JUPYTER"] == "1"))
    func liveProbeAgainstAServerKoreDidntStart() async throws {
        guard case .ready(let python, _, _) = await JupyterLocator.availability() else { Issue.record("Jupyter isn't installed here"); return }
        let dir = try scratch()
        defer { try? FileManager.default.removeItem(at: dir) }
        for sub in ["root", "config", "runtime", "data"] {
            try FileManager.default.createDirectory(at: dir.appendingPathComponent(sub), withIntermediateDirectories: true)
        }
        try Data(JupyterServer.config(token: nil).utf8).write(to: dir.appendingPathComponent("config/jupyter_server_config.json"))
        let port = try #require(JupyterServer.freePort())
        let token = JupyterServer.randomToken()
        let p = Process()
        p.executableURL = URL(fileURLWithPath: python)
        p.arguments = ["-m", "jupyter_server", "--no-browser", "--ServerApp.ip=127.0.0.1", "--ServerApp.port=\(port)",
                       "--ServerApp.port_retries=0", "--ServerApp.root_dir=\(dir.appendingPathComponent("root").path)"]
        var env = ProcessInfo.processInfo.environment
        env["JUPYTER_CONFIG_DIR"] = dir.appendingPathComponent("config").path
        env["JUPYTER_RUNTIME_DIR"] = dir.appendingPathComponent("runtime").path
        env["JUPYTER_DATA_DIR"] = dir.appendingPathComponent("data").path  // nothing in ~/Library/Jupyter
        env["JUPYTER_TOKEN"] = token
        p.environment = env
        let log = dir.appendingPathComponent("server.log")
        FileManager.default.createFile(atPath: log.path, contents: nil)
        p.standardOutput = try FileHandle(forWritingTo: log)
        p.standardError = p.standardOutput
        try p.run()
        defer {
            p.terminate()
            p.waitUntilExit()
        }
        // The owner's side: their server, and a kernel they started.
        let theirs = JupyterAPI(base: URL(string: "http://127.0.0.1:\(port)/")!, token: token)
        var up = false
        for _ in 0..<300 where !up {
            up = (try? await theirs.call("GET", "api/status", timeout: 1)) != nil
            if !up { try await Task.sleep(for: .milliseconds(100)) }
        }
        try #require(up, "jupyter server didn't start: \((try? String(contentsOf: log, encoding: .utf8)) ?? "")")
        let ownerKernel = try #require(try await theirs.call("POST", "api/kernels", .object(["name": .string("python3")]))?["id"]?.string)

        let engine = JupyterEngine(home: dir.appendingPathComponent("kore"), remotes: JupyterRemotes(file: dir.appendingPathComponent("servers.json")))
        let remote = try await engine.connect(server: "http://127.0.0.1:\(port)/lab?token=\(token)", token: nil, remember: false)
        #expect(try await remote.kernelSpecs().contains { $0.name == "python3" })
        #expect(try await remote.runningKernels().contains { $0.id == ownerKernel })

        let mine = try await remote.open(notebook: URL(fileURLWithPath: "/nowhere/probe.ipynb"), spec: "python3")
        let runner = NotebookRunner(notebook: Notebook(cells: [.new(.code, source: "6 * 7")]))
        runner.attach(mine)
        runner.runAll()
        await settle(runner)
        guard case .result(_, let bundle, _)? = runner.cells[0].outputs.first else { Issue.record("no result: \(runner.cells[0].outputs)"); return }
        #expect(bundle.text("text/plain") == "42")
        await remote.close(mine)

        let joined = try await remote.open(notebook: URL(fileURLWithPath: "/nowhere/theirs.ipynb"), running: ownerKernel)
        let second = NotebookRunner(notebook: Notebook(cells: [.new(.code, source: "x = 5; x + 1")]))
        second.attach(joined)
        second.runAll()
        await settle(second)
        guard case .result(_, let b2, _)? = second.cells[0].outputs.first else { Issue.record("joined kernel ran nothing: \(second.cells[0].outputs)"); return }
        #expect(b2.text("text/plain") == "6")
        await remote.close(joined)

        // Their kernel and server are still there; Kore's kernel is gone; Kore started no server.
        var ids: [String] = []
        for _ in 0..<50 {
            ids = (try await theirs.call("GET", "api/kernels")?.array ?? []).compactMap { $0["id"]?.string }
            if !ids.contains(mine.id) { break }
            try await Task.sleep(for: .milliseconds(100))
        }
        #expect(ids == [ownerKernel])
        let status = try? await theirs.call("GET", "api/status")
        #expect(p.isRunning && status != nil)
        #expect(!engine.isServerRunning)

        // Kore quits with a kernel open there: it ends within about a second; theirs stays.
        let open = try await remote.open(notebook: URL(fileURLWithPath: "/nowhere/left.ipynb"), spec: "python3")
        let quit = Date()
        engine.terminate()
        #expect(Date().timeIntervalSince(quit) < 1.5)
        for _ in 0..<100 {
            ids = (try await theirs.call("GET", "api/kernels")?.array ?? []).compactMap { $0["id"]?.string }
            if !ids.contains(open.id) { break }
            try await Task.sleep(for: .milliseconds(100))
        }
        #expect(ids == [ownerKernel])
        try await theirs.call("DELETE", "api/kernels/\(ownerKernel)")
    }

    func settle(_ runner: NotebookRunner) async {
        for _ in 0..<3000 {
            if !runner.isRunning { return }
            try? await Task.sleep(for: .milliseconds(5))
        }
    }
}

/// A Jupyter server's REST API, answered in process: a kernel and session of the owner's, kernel
/// specs, sessions Kore makes. Each test uses its own host.
final class FakeJupyter: @unchecked Sendable {
    let host: String
    let token: String
    let basePath: String
    private let lock = NSLock()
    private var entries: [String] = []
    private var kernels: [(id: String, name: String, connections: Int)] = [("owner-k", "python3", 1)]
    private var sessions: [(id: String, path: String, kernel: String)] = [("owner-s", "analysis.ipynb", "owner-k")]
    private var created: [String] = []
    private var next = 0

    private static let lock = NSLock()
    nonisolated(unsafe) private static var servers: [String: FakeJupyter] = [:]

    /// Seconds a DELETE takes to answer (a slow server at quit).
    let delay: Double

    init(host: String, token: String, basePath: String = "/", delay: Double = 0) {
        self.host = host
        self.token = token
        self.basePath = basePath
        self.delay = delay
        Self.lock.withLock { Self.servers[host] = self }
    }

    /// A session already on the server (a Kore that quit, another Kore, the owner's), with how
    /// many clients its kernel has.
    func add(session id: String, path: String, connections: Int) {
        lock.withLock {
            kernels.append(("k-\(id)", "python3", connections))
            sessions.append((id, path, "k-\(id)"))
        }
    }

    var sessionIDs: [String] { lock.withLock { sessions.map(\.id) } }

    static func server(_ host: String) -> FakeJupyter? { lock.withLock { servers[host] } }
    var log: [String] { lock.withLock { entries } }
    var sessionPaths: [String] { lock.withLock { created } }

    func handle(_ r: URLRequest, body: Data?) -> (Int, NotebookJSON?) {
        lock.withLock {
            let method = r.httpMethod ?? "GET"
            guard let full = r.url?.path, full.hasPrefix(basePath) || full + "/" == basePath else { return (404, nil) }
            let path = String(full.dropFirst(basePath.count))
            entries.append("\(method) \(path)")
            if method == "GET", path == "api" { return (200, .object(["version": .string("2.14.0")])) }
            guard r.value(forHTTPHeaderField: "Authorization") == "token \(token)" else {
                return (403, .object(["message": .string("Forbidden")]))
            }
            switch (method, path) {
            case ("GET", "api/status"): return (200, .object(["kernels": .number("\(kernels.count)")]))
            case ("GET", "api/kernelspecs"):
                func spec(_ name: String, _ lang: String) -> NotebookJSON {
                    .object(["name": .string(name), "spec": .object(["display_name": .string(name == "python3" ? "Python 3 (ipykernel)" : "R"),
                                                                    "language": .string(lang), "argv": .array([.string("/srv/\(name)/bin/kernel")])])])
                }
                return (200, .object(["default": .string("python3"), "kernelspecs": .object(["python3": spec("python3", "python"), "ir": spec("ir", "R")])]))
            case ("GET", "api/kernels"):
                return (200, .array(kernels.map { .object(["id": .string($0.id), "name": .string($0.name), "execution_state": .string("idle"), "connections": .number("\($0.connections)"),
                                                           "last_activity": .string("2026-12-03T10:00:00.000000Z")]) }))
            case ("GET", "api/sessions"):
                return (200, .array(sessions.map { .object(["id": .string($0.id), "path": .string($0.path), "kernel": .object(["id": .string($0.kernel)])]) }))
            case ("POST", "api/sessions"):
                let json = body.flatMap { try? NotebookJSON.parse($0) }
                next += 1
                let s = (id: "s\(next)", path: json?["path"]?.string ?? "", kernel: "k\(next)")
                kernels.append((s.kernel, json?["kernel"]?["name"]?.string ?? "", 1))
                sessions.append(s)
                created.append(s.path)
                return (201, .object(["id": .string(s.id), "path": .string(s.path), "kernel": .object(["id": .string(s.kernel)])]))
            case ("DELETE", let p) where p.hasPrefix("api/sessions/"):
                let id = String(p.dropFirst("api/sessions/".count))
                guard let s = sessions.first(where: { $0.id == id }) else { return (404, nil) }
                sessions.removeAll { $0.id == id }
                kernels.removeAll { $0.id == s.kernel }
                return (204, nil)
            case ("DELETE", let p) where p.hasPrefix("api/kernels/"):
                let id = String(p.dropFirst("api/kernels/".count))
                kernels.removeAll { $0.id == id }
                return (204, nil)
            default: return (404, .object(["message": .string("Not Found")]))
            }
        }
    }
}

final class FakeJupyterProtocol: URLProtocol, @unchecked Sendable {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let url = request.url, let host = url.host, let server = FakeJupyter.server(host) else {
            client?.urlProtocol(self, didFailWithError: URLError(.cannotConnectToHost))
            return
        }
        let (code, json) = server.handle(request, body: request.httpBody ?? request.httpBodyStream.map(Self.read))
        let answer: @Sendable () -> Void = { [self] in
            let response = HTTPURLResponse(url: url, statusCode: code, httpVersion: "HTTP/1.1", headerFields: ["Content-Type": "application/json"])!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            if let json { client?.urlProtocol(self, didLoad: Data(json.pythonJSON().utf8)) }
            client?.urlProtocolDidFinishLoading(self)
        }
        if request.httpMethod == "DELETE", server.delay > 0 {
            DispatchQueue.global().asyncAfter(deadline: .now() + server.delay, execute: answer)
        } else {
            answer()
        }
    }

    override func stopLoading() {}

    private static func read(_ stream: InputStream) -> Data {
        stream.open()
        defer { stream.close() }
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 4096)
        while stream.hasBytesAvailable {
            let n = stream.read(&buffer, maxLength: buffer.count)
            if n <= 0 { break }
            data.append(buffer, count: n)
        }
        return data
    }
}
