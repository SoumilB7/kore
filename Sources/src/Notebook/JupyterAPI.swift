#if canImport(Darwin)
import Foundation

// Send the Jupyter token in the Authorization header, never in a URL that could be logged.
final class JupyterAPI: @unchecked Sendable {
    package let base: URL
    let token: String
    private let session: URLSession

    package init(base: URL, token: String, configuration: URLSessionConfiguration = .ephemeral) {
        self.base = base.absoluteString.hasSuffix("/") ? base : base.appendingPathComponent("")
        self.token = token
        session = URLSession(configuration: configuration)
    }

    private func request(_ method: String, _ path: String, _ body: NotebookJSON?, timeout: Double) -> URLRequest {
        var r = URLRequest(url: base.appendingPathComponent(path), timeoutInterval: timeout)
        r.httpMethod = method
        if !token.isEmpty { r.setValue("token \(token)", forHTTPHeaderField: "Authorization") }
        if let body { r.httpBody = Data(body.pythonJSON().utf8); r.setValue("application/json", forHTTPHeaderField: "Content-Type") }
        return r
    }

    @discardableResult
    func call(_ method: String, _ path: String, _ body: NotebookJSON? = nil, timeout: Double = 30) async throws -> NotebookJSON? {
        let (data, response) = try await session.data(for: request(method, path, body, timeout: timeout))
        let code = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard (200..<300).contains(code) else {
            if code == 401 || code == 403 { throw NotebookEngineError("The Jupyter server refused the token.") }
            let message = (try? NotebookJSON.parse(data))?["message"]?.string ?? HTTPURLResponse.localizedString(forStatusCode: code)
            throw NotebookEngineError("Jupyter said: \(message)")
        }
        return data.isEmpty ? nil : try? NotebookJSON.parse(data)
    }

    func version() async throws -> String {
        try await call("GET", "api", timeout: 10)?["version"]?.string ?? "?"
    }

    func kernelSpecs() async throws -> [KernelSpecInfo] {
        JupyterLocator.parseSpecs(try await call("GET", "api/kernelspecs")?["kernelspecs"]?.object ?? [:])
    }

    func runningKernels() async throws -> [RunningKernelInfo] {
        let sessions = try await call("GET", "api/sessions")?.array ?? []
        let paths = sessions.reduce(into: [String: String]()) { out, s in
            if let k = s["kernel"]?["id"]?.string, let p = s["path"]?.string { out[k] = "/" + p }
        }
        return (try await call("GET", "api/kernels")?.array ?? []).compactMap { k in
            guard let id = k["id"]?.string else { return nil }
            let state: KernelState = switch k["execution_state"]?.string {
            case "busy": .busy
            case "starting": .starting
            case "dead": .dead(nil)
            default: .idle
            }
            let last = k["last_activity"]?.string.flatMap { ISO8601DateFormatter.fractional.date(from: $0) }
            return RunningKernelInfo(id: id, specName: k["name"]?.string ?? "", notebookPath: paths[id], state: state, lastActivity: last)
        }
    }

    func createSession(path: String, kernel: String) async throws -> (session: String, kernel: String) {
        let relative = String(path.drop { $0 == "/" })
        let s = try await call("POST", "api/sessions", .object([
            "path": .string(relative), "name": .string((path as NSString).lastPathComponent), "type": .string("notebook"),
            "kernel": .object(["name": .string(kernel)]),
        ]), timeout: 90)
        guard let sid = s?["id"]?.string, let kid = s?["kernel"]?["id"]?.string else { throw NotebookEngineError("Jupyter didn't start a kernel.") }
        return (sid, kid)
    }

    func deleteSession(_ id: String) async throws { try await call("DELETE", "api/sessions/\(id)") }
    func deleteKernel(_ id: String) async throws { try await call("DELETE", "api/kernels/\(id)") }
    func interrupt(_ kernel: String) async throws { try await call("POST", "api/kernels/\(kernel)/interrupt") }
    func restart(_ kernel: String) async throws { try await call("POST", "api/kernels/\(kernel)/restart", timeout: 90) }

    func channels(_ kernel: String, session clientSession: String) -> URLSessionWebSocketTask {
        var c = URLComponents(url: base.appendingPathComponent("api/kernels/\(kernel)/channels"), resolvingAgainstBaseURL: false)!
        c.scheme = c.scheme == "https" ? "wss" : "ws"
        c.queryItems = [URLQueryItem(name: "session_id", value: clientSession)]
        var r = URLRequest(url: c.url!)
        if !token.isEmpty { r.setValue("token \(token)", forHTTPHeaderField: "Authorization") }
        let task = session.webSocketTask(with: r)
        task.maximumMessageSize = 256 << 20
        return task
    }

    func fire(_ method: String, _ path: String, timeout: Double, done: @escaping @Sendable () -> Void) {
        session.dataTask(with: request(method, path, nil, timeout: timeout)) { _, _, _ in done() }.resume()
    }

    func shutdownServer() async { _ = try? await call("POST", "api/shutdown", timeout: 5) }
}
#endif
