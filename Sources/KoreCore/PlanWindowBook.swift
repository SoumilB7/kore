import Foundation

/// Whether each Claude account has shown a session (5-hour) window, by the account's id
/// (`oauthAccount.accountUuid`, else its email's hash). An answer with the limits list always
/// says; an older answer's `five_hour: null` is a session not begun for an account noted here as
/// having one, and no session for one that never has. A few bytes per account, written only when
/// what an account shows changes.
public final class PlanWindowBook: @unchecked Sendable {
    public static let shared = PlanWindowBook(url: UsagePaths.current.support?.appendingPathComponent("windows.json"))

    private let url: URL?
    private let lock = NSLock()
    private var sessions: [String: Bool]?

    public init(url: URL?) {
        self.url = url
    }

    /// Nil: this account's answers haven't said yet.
    public func hasSession(_ account: String) -> Bool? {
        lock.withLock { loaded()[account] }
    }

    public func note(_ account: String, session: Bool) {
        lock.withLock {
            var all = loaded()
            guard all[account] != session else { return }
            all[account] = session
            sessions = all
            guard let url, let data = try? JSONEncoder().encode(Stored(sessions: all)) else { return }
            try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try? data.write(to: url, options: .atomic)
        }
    }

    /// The key for an account: its id from the login's `.claude.json`, else its email's hash.
    public static func key(accountFile: URL?, email: String?) -> String? {
        if let accountFile, let data = try? Data(contentsOf: accountFile),
            let id = LoginIdentity.of(data, cli: "claude").account, !id.isEmpty
        {
            return id
        }
        return PlanSnapshot.account(email: email)
    }

    private struct Stored: Codable {
        var sessions: [String: Bool]
    }

    private func loaded() -> [String: Bool] {
        if let sessions { return sessions }
        let read = url.flatMap { try? Data(contentsOf: $0) }.flatMap { try? JSONDecoder().decode(Stored.self, from: $0) }?.sessions ?? [:]
        sessions = read
        return read
    }
}
