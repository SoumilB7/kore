import Foundation
import KoreCore
import LinkProtocol

@MainActor
package final class HostPlanUsage {
    package var read: @MainActor (_ cli: String, _ login: String) async throws -> PlanReading
    package var logins: @MainActor (_ cli: String) -> [String] = { _ in [] }
    package var changed: @MainActor () -> Void = {}
    package var now: () -> Date = { Date() }
    package static let fresh: TimeInterval = 60
    package static let clis = ["claude", "codex"]

    private var book = UsageCueBook()
    private var who: [String: [String: (email: String?, plan: String?)]] = [:]
    private var readAt: [String: Date] = [:]
    private var reading: [String: Task<Void, Never>] = [:]
    package private(set) var pushed: [String: [AccountUsage]] = [:]

    package init(read: @escaping @MainActor (String, String) async throws -> PlanReading) {
        self.read = read
    }

    package func take(_ cli: String, login: String, reading: PlanReading) {
        var known = who[cli]?[login] ?? (nil, nil)
        if reading.account.access != .signedOut {
            known.email = reading.account.email ?? known.email
            known.plan = AccountUsage.pill(reading) ?? known.plan
        }
        who[cli, default: [:]][login] = known
        if let key = Self.key(cli, login: login, email: known.email) { book.take(key, UsageCueBook.Reading.from(reading)) }
        update()
    }

    package func take(_ cli: String, snapshot: PlanSnapshot?) {
        guard let snapshot else { return }
        let key: String? =
            switch cli {
            case "codex": "codex"
            case "claude": snapshot.account.flatMap { $0.hasPrefix("plan:") ? nil : "claude:" + $0 }
            default: nil
            }
        guard let key else { return }
        book.take(key, UsageCueBook.Reading.from(snapshot))
        update()
    }

    package func account(_ cli: String, login: String) -> String? {
        PlanSnapshot.account(email: who[cli]?[login]?.email)
    }

    package func listed(_ accounts: [LinkAccount]) {
        for account in accounts where account.signedIn == true {
            var known = who["claude"]?[account.id] ?? (nil, nil)
            known.email = account.email ?? known.email
            known.plan = AccountUsage.pill(plan: account.plan, perToken: false) ?? known.plan
            who["claude", default: [:]][account.id] = known
        }
        update()
    }

    static func key(_ cli: String, login: String, email: String?) -> String? {
        switch cli {
        case "codex": "codex"
        case "claude": PlanSnapshot.account(email: email).map { "claude:" + $0 }
        default: nil
        }
    }

    package func refresh(_ cli: String) {
        guard Self.clis.contains(cli), reading[cli] == nil else { return }
        let due = logins(cli).filter { login in readAt[cli + "/" + login].map { now().timeIntervalSince($0) >= Self.fresh } ?? true }
        guard !due.isEmpty else { return }
        reading[cli] = Task { [weak self] in
            for login in due {
                guard let self, !Task.isCancelled else { return }
                self.readAt[cli + "/" + login] = self.now()
                HostJournal.note("usage read", ["cli": cli, "login": login])
                if let reading = try? await self.read(cli, login) { self.take(cli, login: login, reading: reading) }
            }
            self?.reading[cli] = nil
        }
    }

    package func settled() async {
        for task in reading.values { await task.value }
    }

    package func update() {
        made = true
        let now = current()
        guard now != pushed else { return }
        pushed = now
        changed()
    }

    private var made = false

    private func current() -> [String: [AccountUsage]] {
        var out: [String: [AccountUsage]] = [:]
        for cli in Self.clis {
            guard who[cli]?.isEmpty == false || book.tracks.keys.contains(where: { $0 == cli || $0.hasPrefix(cli + ":") }) else { continue }
            let entries = logins(cli).map { entry(cli, login: $0) }.filter { $0.email != nil || !$0.limits.isEmpty }
            if !entries.isEmpty { out[cli] = entries }
        }
        return out
    }

    private func entry(_ cli: String, login: String) -> AccountUsage {
        let known = who[cli]?[login]
        let tracks = Self.key(cli, login: login, email: known?.email).flatMap { book.tracks[$0] } ?? [:]
        return AccountUsage(
            login: login, email: (known?.email).map(AccountUsage.mask), active: login == LinkAccount.main, plan: known?.plan ?? nil,
            limits: AccountUsage.limits(tracks))
    }

    package func carried(_ clis: [CLIState]) -> [CLIState] {
        if !made {
            made = true
            pushed = current()
        }
        var out = clis.map { cli in
            var cli = cli
            cli.usage = pushed[cli.provider]
            return cli
        }
        for (provider, usage) in pushed.sorted(by: { $0.key < $1.key }) where !clis.contains(where: { $0.provider == provider }) {
            out.append(CLIState(provider: provider, models: [], effortScale: [], usage: usage))
        }
        return out.sorted { $0.provider < $1.provider }
    }
}
