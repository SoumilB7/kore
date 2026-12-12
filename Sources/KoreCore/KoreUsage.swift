import Foundation

public struct KoreShares: Sendable, Equatable {
    public var at: Date
    public var limits: [String: KoreShare]

    public init(at: Date, limits: [String: KoreShare]) {
        self.at = at
        self.limits = limits
    }
}

public actor KoreUsage {
    public static let shared = KoreUsage(paths: .current, snapshots: .shared, sessions: .shared)

    private let paths: UsagePaths
    private let snapshots: PlanSnapshotLog
    private let sessions: KoreSessions
    private var claude: ClaudeUsageIndex?
    private var codex: CodexUsageIndex?
    var forwardedRequests: [String: ForwardedRequest] = [:]
    var forwardedLoaded = false
    var boxLogins: [String: String] = [:]
    var forwardedSupport: URL? { paths.support }
    private let added: @Sendable (String) -> Set<String>

    public init(
        paths: UsagePaths, snapshots: PlanSnapshotLog? = nil, sessions: KoreSessions? = nil,
        added: @escaping @Sendable (String) -> Set<String> = { cli in Set(CLIProfiles.added(cli).compactMap { PlanSnapshot.account(email: $0.email) }) }
    ) {
        self.paths = paths
        self.added = added
        self.snapshots = snapshots ?? PlanSnapshotLog(url: paths.support?.appendingPathComponent("snapshots.jsonl"))
        self.sessions = sessions ?? KoreSessions(url: paths.support?.appendingPathComponent("sessions.jsonl"), logs: paths.logs)
    }

    public func shares(for reading: PlanReading, cli: String, now: Date = Date()) -> KoreShares? {
        guard let bars = reading.limits?.bars, !bars.isEmpty else { return nil }
        let since = Self.horizon(bars, now: now)
        var requests: [UsageRequest]
        var codexIndex: CodexUsageIndex?
        var codexKeep: (String?, Date) -> Bool = { _, _ in true }
        let account = PlanSnapshot.account(email: reading.account.email)
        switch cli {
        case "claude":
            refreshClaude(since: since)
            let known = sessions.known()
            requests = claude?.requests(known: known) ?? []
            if let account {
                let addedLogin = added(cli).contains(account)
                requests = requests.filter { request in
                    known.account(cli, request.chat, at: request.time).map { $0 == account } ?? !addedLogin
                }
            }
        case "codex":
            refreshCodex(since: since)
            codexIndex = codex
            requests = codexIndex?.requests() ?? []
            if let account {
                let known = sessions.known()
                let addedLogin = added(cli).contains(account)
                requests = requests.filter { request in
                    if let noted = known.account(cli, request.chat, at: request.time) { return noted == account }
                    return request.kore || !addedLogin
                }
                codexKeep = { thread, time in
                    guard let thread, let noted = known.account(cli, thread, at: time) else { return !addedLogin }
                    return noted == account
                }
            }
        default:
            return nil
        }
        requests += forwardedRequests(cli: cli, since: since, account: account, main: account == nil || !added(cli).contains(account ?? ""))
        let logged = snapshots.entries(since: since).filter { $0.cli == cli }
        var limits: [String: KoreShare] = [:]
        for bar in bars {
            guard let resetsAt = bar.resetsAt, let length = bar.window, length > 0 else { continue }
            let minutes = Int((length / 60).rounded())
            let window = UsageWindow(minutes: minutes, resetsAt: resetsAt, limit: cli == "codex" ? bar.scope : nil, used: bar.used)
            let inWindow = logged.filter { entry in
                entry.win == minutes && entry.limit == bar.scope && Self.sameAccount(entry.acct, account)
                    && entry.resetsAt.map { abs($0.timeIntervalSince(resetsAt)) <= 600 } ?? false
            }
            let named = inWindow.contains { $0.acct.map { !$0.hasPrefix("plan:") } ?? false }
            var points = inWindow.filter { !named || ($0.acct.map { !$0.hasPrefix("plan:") } ?? false) }
                .map { UsagePoint(time: $0.at, used: $0.used, before: $0.chat) }
            if let codexIndex { points += codexIndex.points(minutes: minutes, limit: bar.scope, resetsAt: resetsAt, thread: codexKeep) }
            points.sort { $0.time < $1.time }
            let cap = bar.surfaces.first(where: \.estimated)?.points
            let share = UsageAttribution.share(
                requests, points: points, window: window, now: now, scope: cli == "claude" ? bar.scope : nil, surfaces: bar.surfaces, cap: cap)
            limits[bar.title] = share
            if !bar.surfaces.isEmpty { noteBreakdown(bar, kore: share.kore) }
        }
        let titles = codexIndex?.titles() ?? [:]
        let boxChats = forwardedChats()
        if !titles.isEmpty || !boxChats.isEmpty {
            for (key, share) in limits {
                limits[key]?.chats = share.chats.map { chat in
                    var chat = chat
                    if let box = boxChats[chat.id] {
                        chat.box = box.box
                        chat.title = box.title
                    } else if let title = titles[chat.id] {
                        chat.title = title
                    }
                    return chat
                }
            }
        }
        return KoreShares(at: now, limits: limits)
    }

    public func refresh(cli: String, now: Date = Date()) {
        let floor = Self.day(now.addingTimeInterval(-7 * 86400))
        switch cli {
        case "claude": refreshClaude(since: min(claude?.horizon ?? floor, floor), saving: false)
        case "codex": refreshCodex(since: min(codex?.horizon ?? floor, floor), saving: false)
        default: break
        }
    }

    static func horizon(_ bars: [PlanLimit], now: Date) -> Date {
        let starts = bars.compactMap { bar in bar.resetsAt.flatMap { at in bar.window.map { at.addingTimeInterval(-$0) } } }
        return day(min(starts.min() ?? now, now.addingTimeInterval(-7 * 86400)))
    }

    static func day(_ date: Date) -> Date {
        Date(timeIntervalSince1970: (date.timeIntervalSince1970 / 86400).rounded(.down) * 86400)
    }

    static func sameAccount(_ logged: String?, _ read: String?) -> Bool {
        guard let logged, let read, !logged.hasPrefix("plan:") else { return true }
        return logged == read
    }

    private var lastBreakdown: String?
    private static let log = KoreLog.named("usage")

    private func noteBreakdown(_ bar: PlanLimit, kore: Double) {
        let rows = bar.surfaces.map { "\($0.name.lowercased().replacingOccurrences(of: " ", with: "_")):\(Self.figure($0.points))" }.joined(separator: ",")
        let line = "used=\(Self.figure(bar.used)) \(rows)"
        guard line != lastBreakdown else { return }
        lastBreakdown = line
        Self.log.write("breakdown", ["used": Self.figure(bar.used), "rows": rows, "kore": Self.figure(kore)])
    }

    private static func figure(_ value: Double) -> String { String(format: "%.1f", value) }

    private var saved: [String: Date] = [:]
    private var unsaved: Set<String> = []
    static let saveEvery: TimeInterval = 10 * 60

    private func refreshClaude(since: Date, saving: Bool = true) {
        let file = paths.caches?.appendingPathComponent("claude.index")
        var index = claude ?? file.flatMap(UsageIndexStore.loadClaude) ?? ClaudeUsageIndex()
        let changed = index.refresh(root: paths.claudeProjects, since: since)
        claude = index
        if changed { unsaved.insert("claude") }
        if let file, due("claude", now: saving) { UsageIndexStore.save(index, to: file) }
    }

    private func refreshCodex(since: Date, saving: Bool = true) {
        let file = paths.caches?.appendingPathComponent("codex.index")
        var index = codex ?? file.flatMap(UsageIndexStore.loadCodex) ?? CodexUsageIndex()
        let changed = index.refresh(root: paths.codexSessions, since: since)
        codex = index
        if changed { unsaved.insert("codex") }
        if let file, due("codex", now: saving) { UsageIndexStore.save(index, to: file) }
    }

    private func due(_ cli: String, now: Bool) -> Bool {
        guard unsaved.contains(cli) else { return false }
        let at = Date()
        guard now || at.timeIntervalSince(saved[cli] ?? .distantPast) >= Self.saveEvery else { return false }
        saved[cli] = at
        unsaved.remove(cli)
        return true
    }
}
