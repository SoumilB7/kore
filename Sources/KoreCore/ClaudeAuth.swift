import Foundation

public enum ClaudeAuth {
    public struct Status: Sendable, Equatable {
        public let loggedIn: Bool
        public let authMethod: String?
        public let apiKeySource: String?
        public let apiProvider: String?
        public let forcedLoginMethod: String?
        public let email: String?
        public let orgName: String?
        public let subscriptionType: String?

        public init(_ json: JSONValue) {
            loggedIn = json["loggedIn"]?.bool ?? false
            authMethod = json["authMethod"]?.string
            apiKeySource = json["apiKeySource"]?.string
            apiProvider = json["apiProvider"]?.string
            forcedLoginMethod = json["forcedLoginMethod"]?.string
            email = json["email"]?.string
            orgName = json["orgName"]?.string
            subscriptionType = json["subscriptionType"]?.string
        }
    }

    public static func status(executable: URL? = nil) async throws -> Status {
        Status(try await statusReply(executable: executable))
    }

    public static func statusReply(executable: URL? = nil) async throws -> JSONValue {
        let run = try await run(["auth", "status", "--json"], executable: executable)
        return try JSONValue.parse(run.out)
    }

    public static func configFile(environment: [String: String] = CLIProfiles.environment) -> URL {
        if let dir = environment["CLAUDE_CONFIG_DIR"], !dir.isEmpty {
            return URL(fileURLWithPath: dir, isDirectory: true).appendingPathComponent(".claude.json")
        }
        return FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".claude.json")
    }

    // The CLI rewrites .claude.json often; only a change to oauthAccount means the login changed.
    public static func accountStamp(_ config: Data) -> String? {
        guard let json = try? JSONValue.parse(config) else { return nil }
        guard let account = json["oauthAccount"], account != .null else { return "" }
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        return (try? encoder.encode(account)).map { String(decoding: $0, as: UTF8.self) } ?? ""
    }

    // `claude auth logout` is global: it signs Terminal and VS Code out too and revokes the tokens.
    public static func logout(executable: URL? = nil) async throws {
        let run = try await run(["auth", "logout"], executable: executable)
        guard run.status != 0 else { return }
        throw Failure.said(logoutReason(String(decoding: run.err, as: UTF8.self)) ?? "claude exited \(run.status)")
    }

    static func logoutReason(_ stderr: String) -> String? {
        let lines = stderr.split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        if let failed = lines.first(where: { $0.hasPrefix("Logout failed:") }) {
            let reason = failed.dropFirst("Logout failed:".count).trimmingCharacters(in: .whitespaces)
            return reason.isEmpty ? nil : reason
        }
        return lines.first
    }

    public enum Failure: LocalizedError {
        case said(String)

        public var errorDescription: String? {
            switch self {
            case .said(let words): words
            }
        }
    }

    public static func version(executable: URL? = nil) async throws -> String {
        let run = try await run(["--version"], executable: executable)
        let text = String(decoding: run.out, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        guard run.status == 0, let version = text.split(separator: " ").first, version.first?.isNumber == true else {
            throw Failure.said(String(decoding: run.err, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines))
        }
        return String(version)
    }

    private static func run(_ arguments: [String], executable: URL?) async throws -> (out: Data, err: Data, status: Int32) {
        let launch = try await CLIExecutable.resolve("claude", override: executable)
        return try await Task.detached {
            let process = Process()
            process.executableURL = launch.url
            process.arguments = arguments
            process.environment = launch.environment
            let out = Pipe(), err = Pipe()
            process.standardOutput = out
            process.standardError = err
            process.standardInput = FileHandle.nullDevice
            try process.run()
            let pid = process.processIdentifier
            ChildReaper.shared.watch(pid)
            let killer = DispatchWorkItem {
                kill(-pid, SIGKILL)
                kill(pid, SIGKILL)
            }
            DispatchQueue.global().asyncAfter(deadline: .now() + .seconds(30), execute: killer)
            // Drain stdout and stderr concurrently; a full stderr pipe stalls the CLI.
            let errors = Task.detached { err.fileHandleForReading.readAll().data }
            let output = out.fileHandleForReading.readAll().data
            let said = await errors.value
            process.waitUntilExit()
            killer.cancel()
            ChildReaper.shared.forget(pid)
            return (output, said, process.terminationStatus)
        }.value
    }

    public actor Login {
        private let session: ClaudeSession
        private var authorizationURLs: [URL] = []
        public private(set) var manualURL: URL?

        public static func start(executable: URL? = nil) async throws -> Login {
            Login(
                session: try await ClaudeSession.start(
                    .init(cwd: FileManager.default.homeDirectoryForCurrentUser, thinkingSummaries: false, executable: executable)))
        }

        private init(session: ClaudeSession) { self.session = session }

        public func begin(_ fields: [String: JSONValue]) async throws -> URL {
            let reply = try await session.authenticate(fields)
            guard let url = ClaudeAuth.automaticURL(reply) else { throw Failure.said("Claude Code sent no sign-in page.") }
            manualURL = reply["manualUrl"]?.string.flatMap(URL.init(string:)).flatMap {
                ["https", "http"].contains($0.scheme?.lowercased() ?? "") && $0.host != nil ? $0 : nil
            }
            authorizationURLs = [manualURL, url].compactMap { $0 }
            return url
        }

        public func wait() async throws -> JSONValue {
            try await session.waitForSignIn()["account"] ?? .null
        }

        public func submit(_ input: String) async throws {
            guard let first = authorizationURLs.first else { throw LoginCallback.Failure.unavailable }
            let code: LoginCallback.Code
            do {
                code = try LoginCallback.code(input, authorizationURL: first)
            } catch {
                guard let alternate = authorizationURLs.dropFirst().compactMap({ try? LoginCallback.code(input, authorizationURL: $0) }).first else {
                    throw error
                }
                code = alternate
            }
            try await session.submitSignIn(code)
        }

        public func cancel() async { await session.close() }
    }

    public final class SSOLogin: @unchecked Sendable {
        private let process = Process()
        private let lock = NSLock()
        private var out = ""
        private var err = ""
        private var page: CheckedContinuation<URL, any Error>?
        private var found: URL?
        private var ended: Int32?
        private var waiting: CheckedContinuation<Int32, Never>?
        private let input = Pipe()

        public static func start(executable: URL? = nil) async throws -> (SSOLogin, URL) {
            let launch = try await CLIExecutable.resolve("claude", override: executable)
            let login = SSOLogin()
            let url = try await login.run(launch)
            return (login, url)
        }

        private func run(_ launch: CLIExecutable.Launch) async throws -> URL {
            // The CLI can exit between the check and the write; SIGPIPE must be ignored.
            signal(SIGPIPE, SIG_IGN)
            process.executableURL = launch.url
            process.arguments = ["auth", "login", "--sso"]
            process.environment = launch.environment.merging(["FORCE_HYPERLINK": "0"]) { $1 }
            process.currentDirectoryURL = FileManager.default.homeDirectoryForCurrentUser
            let stdout = Pipe(), stderr = Pipe()
            process.standardOutput = stdout
            process.standardError = stderr
            process.standardInput = input
            input.fileHandleForWriting.noSigPipe()
            stdout.fileHandleForReading.readabilityHandler = { [weak self] handle in
                guard let data = handle.readNow().chunk else { return }
                if data.isEmpty { handle.readabilityHandler = nil } else { self?.said(data, error: false) }
            }
            stderr.fileHandleForReading.readabilityHandler = { [weak self] handle in
                guard let data = handle.readNow().chunk else { return }
                if data.isEmpty { handle.readabilityHandler = nil } else { self?.said(data, error: true) }
            }
            process.terminationHandler = { [weak self] process in self?.exited(process.terminationStatus) }
            return try await withCheckedThrowingContinuation { continuation in
                lock.withLock { page = continuation }
                do {
                    try process.run()
                    ChildReaper.shared.watch(process.processIdentifier)
                } catch {
                    lock.withLock { page = nil }
                    continuation.resume(throwing: error)
                }
            }
        }

        private func said(_ data: Data, error: Bool) {
            let text = String(decoding: data, as: UTF8.self)
            let resume: (CheckedContinuation<URL, any Error>, URL)? = lock.withLock {
                if error {
                    err += text
                    return nil
                }
                out += text
                guard found == nil, let url = ClaudeAuth.visitURL(out), let page else { return nil }
                found = url
                self.page = nil
                return (page, url)
            }
            if let (page, url) = resume { page.resume(returning: url) }
        }

        private func exited(_ status: Int32) {
            ChildReaper.shared.forget(process.processIdentifier)
            let (page, waiter, reason): (CheckedContinuation<URL, any Error>?, CheckedContinuation<Int32, Never>?, String?) = lock.withLock {
                ended = status
                defer { (self.page, waiting) = (nil, nil) }
                return (self.page, waiting, ClaudeAuth.loginReason(err))
            }
            page?.resume(throwing: Failure.said(reason ?? "Claude Code exited \(status)."))
            waiter?.resume(returning: status)
        }

        public func wait() async throws {
            let status: Int32 = await withCheckedContinuation { continuation in
                let done: Int32? = lock.withLock {
                    if let ended { return ended }
                    waiting = continuation
                    return nil
                }
                if let done { continuation.resume(returning: done) }
            }
            guard status != 0 else { return }
            let reason = lock.withLock { ClaudeAuth.loginReason(err) }
            throw Failure.said(reason ?? "Claude Code exited \(status).")
        }

        public func submit(_ input: String) throws {
            guard let url = lock.withLock({ found }), process.isRunning else { throw LoginCallback.Failure.unavailable }
            let code = try LoginCallback.code(input, authorizationURL: url)
            try self.input.fileHandleForWriting.write(contentsOf: Data("\(code.authorizationCode)#\(code.state)\n".utf8))
        }

        public func cancel() {
            if process.isRunning { process.terminate() }
        }
    }

    static func visitURL(_ output: String) -> URL? {
        for line in output.components(separatedBy: "\n").dropLast() {
            guard let range = line.range(of: "visit:") else { continue }
            let rest = String(line[range.upperBound...])
            let plain = rest.replacingOccurrences(of: "\u{1B}\\]8;[^;]*;[^\u{07}\u{1B}]*(\u{07}|\u{1B}\\\\)", with: " ", options: .regularExpression)
            for word in plain.split(whereSeparator: { $0 == " " || $0 == "\t" || $0 == "\r" }) {
                guard let url = URL(string: String(word)), let scheme = url.scheme?.lowercased(), scheme == "https" || scheme == "http",
                    url.host() != nil
                else { continue }
                return url
            }
        }
        return nil
    }

    static func loginReason(_ stderr: String) -> String? {
        let lines = stderr.split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        if let failed = lines.first(where: { $0.hasPrefix("Login failed:") }) {
            let reason = failed.dropFirst("Login failed:".count).trimmingCharacters(in: .whitespaces)
            return reason.isEmpty ? nil : reason
        }
        return lines.first
    }

    static func automaticURL(_ reply: JSONValue) -> URL? {
        guard let text = reply["automaticUrl"]?.string, let url = URL(string: text), let scheme = url.scheme?.lowercased(),
            scheme == "https" || scheme == "http"
        else { return nil }
        return url
    }
}
