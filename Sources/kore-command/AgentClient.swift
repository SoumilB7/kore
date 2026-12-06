import AgentTools
import Darwin
import Foundation

/// One connection to Kore's agent channel (`z-docs/agent-protocol.md`): a hello, then commands,
/// one JSON object a line each way. Blocking; `kore` does one thing and exits.
final class AgentClient: AgentCalls {
    typealias Failure = AgentFailure

    typealias Object = [String: Any]

    private let fd: Int32
    private var buffer = Data()
    private var serial = 0
    private(set) var welcome: Object = [:]

    /// `~/Library/Application Support/Kore/agent/kore.sock` (`Kore Dev/…` in Kore Dev.app, as
    /// `KoreFolders` places it), or `KORE_AGENT_SOCKET`.
    static var socketPath: String {
        if let path = ProcessInfo.processInfo.environment["KORE_AGENT_SOCKET"], !path.isEmpty { return path }
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        return support.appendingPathComponent(folder(bundleID: appBundleID()) + "/agent/kore.sock").path
    }

    /// The app's support folder by its bundle: Kore Dev's own, else the owner's Kore's.
    static func folder(bundleID: String?) -> String { bundleID == "dev.kore.KoreDev" ? "Kore Dev" : "Kore" }

    /// The bundle identifier of the app this `kore` ships in (Contents/Helpers/kore), if any.
    private static func appBundleID() -> String? { app().flatMap { Bundle(url: $0)?.bundleIdentifier } }

    /// This binary, links resolved.
    private static func executable() -> URL? {
        var size = UInt32(MAXPATHLEN)
        var raw = [CChar](repeating: 0, count: Int(size))
        guard _NSGetExecutablePath(&raw, &size) == 0 else { return nil }
        return URL(fileURLWithPath: String(decoding: raw.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self)).resolvingSymlinksInPath()
    }

    /// The app this `kore` ships in: …/Kore.app for …/Kore.app/Contents/Helpers/kore.
    private static func app() -> URL? {
        guard let me = executable(), me.deletingLastPathComponent().lastPathComponent == "Helpers" else { return nil }
        return me.deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    }

    /// This Mac's services (`ServiceGrant`): `services/` beside the socket, as Kore.app keeps them.
    static var services: ServiceGrantStore {
        ServiceGrantStore(folder: URL(fileURLWithPath: socketPath).deletingLastPathComponent().appendingPathComponent("services", isDirectory: true))
    }

    /// Run in one of Kore's chats (its shell or its agent): it has the chat's pass.
    static var inChat: Bool { !(ProcessInfo.processInfo.environment["KORE_AGENT_PASS"] ?? "").isEmpty }

    /// Connects and says hello as the service `name`, with the pass its file holds.
    convenience init(service name: String) throws(Failure) {
        guard let grant = Self.services.load(name) else {
            throw .refused(code: "denied", message: "No service named \(name) on this Mac: kore allow \(name) --service makes one.")
        }
        try self.init(service: grant)
    }

    /// Connects and says hello with the chat's pass, if this runs under one of Kore's chats; as
    /// `service` with its pass.
    init(service: ServiceGrant? = nil) throws(Failure) {
        fd = socket(AF_UNIX, SOCK_STREAM, 0)
        // Before connecting: once Kore has closed it, this can't be set.
        var on: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        let bytes = Array(Self.socketPath.utf8)
        guard fd >= 0, bytes.count < MemoryLayout.size(ofValue: address.sun_path) else { throw .unreachable }
        withUnsafeMutableBytes(of: &address.sun_path) { raw in
            raw.copyBytes(from: bytes)
            raw[bytes.count] = 0
        }
        address.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
        let connected = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
        }
        guard connected == 0 else {
            Darwin.close(fd)
            throw .unreachable
        }
        timeout(10)
        // Before a chat's pass goes anywhere.
        switch Self.peer(fd) {
        case .kore: break
        case .other:
            Darwin.close(fd)
            throw .notKore
        case .gone:
            // Closed already: what it said on the way, if anything, and nothing said to it.
            try readTurnAway()
            throw .closed
        }
        var hello: Object = ["type": "hello", "proto": 1, "client": "kore"]
        if let service {
            hello["service"] = service.name
            hello["pass"] = service.secret
        } else if let pass = ProcessInfo.processInfo.environment["KORE_AGENT_PASS"], !pass.isEmpty {
            hello["pass"] = pass
        }
        do {
            try write(hello)
        } catch {
            try readTurnAway()
            throw .closed
        }
        let first = try next()
        if first["type"] as? String == "bye" { throw Self.refusal(first) }
        welcome = first
    }

    deinit { Darwin.close(fd) }

    /// A `bye` left on a connection closed at once. Only its code counts, and only a code Kore turns
    /// callers away with: the peer may not have been checked, so its words aren't repeated.
    private func readTurnAway() throws(Failure) {
        guard let raw = try nextRaw(), let line = (try? JSONSerialization.jsonObject(with: raw)) as? Object, line["type"] as? String == "bye" else { return }
        switch line["code"] as? String {
        case "rate_limited": throw .refused(code: "rate_limited", message: "Too many connections to Kore from this process, or at once.")
        case "mismatch": throw .refused(code: "mismatch", message: "Kore couldn't tell which process this is.")
        default: return
        }
    }

    private enum Peer { case kore, other, gone }

    /// Whether the process at the socket is the Kore this came with: Contents/MacOS/Kore beside
    /// Contents/Helpers/kore, or in a development build's folder, a host beside this binary.
    private static func peer(_ fd: Int32) -> Peer {
        var token = audit_token_t()
        var size = socklen_t(MemoryLayout<audit_token_t>.size)
        // SOL_LOCAL is 0 and LOCAL_PEERTOKEN 6 (sys/un.h); val[5] is the pid.
        guard getsockopt(fd, 0, 6, &token, &size) == 0 else { return .gone }
        var path = [CChar](repeating: 0, count: 4 * Int(MAXPATHLEN))
        guard proc_pidpath(pid_t(token.val.5), &path, UInt32(path.count)) > 0 else { return .other }
        let peer = URL(fileURLWithPath: String(decoding: path.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self)).resolvingSymlinksInPath().path
        return expectedServers().contains(peer) ? .kore : .other
    }

    private static func expectedServers() -> [String] {
        // The app's own binary: MacOS/Kore, or Kore Dev.app's MacOS/Kore Dev.
        if let app = app() {
            let binary = Bundle(url: app)?.executableURL ?? app.appendingPathComponent("Contents/MacOS/Kore")
            return [binary.resolvingSymlinksInPath().path]
        }
        guard let folder = executable()?.deletingLastPathComponent() else { return [] }
        return ["Kore", "kore-storylines"].map { folder.appendingPathComponent($0).resolvingSymlinksInPath().path }
    }

    /// How long a read waits (0: for ever).
    func timeout(_ seconds: Int) {
        var limit = timeval(tv_sec: seconds, tv_usec: 0)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &limit, socklen_t(MemoryLayout<timeval>.size))
    }

    /// The reports the last result carried (`AgentTools.reportLines`).
    private(set) var reports: [String] = []

    /// Runs a command; its `data`, or the refusal.
    @discardableResult
    func run(_ command: String, _ args: Object = [:]) throws(Failure) -> Object {
        serial += 1
        let id = String(serial)
        try write(["type": "cmd", "id": id, "cmd": command, "args": args])
        while true {
            let line = try next()
            switch line["type"] as? String {
            case "bye": throw Self.refusal(line)
            case "result" where line["id"] as? String == id:
                reports = AgentTools.reportLines(line)
                guard line["ok"] as? Bool == true else { throw Self.refusal(line) }
                return line["data"] as? Object ?? [:]
            default: continue
            }
        }
    }

    /// The next line Kore sends, parsed.
    func next() throws(Failure) -> Object {
        guard let raw = try nextRaw(), let object = (try? JSONSerialization.jsonObject(with: raw)) as? Object else { throw .closed }
        return object
    }

    /// The next line as it came (nil at the end).
    func nextRaw() throws(Failure) -> Data? {
        while true {
            if let end = buffer.firstIndex(of: 0x0A) {
                let line = buffer[buffer.startIndex..<end]
                buffer.removeSubrange(buffer.startIndex...end)
                return Data(line)
            }
            var chunk = [UInt8](repeating: 0, count: 64 * 1024)
            let n = read(fd, &chunk, chunk.count)
            if n < 0, errno == EINTR { continue }
            if n < 0, errno == EAGAIN || errno == EWOULDBLOCK { throw .timedOut }
            guard n > 0 else { return nil }
            buffer.append(contentsOf: chunk[0..<n])
        }
    }

    private func write(_ object: Object) throws(Failure) {
        guard var data = try? JSONSerialization.data(withJSONObject: object) else { throw .closed }
        data.append(0x0A)
        let sent = data.withUnsafeBytes { Darwin.write(fd, $0.baseAddress, $0.count) }
        guard sent == data.count else { throw .closed }
    }

    private static func refusal(_ line: Object) -> Failure {
        .refused(code: line["code"] as? String ?? "refused", message: line["message"] as? String ?? "Kore refused.")
    }
}
