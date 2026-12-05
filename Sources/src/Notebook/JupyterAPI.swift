#if canImport(Darwin)  // Kore's notebooks run on the Mac; kore-host (Linux) has none
import Foundation

/// A Jupyter server's REST API and kernel channels: Kore's own server (`JupyterServer`) or one
/// the owner runs (`RemoteJupyterEngine`). `base` ends in "/" and keeps the server's base_url
/// path; the token goes in the Authorization header, never in a URL Kore logs.
package final class JupyterAPI: @unchecked Sendable {
    package let base: URL
    let token: String
    private let session: URLSession

    /// `configuration`: ephemeral (no cookies or cache on disk); tests add a fake server's URLProtocol.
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

    /// The server's jupyter_server version (`GET api`, which needs no token).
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

    /// A session for the notebook at `path` on the server; its kernel starts in that path's folder
    /// when the server has it (Kore's server: the link to the notebook's folder), else in the root.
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

    /// The kernel channels' WebSocket (ws:// for http, wss:// for https).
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

    /// Sends a request without waiting for it (Kore quitting); `done` runs when it's answered or fails.
    func fire(_ method: String, _ path: String, timeout: Double, done: @escaping @Sendable () -> Void) {
        session.dataTask(with: request(method, path, nil, timeout: timeout)) { _, _, _ in done() }.resume()
    }

    /// Ends the server (Kore's own only: `JupyterServer.stop`).
    func shutdownServer() async { _ = try? await call("POST", "api/shutdown", timeout: 5) }
}
#endif
