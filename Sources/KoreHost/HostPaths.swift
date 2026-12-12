import Foundation

// XDG_RUNTIME_DIR is unset under su -, cron or ssh without a session: fall back to /run/user/<uid>.
package struct HostPaths: Sendable {
    package let config: URL
    package let state: URL
    package let runtime: URL
    package let runtimeProblem: String?

    package init(environment env: [String: String] = ProcessInfo.processInfo.environment, uid: UInt32 = getuid(), runUser: String = "/run/user") {
        let home = Self.home(env)
        func xdg(_ key: String) -> URL? { env[key].flatMap { $0.isEmpty ? nil : URL(fileURLWithPath: $0) } }
        #if os(macOS)
        let support = home.appendingPathComponent("Library/Application Support/kore-host")
        state = xdg("XDG_STATE_HOME")?.appendingPathComponent("kore-host") ?? support
        runtime = xdg("XDG_RUNTIME_DIR")?.appendingPathComponent("kore-host") ?? support
        runtimeProblem = nil
        #else
        state = (xdg("XDG_STATE_HOME") ?? home.appendingPathComponent(".local/state")).appendingPathComponent("kore-host")
        if Self.startsOnDemand(state) {
            (runtime, runtimeProblem) = (state.appendingPathComponent("run"), nil)
        } else {
            (runtime, runtimeProblem) = Self.runtimeFolder(xdg: env["XDG_RUNTIME_DIR"], uid: uid, runUser: runUser)
        }
        #endif
        config = (xdg("XDG_CONFIG_HOME") ?? home.appendingPathComponent(".config")).appendingPathComponent("kore-host/config.json")
    }

    private init(config: URL, state: URL, runtime: URL) {
        self.config = config
        self.state = state
        self.runtime = runtime
        runtimeProblem = nil
    }

    package var onDemand: HostPaths {
        #if os(macOS)
        self
        #else
        HostPaths(config: config, state: state, runtime: state.appendingPathComponent("run"))
        #endif
    }

    package var netState: URL { runtime.appendingPathComponent("net.state") }
    package var restarting: URL { runtime.appendingPathComponent("restarting") }
    var chatsState: URL { runtime.appendingPathComponent("chats.state") }
    var updateState: URL { state.appendingPathComponent("update.json") }

    var serviceKind: URL { Self.serviceKind(state) }
    static func serviceKind(_ state: URL) -> URL { state.appendingPathComponent("service") }

    static func startsOnDemand(_ state: URL) -> Bool {
        (try? String(contentsOf: serviceKind(state), encoding: .utf8))?.trimmingCharacters(in: .whitespacesAndNewlines) == "on-demand"
    }

    // On Linux NSHomeDirectory() reads the passwd entry, not $HOME; read $HOME first.
    package static func home(_ env: [String: String] = ProcessInfo.processInfo.environment) -> URL {
        if let home = env["HOME"], !home.isEmpty { return URL(fileURLWithPath: home) }
        return URL(fileURLWithPath: NSHomeDirectory())
    }

    static func runtimeFolder(xdg: String?, uid: UInt32, runUser: String) -> (URL, String?) {
        if let xdg, !xdg.isEmpty { return (URL(fileURLWithPath: xdg).appendingPathComponent("kore-host"), nil) }
        let fallback = runUser + "/\(uid)"
        var isDir: ObjCBool = false
        let there = FileManager.default.fileExists(atPath: fallback, isDirectory: &isDir) && isDir.boolValue
        let folder = URL(fileURLWithPath: fallback).appendingPathComponent("kore-host")
        return there
            ? (folder, nil)
            : (folder, "XDG_RUNTIME_DIR isn't set and \(fallback) isn't there: log in over ssh, or run `loginctl enable-linger`")
    }

    func needRuntime() throws {
        if let runtimeProblem { throw HostPathsError.noRuntime(runtimeProblem) }
    }

    package var grants: URL { state.appendingPathComponent("grants") }
    package var devices: URL { state.appendingPathComponent("devices") }
    package var identityKey: URL { state.appendingPathComponent("identity.key") }
    package var deviceId: URL { state.appendingPathComponent("device-id") }
    package var boxName: URL { state.appendingPathComponent("name.json") }
    var netJoined: URL { state.appendingPathComponent("net-joined") }
    var netJoinCode: URL { state.appendingPathComponent("net-join-code") }
    var usageLedger: URL { state.appendingPathComponent("usage/ledger.jsonl") }
    package var netSocket: URL { runtime.appendingPathComponent("net.sock") }
    package var chats: URL { state.appendingPathComponent("chats") }
    package var models: URL { state.appendingPathComponent("models.json") }
    package var socket: URL { runtime.appendingPathComponent("link.sock") }
    var agentSocket: URL { runtime.appendingPathComponent("agent.sock") }
    package var pid: URL { runtime.appendingPathComponent("kore-host.pid") }
    package var lock: URL { runtime.appendingPathComponent("run.lock") }

    package static func privateFolder(_ url: URL) throws {
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: url.path)
    }

    package static func endOnNewline(_ url: URL) {
        guard let handle = try? FileHandle(forUpdating: url) else { return }
        defer { try? handle.close() }
        guard let size = try? handle.seekToEnd(), size > 0 else { return }
        var at = size
        let chunk: UInt64 = 64 * 1024
        while at > 0 {
            let from = at > chunk ? at - chunk : 0
            try? handle.seek(toOffset: from)
            guard let data = try? handle.read(upToCount: Int(at - from)) else { return }
            if at == size, data.last == 0x0A { return }
            if let newline = data.lastIndex(of: 0x0A) {
                try? handle.truncate(atOffset: from + UInt64(newline - data.startIndex) + 1)
                return
            }
            at = from
        }
        try? handle.truncate(atOffset: 0)
    }

    static func privateFile(_ data: Data, to url: URL) throws {
        try privateFolder(url.deletingLastPathComponent())
        let temp = url.deletingLastPathComponent().appendingPathComponent(".\(url.lastPathComponent).\(getpid())")
        let fd = open(temp.path, O_WRONLY | O_CREAT | O_TRUNC | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw failed(url, errno) }
        var problem: Int32 = 0
        data.withUnsafeBytes { raw in
            var offset = 0
            while offset < raw.count {
                let written = write(fd, raw.baseAddress! + offset, raw.count - offset)
                if written < 0 {
                    if errno == EINTR { continue }
                    problem = errno
                    return
                }
                offset += written
            }
        }
        if problem == 0, fsync(fd) != 0 { problem = errno }
        close(fd)
        if problem == 0, rename(temp.path, url.path) != 0 { problem = errno }
        guard problem == 0 else {
            unlink(temp.path)
            throw failed(url, problem)
        }
    }

    private static func failed(_ url: URL, _ code: Int32) -> Error {
        HostJournal.writeFailed(url, code)
        return CocoaError(.fileWriteUnknown, userInfo: [NSFilePathErrorKey: url.path, NSUnderlyingErrorKey: POSIXError(POSIXErrorCode(rawValue: code) ?? .EIO)])
    }
}

enum HostPathsError: Error, CustomStringConvertible {
    case noRuntime(String)
    package var description: String {
        switch self {
        case .noRuntime(let why): "kore-host: \(why)"
        }
    }
}

package struct HostConfig: Codable, Sendable, Equatable {
    package var folders: [String]
    package var net: Bool?
    package var closed: [String]?
    package var unreadable: String?

    private enum CodingKeys: String, CodingKey { case folders, net, closed }

    package init(folders: [String] = [], net: Bool? = nil, closed: [String]? = nil, unreadable: String? = nil) {
        self.folders = folders
        self.net = net
        self.closed = closed
        self.unreadable = unreadable
    }

    package var netOn: Bool { net == true }

    package static func load(_ url: URL, home: String = HostPaths.home().path) -> HostConfig {
        guard let data = try? Data(contentsOf: url) else { return HostConfig() }
        let config: HostConfig
        do {
            config = try JSONDecoder().decode(HostConfig.self, from: data)
        } catch {
            let why = Self.reason(error)
            HostJournal.note("config unreadable", ["path": url.path, "reason": why])
            return HostConfig(unreadable: why)
        }
        var folders: [String] = []
        for folder in config.folders {
            guard let path = normalised(folder, home: home) else {
                HostJournal.note("config folder skipped", ["path": folder, "reason": "not an absolute path"])
                continue
            }
            if !folders.contains(path) { folders.append(path) }
        }
        let closed = (config.closed ?? []).compactMap { normalised($0, home: home) }.filter(folders.contains)
        return HostConfig(folders: folders, net: config.net, closed: closed.isEmpty ? nil : closed)
    }

    package static func normalised(_ path: String, home: String = HostPaths.home().path) -> String? {
        var path = path.trimmingCharacters(in: .whitespacesAndNewlines)
        if path == "~" {
            path = home
        } else if path.hasPrefix("~/") {
            path = home + path.dropFirst()
        }
        guard path.hasPrefix("/") else { return nil }
        return URL(fileURLWithPath: path).standardizedFileURL.path
    }

    package static func missing(_ folder: String) -> Bool {
        var isDir: ObjCBool = false
        return !(FileManager.default.fileExists(atPath: folder, isDirectory: &isDir) && isDir.boolValue)
    }

    package func save(_ url: URL) throws {
        if let unreadable { throw HostConfigError.unreadable(url.path, unreadable) }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        try HostPaths.privateFile(encoder.encode(self), to: url)
    }

    private static func reason(_ error: Error) -> String {
        guard let decoding = error as? DecodingError else { return "\(error)" }
        switch decoding {
        case .dataCorrupted(let context): return (context.underlyingError as NSError?)?.localizedDescription ?? context.debugDescription
        case .keyNotFound(let key, _): return "no \"\(key.stringValue)\""
        case .typeMismatch(_, let context), .valueNotFound(_, let context):
            let at = context.codingPath.map(\.stringValue).joined(separator: ".")
            return "\"\(at)\" is the wrong type"
        @unknown default: return "\(error)"
        }
    }
}

enum HostConfigError: Error, CustomStringConvertible {
    case unreadable(String, String)
    package var description: String {
        switch self {
        case .unreadable(let path, let why): "\(path) couldn't be read (\(why)): fix it, then restart kore-host"
        }
    }
}
