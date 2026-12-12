import Foundation
#if canImport(SQLite3)
import SQLite3
#endif

// Claude keys its login by CLAUDE_CONFIG_DIR (a Keychain item on macOS); Codex keeps it in auth.json.
public enum CLIProfiles {
    public struct Profile: Codable, Hashable, Sendable, Identifiable {
        public let id: String
        public var email: String?
        public var workspace: String?

        public init(id: String, email: String?, workspace: String?) { (self.id, self.email, self.workspace) = (id, email, workspace) }
    }

    struct Saved: Codable {
        var active: [String: String] = [:]
        var added: [String: [Profile]] = [:]
        var mainEmail: [String: String] = [:]
        var mainWorkspace: [String: String]?
        var moves: [String: [String: String]]?
        var moved: [String: [String: String]]?
    }

    static let variables = ["claude": "CLAUDE_CONFIG_DIR", "codex": "CODEX_HOME"]
    static let own: [String: Set<String>] = [
        "claude": [".claude.json", ".claude.json.lock", ".credentials.json", "backups", "config.json", "mcp-needs-auth-cache.json", "statsig"],
        "codex": ["auth.json", "installation_id", "ipc", "log", "models_cache.json", "sqlite", "tmp", ".tmp"],
    ]

    package static let root = HostSetting<URL?>(nil)
    package static let mains = HostSetting<[String: URL]>([:])
    package static let moving = HostSetting<Set<String>>([])

    public struct Moving: Error, CustomStringConvertible {
        public var description: String { "This login is moving to another device. It's back once the move ends." }
    }

    package static func reload() { state.set(nil) }

    static var directory: URL {
        if let root = root.value { return root }
        return KoreFolders.support.appendingPathComponent("accounts")
    }

    private static let state = Locked<Saved?>(nil)

    private static var saved: Saved {
        if let saved = state.value { return saved }
        var read = (try? Data(contentsOf: directory.appendingPathComponent("accounts.json")))
            .flatMap { try? JSONDecoder().decode(Saved.self, from: $0) } ?? Saved()
        if let old = read.moved {
            read.moves = backed(old, read)
            read.moved = nil
            write(read)
        }
        state.set(read)
        return read
    }

    private static func write(_ value: Saved) {
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        if let data = try? JSONEncoder().encode(value) {
            try? data.write(to: directory.appendingPathComponent("accounts.json"), options: .atomic)
        }
    }

    private struct Owed: Decodable {
        var box: String
        var cli: String
        var login: String
        var pending: [String: [String: String]]
    }

    private static func backed(_ old: [String: [String: String]], _ saved: Saved) -> [String: [String: String]]? {
        let file = directory.deletingLastPathComponent().appendingPathComponent("login-moves.json")
        let owed = ((try? Data(contentsOf: file)).flatMap { try? JSONDecoder().decode([Owed].self, from: $0) } ?? [])
            .filter { $0.pending["commitImport"] != nil }
        var kept: [String: [String: String]] = [:]
        for (cli, marks) in old {
            for (email, box) in marks {
                let ids = (saved.mainEmail[cli]?.lowercased() == email ? ["main"] : [])
                    + (saved.added[cli] ?? []).filter { $0.email?.lowercased() == email }.map(\.id)
                if owed.contains(where: { $0.cli == cli && $0.box == box && ids.contains($0.login) }) { kept[cli, default: [:]][email] = box }
            }
        }
        return kept.isEmpty ? nil : kept
    }

    private static func change(_ edit: (inout Saved) -> Void) {
        var value = saved
        edit(&value)
        state.set(value)
        write(value)
    }

    public static func supports(_ cli: String) -> Bool { variables[cli] != nil }

    public static func added(_ cli: String) -> [Profile] { saved.added[cli] ?? [] }
    public static func active(_ cli: String) -> String? { saved.active[cli] }
    public static func mainEmail(_ cli: String) -> String? { saved.mainEmail[cli] }
    public static func mainWorkspace(_ cli: String) -> String? { saved.mainWorkspace?[cli] }

    public static func movedTo(_ cli: String, email: String?) -> String? {
        guard let email = email?.lowercased(), !email.isEmpty else { return nil }
        return saved.moves?[cli]?[email]
    }

    @discardableResult
    public static func noteGone(_ cli: String, box: String, signedIn emails: Set<String>) -> Bool {
        let now = Set(emails.map { $0.lowercased() })
        var marks = saved.moves?[cli] ?? [:]
        for (email, on) in marks where on == box && !now.contains(email) { marks[email] = nil }
        guard marks != saved.moves?[cli] ?? [:] else { return false }
        change {
            var moves = $0.moves ?? [:]
            moves[cli] = marks.isEmpty ? nil : marks
            $0.moves = moves.isEmpty ? nil : moves
        }
        return true
    }

    public static func markMoved(_ cli: String, email: String?, box: String) {
        guard let email = email?.lowercased(), !email.isEmpty else { return }
        change {
            var moves = $0.moves ?? [:]
            moves[cli, default: [:]][email] = box
            $0.moves = moves
        }
    }

    @discardableResult
    public static func noteBack(_ cli: String, email: String?) -> Bool {
        guard let email = email?.lowercased(), saved.moves?[cli]?[email] != nil else { return false }
        change { $0.moves?[cli]?[email] = nil }
        return true
    }

    public static func mainFolder(_ cli: String, environment: [String: String] = ProcessInfo.processInfo.environment) -> URL {
        if let main = mains.value[cli] { return main }
        if let name = variables[cli], let dir = environment[name], !dir.isEmpty, !isLoginFolder(dir) {
            return URL(fileURLWithPath: dir, isDirectory: true)
        }
        return FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(cli == "codex" ? ".codex" : ".claude", isDirectory: true)
    }

    static func isLoginFolder(_ path: String) -> Bool {
        let root = directory.standardizedFileURL.path
        let dir = URL(fileURLWithPath: path).standardizedFileURL.path
        return dir == root || dir.hasPrefix(root + "/")
    }

    public static func folder(_ cli: String, _ id: String) -> URL {
        directory.appendingPathComponent(cli).appendingPathComponent(id, isDirectory: true)
    }

    public struct Pin: Sendable {
        public let cli: String
        public let id: String?
        public let folder: URL?
        public init(cli: String, id: String?) { (self.cli, self.id, folder) = (cli, id, nil) }
        public init(cli: String, folder: URL) { (self.cli, id, self.folder) = (cli, nil, folder) }
    }

    @TaskLocal public static var pinned: Pin?

    public static func overrides(_ cli: String) -> [String: String] {
        guard let name = variables[cli] else { return [:] }
        if let pin = pinned, pin.cli == cli {
            if let dir = pin.folder { return [name: dir.path] }
            return pin.id.map { [name: folder(cli, $0).path] } ?? [:]
        }
        guard let id = saved.active[cli] else { return [:] }
        return [name: folder(cli, id).path]
    }

    enum LaunchFailure: Error, CustomStringConvertible {
        case sharedFilesUnavailable
        var description: String {
            "Claude's shared chat history or settings aren't available for this login. Try switching accounts again."
        }
    }

    static func repairForLaunch(_ cli: String) throws {
        let id: String?
        if let pin = pinned, pin.cli == cli { id = pin.id } else { id = saved.active[cli] }
        if pinned?.folder == nil || pinned?.cli != cli, moving.value.contains(cli + "/" + (id ?? "main")) { throw Moving() }
        guard cli == "claude" else { return }
        guard let id else { return }
        let files = FileManager.default
        let main = mainFolder(cli)
        let dir = folder(cli, id)
        let required = ["projects", "settings.json"].filter { name in
            !files.fileExists(atPath: dir.appendingPathComponent(name).path)
                && files.fileExists(atPath: main.appendingPathComponent(name).path)
        }
        guard !required.isEmpty else { return }
        link(cli, id)
        guard required.allSatisfy({ files.fileExists(atPath: dir.appendingPathComponent($0).path) }) else {
            throw LaunchFailure.sharedFilesUnavailable
        }
    }

    public static func environment(_ cli: String, login id: String?) -> [String: String] {
        var env = ProcessInfo.processInfo.environment
        if let id, let name = variables[cli] { env[name] = folder(cli, id).path }
        return env
    }

    public static var environment: [String: String] {
        var env = ProcessInfo.processInfo.environment
        for cli in variables.keys { env.merge(overrides(cli)) { $1 } }
        return env
    }

    public static func prepare(_ cli: String) throws -> String {
        let id = UUID().uuidString.lowercased().prefix(8).description
        let dir = folder(cli, id)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        if cli == "claude" { seedClaudeConfig(in: dir) }
        if cli == "codex" { seedCodexState(in: dir) }
        link(cli, id)
        return id
    }

    public static func adopt(_ cli: String, _ id: String, email: String?, workspace: String? = nil) {
        link(cli, id)
        change {
            $0.added[cli, default: []].append(Profile(id: id, email: email, workspace: workspace))
            $0.active[cli] = id
        }
    }

    public static func place(_ cli: String, _ id: String, email: String?, workspace: String? = nil) {
        link(cli, id)
        change { $0.added[cli, default: []].append(Profile(id: id, email: email, workspace: workspace)) }
    }

    public static func activate(_ cli: String, _ id: String?) {
        if let id { link(cli, id) }
        change { $0.active[cli] = id }
    }

    public static func remove(_ cli: String, _ id: String) {
        try? FileManager.default.removeItem(at: folder(cli, id))
        change {
            $0.added[cli]?.removeAll { $0.id == id }
            if $0.active[cli] == id { $0.active[cli] = nil }
        }
    }

    @discardableResult
    public static func note(_ cli: String, email: String?, workspace: String? = nil) -> Bool {
        note(cli, login: saved.active[cli], email: email, workspace: workspace)
    }

    @discardableResult
    public static func note(_ cli: String, login id: String?, email: String?, workspace: String?) -> Bool {
        guard let email, !email.isEmpty else { return false }
        if let id {
            guard let index = saved.added[cli]?.firstIndex(where: { $0.id == id }), let profile = saved.added[cli]?[index] else { return false }
            let kept = workspace ?? (profile.email == email ? profile.workspace : nil)
            guard profile.email != email || profile.workspace != kept else { return false }
            change { $0.added[cli]?[index] = Profile(id: id, email: email, workspace: kept) }
        } else {
            let known = saved.mainWorkspace?[cli]
            let kept = workspace ?? (saved.mainEmail[cli] == email ? known : nil)
            guard saved.mainEmail[cli] != email || known != kept else { return false }
            change {
                $0.mainEmail[cli] = email
                var workspaces = $0.mainWorkspace ?? [:]
                workspaces[cli] = kept
                $0.mainWorkspace = workspaces
            }
        }
        return true
    }

    static func link(_ cli: String, _ id: String) {
        let files = FileManager.default
        let dir = folder(cli, id)
        for name in own[cli] ?? [] where (try? files.destinationOfSymbolicLink(atPath: dir.appendingPathComponent(name).path)) != nil {
            try? files.removeItem(at: dir.appendingPathComponent(name))
        }
        linkShared(cli, into: dir, from: mainFolder(cli))
    }

    package static func linkShared(_ cli: String, into dir: URL, from main: URL) {
        let files = FileManager.default
        let skip = own[cli] ?? []
        guard let names = try? files.contentsOfDirectory(atPath: main.path) else { return }
        for name in names where !skip.contains(name) && !name.hasSuffix(".sqlite") && !name.contains(".sqlite-") && !name.hasPrefix("logs_") {
            let target = dir.appendingPathComponent(name)
            guard (try? files.destinationOfSymbolicLink(atPath: target.path)) == nil, !files.fileExists(atPath: target.path) else { continue }
            try? files.createSymbolicLink(at: target, withDestinationURL: main.appendingPathComponent(name))
        }
    }

    public static func sweep() {
        let files = FileManager.default
        guard let data = try? Data(contentsOf: directory.appendingPathComponent("accounts.json")),
            let read = try? JSONDecoder().decode(Saved.self, from: data)
        else { return }
        for cli in variables.keys {
            let listed = Set((read.added[cli] ?? []).map(\.id))
            let base = directory.appendingPathComponent(cli)
            for name in (try? files.contentsOfDirectory(atPath: base.path)) ?? [] where !listed.contains(name) {
                try? files.removeItem(at: base.appendingPathComponent(name))
            }
        }
    }

    // Codex builds its thread database from every rollout on first run in a folder (20 s+); seed a copy.
    private static func seedCodexState(in dir: URL) {
        #if canImport(SQLite3)
        let main = mainFolder("codex")
        let names = (try? FileManager.default.contentsOfDirectory(atPath: main.path)) ?? []
        for name in names where name.hasPrefix("state_") && name.hasSuffix(".sqlite") {
            var source: OpaquePointer?
            var target: OpaquePointer?
            defer {
                sqlite3_close(source)
                sqlite3_close(target)
            }
            guard sqlite3_open_v2(main.appendingPathComponent(name).path, &source, SQLITE_OPEN_READONLY, nil) == SQLITE_OK,
                sqlite3_open(dir.appendingPathComponent(name).path, &target) == SQLITE_OK,
                let backup = sqlite3_backup_init(target, "main", source, "main")
            else { continue }
            sqlite3_backup_step(backup, -1)
            sqlite3_backup_finish(backup)
        }
        #endif
    }

    private static func seedClaudeConfig(in dir: URL) {
        let main = mainFolder("claude")
        let file = ProcessInfo.processInfo.environment["CLAUDE_CONFIG_DIR"].map { _ in main.appendingPathComponent(".claude.json") }
            ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".claude.json")
        guard let data = try? Data(contentsOf: file), let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return }
        let kept = object.filter { ["mcpServers", "hasCompletedOnboarding", "theme", "projects"].contains($0.key) }
        guard let out = try? JSONSerialization.data(withJSONObject: kept, options: [.prettyPrinted]) else { return }
        try? out.write(to: dir.appendingPathComponent(".claude.json"), options: .atomic)
    }
}
