import Foundation
import KoreCore
import LinkProtocol

@MainActor
package final class HostAccounts {
    package let root: URL
    package let main: URL
    package var status: @Sendable (URL?) async throws -> JSONValue = { folder in
        try await HostAccounts.pinned(folder) { try await ClaudeAuth.statusReply() }
    }
    package var usage: @Sendable (URL?) async throws -> PlanReading = { folder in
        try await HostAccounts.pinned(folder) { try await PlanUsage.claude() }
    }
    package var now: () -> Date = { Date() }
    package static let fresh: TimeInterval = 30

    private let file: URL
    private var defaults: [String: String]
    private var read: (at: Date, accounts: [LinkAccount])?
    private var reading: Task<[LinkAccount], Never>?
    package var paused: (String) -> Bool = { _ in false }

    var lastListed: [LinkAccount] { read?.accounts ?? [] }

    package func forget() { read = nil }

    package func signedIn(folder: URL) async -> Bool {
        guard let reply = try? await status(folder) else { return false }
        return ClaudeAuth.Status(reply).loggedIn
    }

    package init(home: URL, environment: [String: String], state: URL) {
        root = home.appendingPathComponent(".config/claude-accounts", isDirectory: true)
        if let dir = environment["CLAUDE_CONFIG_DIR"], !dir.isEmpty {
            main = URL(fileURLWithPath: dir, isDirectory: true)
        } else {
            main = home.appendingPathComponent(".claude", isDirectory: true)
        }
        file = state.appendingPathComponent("accounts.json")
        defaults = (try? Data(contentsOf: file)).flatMap { try? JSONDecoder().decode(Saved.self, from: $0) }?.folders ?? [:]
    }

    private struct Saved: Codable { var folders: [String: String] }

    nonisolated static func pinned<T: Sendable>(_ folder: URL?, _ body: @Sendable () async throws -> T) async throws -> T {
        guard let folder else { return try await body() }
        return try await CLIProfiles.$pinned.withValue(CLIProfiles.Pin(cli: "claude", folder: folder)) { try await body() }
    }

    package func ids() -> [String] {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: root.path)) ?? []
        let added = names.filter { name in
            var isDir: ObjCBool = false
            return name != LinkAccount.main && !name.hasPrefix(".") && LinkPolicy.plainID(name)
                && FileManager.default.fileExists(atPath: root.appendingPathComponent(name).path, isDirectory: &isDir) && isDir.boolValue
        }
        return [LinkAccount.main] + added.sorted()
    }

    package func folder(_ id: String) -> URL? {
        guard id != LinkAccount.main, ids().contains(id) else { return nil }
        return root.appendingPathComponent(id, isDirectory: true)
    }

    package func exists(_ id: String) -> Bool { id == LinkAccount.main || folder(id) != nil }

    package func list(fresh: Bool = false) async -> [LinkAccount] {
        if !fresh, let read, now().timeIntervalSince(read.at) < Self.fresh, read.accounts.map(\.id) == ids() { return read.accounts }
        if let reading { return await reading.value }
        let ids = ids()
        let folders = ids.map { ($0, $0 == LinkAccount.main ? nil : root.appendingPathComponent($0, isDirectory: true)) }
        let status = status
        // Never run the CLI on a login paused for a move: it may refresh and rotate the token the other device holds.
        let paused = Set(ids.filter { self.paused($0) })
        let task = Task { () -> [LinkAccount] in
            var out: [String: LinkAccount] = [:]
            for chunk in stride(from: 0, to: folders.count, by: 3).map({ Array(folders[$0..<min($0 + 3, folders.count)]) }) {
                await withTaskGroup(of: LinkAccount.self) { group in
                    for (id, dir) in chunk {
                        group.addTask {
                            if paused.contains(id) { return LinkAccount(id: id) }
                            var account = Self.account(id, reply: try? await status(dir))
                            if let dir, let from = HostLoginMoves.from(dir), from.used != true { account.from = from.host }
                            return account
                        }
                    }
                    for await account in group { out[account.id] = account }
                }
            }
            return ids.compactMap { out[$0] }
        }
        reading = task
        let accounts = await task.value
        reading = nil
        read = (now(), accounts)
        return accounts
    }

    nonisolated static func account(_ id: String, reply: JSONValue?) -> LinkAccount {
        guard let reply else { return LinkAccount(id: id) }
        let status = ClaudeAuth.Status(reply)
        return LinkAccount(
            id: id, email: status.loggedIn ? status.email : nil, organization: status.loggedIn ? status.orgName : nil,
            plan: status.loggedIn ? PlanReading.claudePlan(status.subscriptionType) : nil, signedIn: status.loggedIn)
    }

    package enum Failure: LocalizedError {
        case gone(String)
        case moving(String)
        case codexMoving
        case signInName(String)
        package var errorDescription: String? {
            switch self {
            case .signInName(let id): "“\(id)” can't be a Claude account's name on this machine."
            case .gone(let id): "The Claude account “\(id)” isn't on this machine any more. Pick another in Account."
            case .moving(let id): "The Claude account “\(id)” is moving to another device. Pick another in Account."
            case .codexMoving: "This box's Codex login is moving to another device. It's back once the move ends."
            }
        }
    }

    package func environment(_ id: String?) throws -> [String: String] {
        if paused(id ?? LinkAccount.main) { throw Failure.moving(id ?? LinkAccount.main) }
        guard let id, id != LinkAccount.main else { return [:] }
        guard let dir = folder(id) else { throw Failure.gone(id) }
        prepare(dir)
        HostLoginMoves.markUsed(dir)
        return ["CLAUDE_CONFIG_DIR": dir.path]
    }

    private func prepare(_ dir: URL) {
        CLIProfiles.linkShared("claude", into: dir, from: main)
    }

    package func signInFolder(_ login: String) throws -> URL {
        guard login != LinkAccount.main, !login.hasPrefix("."), LinkPolicy.plainID(login) else { throw Failure.signInName(login) }
        if paused(login) { throw Failure.moving(login) }
        let dir = root.appendingPathComponent(login, isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        prepare(dir)
        return dir
    }

    package func usage(_ id: String) async throws -> PlanReading {
        guard exists(id) else { throw Failure.gone(id) }
        if paused(id) { throw Failure.moving(id) }
        let dir = folder(id)
        if let dir { prepare(dir) }
        return try await usage(dir)
    }

    package func status(_ id: String) async throws -> JSONValue {
        guard exists(id) else { throw Failure.gone(id) }
        if paused(id) { throw Failure.moving(id) }
        return try await status(folder(id))
    }

    package func folderDefault(_ folder: String) -> String? {
        defaults[folder].flatMap { exists($0) && $0 != LinkAccount.main ? $0 : nil }
    }

    func setFolderDefault(_ folder: String, _ id: String) {
        let value: String? = id == LinkAccount.main ? nil : id
        guard defaults[folder] != value else { return }
        defaults[folder] = value
        guard let data = try? JSONEncoder().encode(Saved(folders: defaults)) else { return }
        do { try HostPaths.privateFile(data, to: file) } catch { HostJournal.writeFailed(file, HostJournal.code(error)) }
    }
}
