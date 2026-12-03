#if canImport(Darwin)  // Kore's notebooks run on the Mac; kore-host (Linux) has none
import Darwin
import Foundation
import KoreCore

/// A Jupyter server Kore didn't start (one the owner runs, here or on another machine), chosen
/// with "Select another kernel… → Existing Jupyter server" (design §3a). Kore lists its kernel
/// specs and running kernels, starts kernels in sessions of its own, and joins running ones. It
/// never shuts the server down; closing a notebook ends only a kernel Kore started there.
@MainActor
package final class RemoteJupyterEngine: NotebookEngine {
    package let server: URL?
    let api: JupyterAPI
    private let version: String
    private weak var remotes: JupyterRemotes?
    /// Opens a kernel's channels and waits for it (the real socket; tests skip it).
    private let connectKernel: @MainActor (JupyterKernel) async throws -> Void
    private var sessions: [ObjectIdentifier: (kernel: JupyterKernel, sessionID: String?)] = [:]

    init(api: JupyterAPI, version: String, remotes: JupyterRemotes?,
         connectKernel: @escaping @MainActor (JupyterKernel) async throws -> Void = { try await $0.connect() }) {
        server = api.base
        self.api = api
        self.version = version
        self.remotes = remotes
        self.connectKernel = connectKernel
    }

    /// The server's address without scheme noise, for "python" in the picker's status line.
    private var label: String { JupyterAddress.label(api.base) }

    package func availability() async -> JupyterAvailability { .ready(python: label, jupyterServer: version, ipykernel: "") }
    package func kernelSpecs() async throws -> [KernelSpecInfo] { try await api.kernelSpecs() }
    package func runningKernels() async throws -> [RunningKernelInfo] { try await api.runningKernels() }

    /// A kernel in a session of Kore's own, under a path no one else uses ("kore-<id>/<name>"), so
    /// it never lands in the owner's session for a same-named notebook, and closing it can't end
    /// theirs. Its folder doesn't exist there, so the kernel starts in the server's root.
    package func open(notebook path: URL, spec: String) async throws -> any KernelSession {
        let sessionPath = "kore-\(NotebookCell.newID())/\(path.lastPathComponent)"
        let (sessionID, kernelID) = try await api.createSession(path: sessionPath, kernel: spec)
        let specs = (try? await api.kernelSpecs()) ?? []
        let info = specs.first { $0.name == spec } ?? KernelSpecInfo(name: spec, displayName: spec, language: "")
        let kernel = JupyterKernel(id: kernelID, spec: info, api: api)
        sessions[ObjectIdentifier(kernel)] = (kernel, sessionID)
        do { try await connectKernel(kernel) } catch {
            await close(kernel)
            throw error
        }
        return kernel
    }

    package func open(notebook path: URL, running kernelID: String) async throws -> any KernelSession {
        guard let info = try await api.runningKernels().first(where: { $0.id == kernelID }) else {
            throw NotebookEngineError("That kernel isn't running anymore.")
        }
        let specs = (try? await api.kernelSpecs()) ?? []
        let spec = specs.first { $0.name == info.specName } ?? KernelSpecInfo(name: info.specName, displayName: info.specName, language: "")
        let kernel = JupyterKernel(id: kernelID, spec: spec, api: api, owned: false)
        sessions[ObjectIdentifier(kernel)] = (kernel, nil)
        do { try await connectKernel(kernel) } catch {
            await close(kernel)
            throw error
        }
        return kernel
    }

    /// Ends Kore's session (and so its kernel); a joined kernel only loses this connection. The
    /// server itself is never shut down.
    package func close(_ session: any KernelSession) async {
        guard let entry = sessions.removeValue(forKey: ObjectIdentifier(session)) else { return }
        entry.kernel.disconnect()
        if let id = entry.sessionID { try? await api.deleteSession(id) }
    }

    /// Kore is quitting: ends the sessions Kore started here (never a joined kernel), each
    /// request in `group`, which the caller waits on for a bounded time.
    func endKoreSessions(_ group: DispatchGroup) {
        for (_, entry) in sessions {
            entry.kernel.disconnect()
            guard let id = entry.sessionID else { continue }
            group.enter()
            api.fire("DELETE", "api/sessions/\(id)", timeout: 1) { group.leave() }
        }
        sessions = [:]
    }

    /// Sessions a Kore that has quit left here: Kore's own path ("kore-<id>/…") and a kernel
    /// nothing is connected to. A live Kore's (connected) and the owner's are never touched.
    func endLeftovers() async {
        guard let list = try? await api.call("GET", "api/sessions", timeout: 10)?.array,
              let kernels = try? await api.call("GET", "api/kernels", timeout: 10)?.array else { return }
        let connections = kernels.reduce(into: [String: Int]()) { out, k in
            if let id = k["id"]?.string, let n = k["connections"]?.int { out[id] = n }
        }
        for s in list {
            guard let id = s["id"]?.string, let path = s["path"]?.string, Self.isKoreSession(path),
                  let kernel = s["kernel"]?["id"]?.string, connections[kernel] == 0 else { continue }
            try? await api.deleteSession(id)
        }
    }

    /// Whether a session path is one Kore makes: "kore-" and 8 hex digits, then the file.
    static func isKoreSession(_ path: String) -> Bool {
        let first = path.split(separator: "/", maxSplits: 1).first.map(String.init) ?? ""
        guard first.hasPrefix("kore-"), path.count > first.count + 1 else { return false }
        let id = first.dropFirst(5)
        return id.count == 8 && id.allSatisfy { $0.isHexDigit && !$0.isUppercase }
    }

    package func install() async throws {
        throw NotebookEngineError("That server's Python is its own: install packages where it runs.")
    }

    package func otherKernels(near folder: URL?, trusted: Bool) async -> [KernelSpecInfo] { [] }

    package func connect(server address: String, token: String?, remember: Bool) async throws -> any NotebookEngine {
        guard let remotes else { throw NotebookEngineError("Kore's notebook engine isn't ready.") }
        return try await remotes.connect(address, token: token, remember: remember)
    }

    package func knownServers() -> [URL] { remotes?.known() ?? [] }
    package func forget(server: URL) { remotes?.forget(server) }
}

/// What the owner typed or pasted for a server: `host:8888`, `http://host:8888/base/`, or the
/// link Jupyter prints (`http://127.0.0.1:8888/lab?token=…`).
package enum JupyterAddress {
    /// The server's base URL (ending in "/", keeping a base_url path) and the link's token.
    package static func parse(_ text: String) -> (base: URL, token: String?)? {
        var t = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !t.isEmpty else { return nil }
        if !t.contains("://") { t = "http://" + t }
        guard var c = URLComponents(string: t), let scheme = c.scheme?.lowercased(), scheme == "http" || scheme == "https",
              let host = c.host, !host.isEmpty else { return nil }
        let token = c.queryItems?.first { $0.name == "token" }?.value.flatMap { $0.isEmpty ? nil : $0 }
        // The page part of a Jupyter link isn't the server's base.
        var parts = c.path.split(separator: "/").map(String.init)
        if let i = parts.firstIndex(where: { ["lab", "tree", "notebooks", "doc", "edit", "api", "login", "voila"].contains($0) }) {
            parts = Array(parts[..<i])
        }
        c.scheme = scheme
        c.path = "/" + parts.map { $0 + "/" }.joined()
        c.query = nil
        c.fragment = nil
        c.user = nil
        c.password = nil
        guard let base = c.url else { return nil }
        return (base, token)
    }

    /// `host:port/base` for labels.
    package static func label(_ base: URL) -> String {
        var s = base.host ?? base.absoluteString
        if let port = base.port { s += ":\(port)" }
        let path = base.path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        return path.isEmpty ? s : s + "/" + path
    }

    /// The key a server is kept under: its base URL as text.
    static func key(_ base: URL) -> String { base.absoluteString }

    /// The one line to show before connecting over plain http to a host that isn't this Mac or
    /// on the tailnet (100.64.0.0/10, fd7a:115c:a1e0::/48, `*.ts.net`); nil for https and those.
    /// A name is looked up (each address it has must be local or tailnet).
    package static func plainWarning(_ address: String) async -> String? {
        guard let (base, _) = parse(address), base.scheme == "http", let host = base.host,
              !isPrivate(host: host, addresses: []) else { return nil }
        let addresses = await Task.detached(priority: .userInitiated) { resolve(host) }.value
        return isPrivate(host: host, addresses: addresses) ? nil
            : "Plain http to \(label(base)): its token and your code cross the network unencrypted."
    }

    /// Whether `host` (and the addresses it has) is this Mac or on the tailnet.
    static func isPrivate(host: String, addresses: [[UInt8]]) -> Bool {
        let h = host.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "[]."))
        if h == "localhost" || h.hasSuffix(".localhost") || h.hasSuffix(".ts.net") { return true }
        return !addresses.isEmpty && addresses.allSatisfy { a in
            if a.count == 4 { return a[0] == 127 || (a[0] == 100 && a[1] & 0xC0 == 64) }
            if a.count == 16 {
                if a == Array(repeating: 0, count: 15) + [1] { return true }
                if Array(a.prefix(12)) == Array(repeating: 0, count: 10) + [0xFF, 0xFF] { return isPrivate(host: "", addresses: [Array(a.suffix(4))]) }
                return Array(a.prefix(6)) == [0xFD, 0x7A, 0x11, 0x5C, 0xA1, 0xE0]
            }
            return false
        }
    }

    /// The host's addresses: an address as written, else the names' lookup ([] when it fails).
    static func resolve(_ host: String) -> [[UInt8]] {
        let h = host.trimmingCharacters(in: CharacterSet(charactersIn: "[]"))
        var v4 = in_addr(), v6 = in6_addr()
        if inet_pton(AF_INET, h, &v4) == 1 { return [withUnsafeBytes(of: &v4) { Array($0) }] }
        if inet_pton(AF_INET6, h, &v6) == 1 { return [withUnsafeBytes(of: &v6) { Array($0) }] }
        var hints = addrinfo()
        hints.ai_socktype = SOCK_STREAM
        var list: UnsafeMutablePointer<addrinfo>?
        guard getaddrinfo(h, nil, &hints, &list) == 0 else { return [] }
        defer { freeaddrinfo(list) }
        var out: [[UInt8]] = []
        var cur = list
        while let ai = cur?.pointee {
            if ai.ai_family == AF_INET, let sa = ai.ai_addr {
                out.append(sa.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { p in withUnsafeBytes(of: p.pointee.sin_addr) { Array($0) } })
            } else if ai.ai_family == AF_INET6, let sa = ai.ai_addr {
                out.append(sa.withMemoryRebound(to: sockaddr_in6.self, capacity: 1) { p in withUnsafeBytes(of: p.pointee.sin6_addr) { Array($0) } })
            }
            cur = ai.ai_next
        }
        return out
    }
}

/// The existing servers the owner connected: one engine per server, tokens in memory, and the
/// remembered ones in a 0600 file (`Application Support/Kore/jupyter-servers.json`). No Keychain.
@MainActor
package final class JupyterRemotes {
    private let file: URL
    private let configuration: URLSessionConfiguration
    private let connectKernel: @MainActor (JupyterKernel) async throws -> Void
    private var engines: [String: RemoteJupyterEngine] = [:]
    /// Engines a new token replaced: their kernels still end at quit.
    private var retired: [RemoteJupyterEngine] = []
    private var tokens: [String: String] = [:]
    /// Connected this launch, in order.
    private var recent: [URL] = []

    /// `file`: where remembered servers are kept. `configuration` and `connectKernel`: tests'
    /// fake server.
    package init(file: URL = KoreFolders.support.appendingPathComponent("jupyter-servers.json"),
                 configuration: URLSessionConfiguration = .ephemeral,
                 connectKernel: @escaping @MainActor (JupyterKernel) async throws -> Void = { try await $0.connect() }) {
        self.file = file
        self.configuration = configuration
        self.connectKernel = connectKernel
    }

    package func connect(_ address: String, token given: String?, remember: Bool) async throws -> RemoteJupyterEngine {
        guard let (base, linkToken) = JupyterAddress.parse(address) else {
            throw NotebookEngineError("That isn't a Jupyter server's address (http://host:8888).")
        }
        let key = JupyterAddress.key(base)
        let token = [given, linkToken, tokens[key], remembered()[key]].compactMap { $0 }.first { !$0.isEmpty } ?? ""
        if let engine = engines[key], engine.api.token == token {
            if remember { keep(key, token) }
            return engine
        }
        let api = JupyterAPI(base: base, token: token, configuration: configuration)
        let version: String
        do { version = try await api.version() } catch is NotebookEngineError {
            throw NotebookEngineError("\(JupyterAddress.label(base)) doesn't answer as a Jupyter server.")
        } catch {
            throw NotebookEngineError("Kore can't reach \(JupyterAddress.label(base)): \(error.localizedDescription)")
        }
        // api/status needs the token: this is the check that Kore may use the server.
        do { try await api.call("GET", "api/status", timeout: 10) } catch let e as NotebookEngineError {
            throw token.isEmpty && e.description.contains("refused") ? NotebookEngineError("That Jupyter server needs its token.") : e
        }
        let engine = RemoteJupyterEngine(api: api, version: version, remotes: self, connectKernel: connectKernel)
        if let old = engines[key] { retired.append(old) }
        engines[key] = engine
        await engine.endLeftovers()
        tokens[key] = token
        recent.removeAll { $0 == base }
        recent.insert(base, at: 0)
        if remember { keep(key, token) }
        return engine
    }

    /// Kore is quitting: the kernels Kore started on these servers end (its sessions only, all
    /// at once), and the main thread waits at most `seconds`. Any left are ended at the next
    /// connect (`endLeftovers`).
    package func endKoreSessions(within seconds: Double = 1) {
        let group = DispatchGroup()
        for engine in Array(engines.values) + retired { engine.endKoreSessions(group) }
        _ = group.wait(timeout: .now() + seconds)
    }

    package func known() -> [URL] {
        let saved = remembered().keys.sorted().compactMap(URL.init(string:))
        return recent + saved.filter { !recent.contains($0) }
    }

    package func forget(_ server: URL) {
        let key = JupyterAddress.key(server)
        engines[key] = nil
        tokens[key] = nil
        recent.removeAll { $0 == server }
        var saved = remembered()
        guard saved.removeValue(forKey: key) != nil else { return }
        save(saved)
    }

    private func keep(_ key: String, _ token: String) {
        var saved = remembered()
        guard saved[key] != token else { return }
        saved[key] = token
        save(saved)
    }

    /// Remembered servers: base URL → token.
    private func remembered() -> [String: String] {
        guard let data = try? Data(contentsOf: file) else { return [:] }
        return (try? JSONDecoder().decode([String: String].self, from: data)) ?? [:]
    }

    /// Written whole, 0600 from the first byte (created with that mode, then renamed over).
    private func save(_ saved: [String: String]) {
        let fm = FileManager.default
        if saved.isEmpty { try? fm.removeItem(at: file); return }
        try? fm.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        guard let data = try? JSONEncoder().encode(saved) else { return }
        let temp = file.deletingLastPathComponent().appendingPathComponent(".\(file.lastPathComponent).\(getpid()).tmp")
        unlink(temp.path)
        let fd = Darwin.open(temp.path, O_WRONLY | O_CREAT | O_EXCL, 0o600)
        guard fd >= 0 else { return }
        let ok = data.withUnsafeBytes { Darwin.write(fd, $0.baseAddress, $0.count) } == data.count
        Darwin.close(fd)
        if ok { rename(temp.path, file.path) } else { unlink(temp.path) }
    }
}
#endif
