import Foundation

// Apps launched from Finder or the Dock get a bare PATH; the login shell's PATH finds nvm/Homebrew CLIs.
public enum CLIExecutable {
    public struct Launch: Sendable {
        public let url: URL
        public let environment: [String: String]
    }

    public enum Failure: LocalizedError, CustomStringConvertible {
        case notFound(name: String, searched: [String])

        public var description: String {
            switch self {
            case .notFound(let name, let dirs):
                "\(name) CLI not found. Install it or set an explicit path. Searched: \(dirs.joined(separator: ":"))"
            }
        }

        public var errorDescription: String? {
            switch self {
            case .notFound(let name, _): "the \(name) CLI wasn't found (not installed, or being updated)"
            }
        }
    }

    public struct ExitedAtStart: LocalizedError, CustomStringConvertible {
        public let name: String
        public let status: Int32
        public let said: String?

        public init(name: String, status: Int32, output: String) {
            self.name = name
            self.status = status
            said = Self.firstError(output)
        }

        public var errorDescription: String? { "the \(name) CLI exited as it started" + (said.map { ": \($0)" } ?? "") }
        public var description: String { errorDescription ?? "" }

        static func firstError(_ output: String) -> String? {
            for raw in output.split(whereSeparator: \.isNewline) {
                let line = raw.replacingOccurrences(of: "\u{1B}\\[[0-9;]*[A-Za-z]", with: "", options: .regularExpression)
                    .trimmingCharacters(in: .whitespaces)
                guard !line.isEmpty else { continue }
                guard line.hasPrefix("{") || line.hasPrefix("[") else { return clip(line) }
                guard let json = try? JSONValue.parse(Data(line.utf8)) else { continue }
                let error = json["error"]
                let words = error?["message"]?.string ?? error?.string ?? (json["is_error"]?.bool == true ? json["result"]?.string : nil)
                    ?? (json["type"]?.string == "error" ? json["message"]?.string : nil)
                if let words, !words.isEmpty { return clip(words) }
            }
            return nil
        }

        private static func clip(_ text: String) -> String {
            let line = text.split(whereSeparator: \.isNewline).first.map(String.init) ?? text
            return line.count > 200 ? String(line.prefix(199)) + "…" : line
        }
    }

    package struct StandIn: Sendable {
        package var executable: URL?
        package var environment: [String: String]

        package init(executable: URL? = nil, environment: [String: String] = [:]) {
            self.executable = executable
            self.environment = environment
        }
    }

    package static let standIns = HostSetting<[String: StandIn]>([:])

    public static func resolve(_ name: String, override: URL? = nil) async throws -> Launch {
        let standIn = override == nil ? standIns.value[name] : nil
        let launch = try await locate(name, override: override ?? standIn?.executable)
        guard let standIn else {
            if override == nil { try CLIProfiles.repairForLaunch(name) }
            return Launch(url: launch.url, environment: launch.environment.merging(CLIProfiles.overrides(name)) { $1 })
        }
        return Launch(url: launch.url, environment: launch.environment.merging(standIn.environment) { $1 })
    }

    private static func locate(_ name: String, override: URL?) async throws -> Launch {
        if override == nil, CLILocator.known.contains(name) { return try await locateKnown(name) }
        if shellResult.value == nil, let cached = cachedEnvironment,
            let launch = find(name, override, in: cached, usualFolders: false)
        {
            return launch
        }
        let env = await environment()
        if let override { return Launch(url: override, environment: env) }
        if let launch = find(name, nil, in: env, usualFolders: true) { return launch }
        throw Failure.notFound(name: name, searched: searchPath(env, usualFolders: true))
    }

    package static let places = HostSetting<CLILocator.Places?>(nil)

    package static func look(in custom: CLILocator.Places?) {
        places.value = custom
        winners.set([:])
        checks.set([:])
    }

    private static let winners = Locked<[String: CLILocator.Candidate]>([:])
    private static let checks = Locked<[String: Task<Bool, Never>]>([:])

    private static func locateKnown(_ name: String) async throws -> Launch {
        if let won = winners.value[name], FileManager.default.isExecutableFile(atPath: won.url.path) {
            let env: [String: String]
            if let shell = shellResult.value { env = shell } else if won.source == "chosen" || won.source == "path", let cached = cachedEnvironment {
                env = cached
            } else { env = await environment() }
            return launch(won, env)
        }
        if places.value == nil, shellResult.value == nil, let cached = cachedEnvironment {
            let early = candidates(name, env: cached).filter { $0.source == "chosen" || $0.source == "path" }
            if let won = await firstAnswering(early, env: cached) { return launch(record(name, won), cached) }
        }
        let env = await environment()
        let list = candidates(name, env: env)
        if let won = await firstAnswering(list, env: env) { return launch(record(name, won), env) }
        log.write("cli-missing", ["cli": name, "tried": String(list.count)])
        throw Failure.notFound(name: name, searched: searchPath(env, usualFolders: true))
    }

    public static func located(_ name: String) async -> URL? {
        guard CLILocator.known.contains(name) else { return nil }
        return try? await locateKnown(name).url
    }

    private static func candidates(_ name: String, env: [String: String]) -> [CLILocator.Candidate] {
        if let custom = places.value { return CLILocator.candidates(name, in: custom) }
        let path = (env["PATH"] ?? "").split(separator: ":").map(String.init)
        return CLILocator.candidates(
            name, in: CLILocator.Places(home: FileManager.default.homeDirectoryForCurrentUser, path: path, chosen: chosen(name)))
    }

    private static func firstAnswering(_ list: [CLILocator.Candidate], env: [String: String]) async -> CLILocator.Candidate? {
        for candidate in list where await answers(candidate, env: env) { return candidate }
        return nil
    }

    private static func record(_ name: String, _ won: CLILocator.Candidate) -> CLILocator.Candidate {
        winners.withLock { $0[name] = won }
        log.write("cli-found", ["cli": name, "source": won.source])
        return won
    }

    private static func launch(_ won: CLILocator.Candidate, _ env: [String: String]) -> Launch {
        guard won.inBinFolder else { return Launch(url: won.url, environment: env) }
        var env = env
        let dir = won.url.deletingLastPathComponent().path
        let path = (env["PATH"] ?? "").split(separator: ":").map(String.init)
        if !path.contains(dir) { env["PATH"] = (path + [dir]).joined(separator: ":") }
        return Launch(url: won.url, environment: env)
    }

    private static func answers(_ candidate: CLILocator.Candidate, env: [String: String]) async -> Bool {
        let environment = launch(candidate, env).environment
        let url = candidate.url
        let check = checks.withLock { checks -> Task<Bool, Never> in
            if let running = checks[url.path] { return running }
            let task = Task.detached(priority: .userInitiated) {
                await withCheckedContinuation { done in
                    DispatchQueue.global(qos: .userInitiated).async { done.resume(returning: versionAnswers(url, environment: environment)) }
                }
            }
            checks[url.path] = task
            return task
        }
        let answered = await check.value
        // A CLI mid-update may fail --version until its new binary lands; never cache a miss for good.
        if !answered { checks.withLock { if $0[url.path] == check { $0[url.path] = nil } } }
        return answered
    }

    private static func versionAnswers(_ url: URL, environment: [String: String]) -> Bool {
        let process = Process()
        process.executableURL = url
        process.arguments = ["--version"]
        process.environment = environment
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        let ended = DispatchSemaphore(value: 0)
        process.terminationHandler = { _ in ended.signal() }
        do { try process.run() } catch { return false }
        let pid = process.processIdentifier
        ChildReaper.shared.watch(pid)
        defer { ChildReaper.shared.forget(pid) }
        guard ended.wait(timeout: .now() + 3) == .success else {
            kill(pid, SIGKILL)
            process.waitUntilExit()
            return false
        }
        return process.terminationReason == .exit && process.terminationStatus == 0
    }

    public static func chosen(_ name: String) -> URL? {
        UserDefaults.standard.string(forKey: chosenKey(name)).map { URL(fileURLWithPath: $0) }
    }

    public static func choose(_ name: String, _ url: URL?) {
        if let url { UserDefaults.standard.set(url.path, forKey: chosenKey(name)) } else {
            UserDefaults.standard.removeObject(forKey: chosenKey(name))
        }
        invalidate()
    }

    private static func chosenKey(_ name: String) -> String { "cliChosen." + name }

    public static func invalidate() {
        winners.set([:])
        checks.set([:])
        guard places.value == nil else { return }
        shellResult.set(nil)
        loading.set(Task.detached(priority: .userInitiated) { await readShell() })
    }

    private static let log = KoreLog.named("cli")

    public static func headless(_ arguments: [String]) -> Int32? {
        guard let flag = arguments.firstIndex(of: "--locate-cli") else { return nil }
        let name = arguments.indices.contains(flag + 1) ? arguments[flag + 1] : ""
        guard CLILocator.known.contains(name) else {
            FileHandle.standardError.write(Data("usage: --locate-cli claude|codex\n".utf8))
            return 2
        }
        let answer = Locked<URL?>(nil)
        let done = DispatchSemaphore(value: 0)
        Task.detached {
            answer.set(await located(name))
            done.signal()
        }
        done.wait()
        guard let url = answer.value else { return 1 }
        FileHandle.standardOutput.write(Data((url.path + "\n").utf8))
        return 0
    }

    private static func find(_ name: String, _ override: URL?, in env: [String: String], usualFolders: Bool) -> Launch? {
        if let override {
            return FileManager.default.isExecutableFile(atPath: override.path) ? Launch(url: override, environment: env) : nil
        }
        for dir in searchPath(env, usualFolders: usualFolders) {
            let path = (dir as NSString).appendingPathComponent(name)
            if FileManager.default.isExecutableFile(atPath: path) {
                return Launch(url: URL(fileURLWithPath: path), environment: env)
            }
        }
        return nil
    }

    private static func searchPath(_ env: [String: String], usualFolders: Bool) -> [String] {
        let path = (env["PATH"] ?? "").split(separator: ":").map(String.init)
        guard usualFolders else { return path }
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        return path + ["\(home)/.claude/local", "\(home)/.local/bin", "/opt/homebrew/bin", "/usr/local/bin"]
    }

    // Strip a platform's switch and keys together; Claude re-applies its settings' env itself after start.
    static let foreignAuthVariables = [
        "ANTHROPIC_API_KEY", "ANTHROPIC_AUTH_TOKEN", "ANTHROPIC_BASE_URL",
        "CLAUDE_CODE_OAUTH_TOKEN", "CLAUDE_CODE_OAUTH_REFRESH_TOKEN",
        "AWS_BEARER_TOKEN_BEDROCK", "ANTHROPIC_FOUNDRY_API_KEY", "ANTHROPIC_FOUNDRY_AUTH_TOKEN", "ANTHROPIC_AWS_API_KEY",
        "OPENAI_API_KEY", "OPENAI_BASE_URL", "CODEX_API_KEY", "CODEX_ACCESS_TOKEN",
    ]
    static let foreignAuthPrefix = "CLAUDE_CODE_USE_"

    static func isForeignAuth(_ name: String) -> Bool {
        name.hasPrefix(foreignAuthPrefix) || foreignAuthVariables.contains(name)
    }

    // Inherited from a parent claude session, these make each CLI join it and carry its messaging token.
    static let inheritedHostVariables = [
        "CLAUDE_CODE_ENTRYPOINT", "CLAUDECODE", "CLAUDE_CODE_CHILD_SESSION", "CLAUDE_CODE_SESSION_ATTENDED",
        "CLAUDE_CODE_SESSION_ID", "CLAUDE_CODE_EXECPATH", "CLAUDE_PID", "CLAUDE_EFFORT", "AI_AGENT",
    ]
    static let inheritedHostPrefix = "CLAUDE_CODE_MESSAGING_"
    static let inheritedHostGeneric = ["GIT_EDITOR", "COREPACK_ENABLE_AUTO_PIN"]

    public static func withoutHostSession(_ env: [String: String]) -> [String: String] {
        var env = env
        let hosted = env["CLAUDECODE"] != nil
        for name in env.keys
        where inheritedHostVariables.contains(name) || name.hasPrefix(inheritedHostPrefix) || (hosted && inheritedHostGeneric.contains(name))
            || KoreReach.isAgentCredential(name) {
            env[name] = nil
        }
        return env
    }

    public static func prepare() {
        let shell = loading.value
        Task.detached(priority: .utility) {
            _ = await shell.value
            for name in CLILocator.known.sorted() { _ = try? await locateKnown(name) }
        }
    }

    public static func environment() async -> [String: String] { await loading.value.value }

    private static let loading = Locked(Task.detached(priority: .userInitiated) { await readShell() })

    private static func readShell() async -> [String: String] {
        let env: [String: String]
        if let path = await loginShellPATH() {
            env = cleaned(path: path)
            UserDefaults.standard.set(path, forKey: cacheKey)
        } else {
            env = cachedEnvironment ?? cleaned(path: nil)
        }
        shellResult.set(env)
        return env
    }

    private static func cleaned(path: String?) -> [String: String] {
        var env = withoutHostSession(ProcessInfo.processInfo.environment)
        if let path { env["PATH"] = joined(path, env["PATH"]) }
        for name in env.keys where isForeignAuth(name) { env[name] = nil }
        for name in CLIProfiles.variables.values where env[name].map(CLIProfiles.isLoginFolder) == true { env[name] = nil }
        return env
    }

    package static func joined(_ first: String, _ rest: String?) -> String {
        var seen = Set<Substring>()
        let parts = (first.split(separator: ":") + (rest?.split(separator: ":") ?? [])).filter { !$0.isEmpty && seen.insert($0).inserted }
        return parts.joined(separator: ":")
    }

    private static let shellResult = Locked<[String: String]?>(nil)

    private static let cacheKey = Bundle.main.bundleURL.pathExtension == "app" ? "cliSearchPath" : "cliSearchPath.dev"
    private static let cachedEnvironment: [String: String]? = UserDefaults.standard.string(forKey: cacheKey)
        .map { cleaned(path: $0) }

    private static func loginShellPATH() async -> String? {
        let marker = "__KORE_PATH__"
        let shell = ProcessInfo.processInfo.environment["SHELL"] ?? "/bin/zsh"
        let process = Process()
        process.executableURL = URL(fileURLWithPath: shell)
        process.arguments = ["-ilc", "printf '\(marker)%s\(marker)' \"$PATH\""]
        let out = Pipe()
        process.standardOutput = out
        process.standardError = FileHandle.nullDevice
        process.standardInput = FileHandle.nullDevice
        let exited = ProcessExit()
        process.terminationHandler = { _ in exited.finish() }
        do { try process.run() } catch { return nil }

        let pid = process.processIdentifier
        ChildReaper.shared.watch(pid)
        let answer = PathAnswer(marker: marker)
        let killer = DispatchWorkItem {
            kill(-pid, SIGKILL)
            kill(pid, SIGKILL)
            answer.finish()
        }
        DispatchQueue.global().asyncAfter(deadline: .now() + (cachedEnvironment == nil ? 5 : 10), execute: killer)

        let reading = out.fileHandleForReading
        reading.readabilityHandler = { handle in
            guard let data = handle.readNow().chunk else { return }
            if data.isEmpty || answer.take(data) { answer.finish() }
        }
        await answer.wait()
        reading.readabilityHandler = nil
        killer.cancel()
        kill(-pid, SIGKILL)
        await exited.wait()
        ChildReaper.shared.forget(pid)
        let parts = answer.output.components(separatedBy: marker)
        guard parts.count >= 3, !parts[1].isEmpty else { return nil }
        return parts[1]
    }
}

class OnceSignal: @unchecked Sendable {
    let lock = NSLock()
    private var finished = false
    private var waiter: CheckedContinuation<Void, Never>?

    func finish() {
        let waiter = lock.withLock { () -> CheckedContinuation<Void, Never>? in
            guard !finished else { return nil }
            finished = true
            defer { self.waiter = nil }
            return self.waiter
        }
        waiter?.resume()
    }

    func wait() async {
        await withCheckedContinuation { continuation in
            let now = lock.withLock { () -> Bool in
                if finished { return true }
                waiter = continuation
                return false
            }
            if now { continuation.resume() }
        }
    }
}

final class ProcessExit: OnceSignal, @unchecked Sendable {}

private final class PathAnswer: OnceSignal, @unchecked Sendable {
    private let marker: String
    private var data = Data()

    init(marker: String) { self.marker = marker }

    var output: String { lock.withLock { String(decoding: data, as: UTF8.self) } }

    func take(_ chunk: Data) -> Bool {
        lock.withLock {
            data.append(chunk)
            return String(decoding: data, as: UTF8.self).components(separatedBy: marker).count >= 3
        }
    }
}

final class Locked<Value: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: Value

    init(_ value: Value) { stored = value }

    var value: Value { lock.withLock { stored } }

    func set(_ value: Value) { lock.withLock { stored = value } }

    func withLock<T>(_ body: (inout Value) -> T) -> T { lock.withLock { body(&stored) } }
}
