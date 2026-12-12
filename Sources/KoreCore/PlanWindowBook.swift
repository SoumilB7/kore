import Foundation

public final class PlanWindowBook: @unchecked Sendable {
    public static let shared = PlanWindowBook(url: UsagePaths.current.support?.appendingPathComponent("windows.json"))

    private let url: URL?
    private let lock = NSLock()
    private var sessions: [String: Bool]?

    public init(url: URL?) {
        self.url = url
    }

    func hasSession(_ account: String) -> Bool? {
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
