import Foundation

public struct PlanReading: Sendable, Equatable, Codable {
    public var account: PlanAccount
    public var limits: PlanLimits?
    public var reason: String?

    public init(account: PlanAccount, limits: PlanLimits?, reason: String? = nil) {
        self.account = account
        self.limits = limits
        self.reason = reason
    }
}

public struct PlanAccount: Sendable, Equatable, Codable {
    public enum Access: Sendable, Equatable {
        case plan
        case perToken(String)
        case signedOut
    }

    public var plan: String?
    public var email: String?
    public var organization: String?
    public var access: Access
    public var manage: URL?

    public init(plan: String? = nil, email: String? = nil, organization: String? = nil, access: Access, manage: URL? = nil) {
        self.plan = plan
        self.email = email
        self.organization = organization
        self.access = access
        self.manage = manage
    }

    public static let signedOut = PlanAccount(access: .signedOut)
}

public struct PlanLimits: Sendable, Equatable, Codable {
    public var bars: [PlanLimit]
    public var extras: [PlanExtra]
    public var resets: PlanResets?

    public init(bars: [PlanLimit], extras: [PlanExtra] = [], resets: PlanResets? = nil) {
        self.bars = bars
        self.extras = extras
        self.resets = resets
    }
}

public struct PlanResets: Sendable, Equatable, Codable {
    public var available: Int
    public var credits: [PlanReset]?

    public init(available: Int, credits: [PlanReset]?) {
        self.available = available
        self.credits = credits
    }

    public var next: PlanReset? { credits?.first }

    public var unlisted: Int {
        guard let credits else { return 0 }
        return max(available - credits.filter { !$0.redeeming }.count, 0)
    }
}

public struct PlanReset: Sendable, Equatable, Codable {
    public let id: String
    public let title: String?
    public let grantedAt: Date?
    public let expiresAt: Date?
    public let redeeming: Bool

    public init(id: String, title: String? = nil, grantedAt: Date? = nil, expiresAt: Date?, redeeming: Bool = false) {
        self.id = id
        self.title = title
        self.grantedAt = grantedAt
        self.expiresAt = expiresAt
        self.redeeming = redeeming
    }

    public static let unreadable = Date.distantFuture
}

public enum PlanResetOutcome: Sendable, Equatable {
    case reset
    case nothingToReset
    case noCredit
    case alreadyRedeemed
    case other(String)

    public init(_ result: JSONValue) {
        switch result["outcome"]?.string {
        case "reset": self = .reset
        case "nothingToReset": self = .nothingToReset
        case "noCredit": self = .noCredit
        case "alreadyRedeemed": self = .alreadyRedeemed
        case let other: self = .other(other ?? "")
        }
    }
}

public struct PlanLimit: Sendable, Equatable, Codable {
    public let title: String
    public let used: Double
    public let resetsAt: Date?
    public var window: TimeInterval?
    public var scope: String?
    public var surfaces: [PlanSurface]
    public var idle: Bool?

    public init(
        title: String, used: Double, resetsAt: Date?, window: TimeInterval? = nil, scope: String? = nil, surfaces: [PlanSurface] = [],
        idle: Bool? = nil
    ) {
        self.title = title
        self.used = used
        self.resetsAt = resetsAt
        self.window = window
        self.scope = scope
        self.surfaces = surfaces
        self.idle = idle
    }
}

public struct PlanExtra: Sendable, Equatable, Codable {
    public let key: String?
    public let value: String
    public let isResets: Bool

    public init(_ key: String?, _ value: String, isResets: Bool = false) {
        self.key = key
        self.value = value
        self.isResets = isResets
    }
}

extension PlanReading {
    static let claudeUsage = URL(string: "https://claude.ai/settings/usage")
    static let claudeAdminUsage = URL(string: "https://claude.ai/admin-settings/usage")

    public static func claude(account: JSONValue?, usage: JSONValue, hadSession: Bool? = nil, locale: Locale = .current) -> PlanReading {
        if LoginLapse.claudeAccount(account), usage["rate_limits_available"]?.bool != true {
            return PlanReading(account: .signedOut, limits: nil)
        }
        let subscription = usage["subscription_type"]?.string
        var reading = PlanReading(account: claudeAccount(account, subscription: subscription), limits: nil)
        if usage["rate_limits_available"]?.bool == false {
            reading.account.access = .perToken(perTokenLine(account?["apiProvider"]?.string))
            reading.account.plan = perTokenPlan(account?["apiProvider"]?.string)
            reading.account.manage = nil
            return reading
        }
        let limits = usage["rate_limits"]
        var bars: [PlanLimit] = []
        func add(_ title: String, _ window: JSONValue?, hours: Double = 7 * 24, scope: String? = nil, breakdown: JSONValue? = nil) {
            guard let used = window?["utilization"]?.double else { return }
            let resets = date(window?["resets_at"])
            bars.append(
                PlanLimit(
                    title: title, used: used, resetsAt: resets, window: hours * 3600, scope: scope,
                    surfaces: UsageAttribution.surfaces(breakdown, used: used),
                    idle: hours == 5 && used == 0 && resets == nil ? true : nil))
        }
        func measured(_ window: JSONValue?) -> JSONValue? {
            guard let window, window["utilization"]?.double != nil else { return Optional<JSONValue>.none }
            return window
        }
        func window(_ entry: JSONValue) -> JSONValue {
            .object(["utilization": .number(entry["percent"]?.double ?? 0), "resets_at": entry["resets_at"] ?? .null])
        }
        func listedName(_ entry: JSONValue) -> String? { entry["scope"]?["model"]?["display_name"]?.string }
        let scopedFields = (limits?["model_scoped"]?.array ?? []).filter { !($0["display_name"]?.string ?? "").isEmpty }
        if let listed = limits?["limits"]?.array {
            var scopedNames: Set<String> = []
            if let entry = listed.first(where: isSession) {
                add("Session (5hr)", measured(limits?["five_hour"]) ?? window(entry), hours: 5)
            }
            if let entry = listed.first(where: { $0["kind"]?.string == "weekly_all" }) {
                add("Weekly (7 day)", measured(limits?["seven_day"]) ?? window(entry), breakdown: limits?["seven_day_breakdown"])
            }
            for entry in listed where entry["kind"]?.string == "weekly_scoped" {
                guard let name = listedName(entry), !name.isEmpty, !scopedNames.contains(name) else { continue }
                let field = name == "Sonnet" ? measured(limits?["seven_day_sonnet"]) : nil
                let scoped = field ?? measured(scopedFields.first { $0["display_name"]?.string == name })
                add("Weekly \(name)", scoped ?? window(entry), scope: name)
                scopedNames.insert(name)
            }
        } else {
            if let session = measured(limits?["five_hour"]) {
                add("Session (5hr)", session, hours: 5)
            } else if hadSession == true, Self.notBegun(limits?["five_hour"]) {
                bars.append(PlanLimit(title: "Session (5hr)", used: 0, resetsAt: nil, window: 5 * 3600, idle: true))
            }
            add("Weekly (7 day)", measured(limits?["seven_day"]), breakdown: limits?["seven_day_breakdown"])
            add("Weekly Sonnet", measured(limits?["seven_day_sonnet"]), scope: "Sonnet")
            var scopedNames = Set(bars.compactMap(\.scope))
            for scoped in scopedFields {
                guard let name = scoped["display_name"]?.string, !scopedNames.contains(name) else { continue }
                add("Weekly \(name)", scoped, scope: name)
                scopedNames.insert(name)
            }
        }
        reading.limits = PlanLimits(bars: bars, extras: extraUsage(limits?["extra_usage"], locale: locale).map { [$0] } ?? [])
        return reading
    }

    private static func isSession(_ entry: JSONValue) -> Bool {
        entry["group"]?.string == "session" || (entry["kind"]?.string ?? "").hasPrefix("session")
    }

    static func claudeHasSession(_ usage: JSONValue) -> Bool? {
        guard usage["rate_limits_available"]?.bool != false, let limits = usage["rate_limits"] else { return nil }
        if let listed = limits["limits"]?.array { return listed.contains(where: isSession) }
        return limits["five_hour"]?["utilization"]?.double != nil ? true : nil
    }

    static func notBegun(_ window: JSONValue?) -> Bool {
        switch window {
        case .null?: true
        case .object(let fields)?: fields["utilization"].map { if case .null = $0 { true } else { false } } ?? false
        default: false
        }
    }

    public static func claude(account: JSONValue?, failure reason: String?) -> PlanReading {
        PlanReading(account: claudeAccount(account, subscription: nil), limits: nil, reason: plainReason(reason))
    }

    static func claudeSignedIn(_ account: JSONValue?) -> Bool {
        [account?["email"], account?["subscriptionType"], account?["organization"]].contains { !($0?.string ?? "").isEmpty }
    }

    private static func claudeAccount(_ account: JSONValue?, subscription: String?) -> PlanAccount {
        let named = account?["subscriptionType"]?.string
        let kind = (subscription ?? named ?? "").lowercased()
        let admin = kind.contains("team") || kind.contains("enterprise")
        return PlanAccount(
            plan: claudePlan(named ?? subscription), email: nonEmpty(account?["email"]?.string),
            organization: nonEmpty(account?["organization"]?.string), access: .plan,
            manage: admin ? claudeAdminUsage : claudeUsage)
    }

    public static func claudePlan(_ raw: String?) -> String? {
        guard let raw = nonEmpty(raw) else { return nil }
        let words = raw.split(whereSeparator: { $0 == " " || $0 == "_" }).map { $0.prefix(1).uppercased() + $0.dropFirst() }
        let name = words.joined(separator: " ")
        return name.hasPrefix("Claude") ? name : "Claude " + name
    }

    private static func perTokenPlan(_ provider: String?) -> String {
        switch provider {
        case nil, "firstParty": "Claude Console"
        case "bedrock": "Amazon Bedrock"
        case "vertex": "Google Vertex AI"
        case "foundry": "Microsoft Foundry"
        case let other?: other.prefix(1).uppercased() + other.dropFirst()
        }
    }

    private static func perTokenLine(_ provider: String?) -> String {
        switch provider {
        case nil, "firstParty": "Billed per token through the Console: no plan limits."
        default: "Billed per token through \(perTokenPlan(provider)): no plan limits."
        }
    }

    static func extraUsage(_ extra: JSONValue?, locale: Locale) -> PlanExtra? {
        guard extra?["is_enabled"]?.bool == true else { return nil }
        let places = extra?["decimal_places"]?.int ?? 2
        let currency = extra?["currency"]?.string ?? "USD"
        func money(_ value: JSONValue?) -> String? {
            guard let minor = value?.double else { return nil }
            return amount(minor / pow(10, Double(places)), currency: currency, locale: locale)
        }
        var line = "On"
        if let used = money(extra?["used_credits"]) {
            line += " · " + used + (money(extra?["monthly_limit"]).map { " of " + $0 } ?? "") + " this month"
        }
        return PlanExtra("Extra usage", line)
    }

    static func amount(_ value: Double, currency: String, locale: Locale) -> String {
        let whole = value.rounded() == value
        let format = FloatingPointFormatStyle<Double>.Currency(code: currency, locale: locale)
            .precision(.fractionLength(whole ? 0 : 2))
        return value.formatted(format)
    }
}

extension PlanReading {
    static let codexUsage = URL(string: "https://chatgpt.com/codex/settings/usage")

    public static func codex(account: JSONValue, rateLimits: JSONValue?, failure reason: String? = nil, locale: Locale = .current)
        -> PlanReading
    {
        guard let user = account["account"], user != .null else { return PlanReading(account: .signedOut, limits: nil) }
        let access: PlanAccount
        switch user["type"]?.string {
        case "apiKey":
            access = PlanAccount(plan: "API key", access: .perToken("Billed per token with an API key: no plan limits."))
        case "amazonBedrock":
            access = PlanAccount(plan: "Amazon Bedrock", access: .perToken("Billed per token through Amazon Bedrock: no plan limits."))
        default:
            access = PlanAccount(
                plan: codexPlan(user["planType"]?.string), email: nonEmpty(user["email"]?.string), access: .plan, manage: codexUsage)
        }
        guard access.access == .plan else { return PlanReading(account: access, limits: nil) }
        guard let rateLimits else { return PlanReading(account: access, limits: nil, reason: plainReason(reason)) }
        return PlanReading(account: access, limits: codexLimits(rateLimits, locale: locale))
    }

    static func codexLimits(_ result: JSONValue, locale: Locale) -> PlanLimits {
        var snapshots: [(id: String, snapshot: JSONValue)] = []
        if let byId = result["rateLimitsByLimitId"]?.object, !byId.isEmpty {
            snapshots = byId.sorted { a, b in a.key == "codex" ? b.key != "codex" : b.key != "codex" && a.key < b.key }
                .map { ($0.key, $0.value) }
        } else if let single = result["rateLimits"], single != .null {
            snapshots = [(single["limitId"]?.string ?? "codex", single)]
        }
        var bars: [PlanLimit] = []
        for (id, snapshot) in snapshots {
            let name = id == "codex" ? nil : nonEmpty(snapshot["limitName"]?.string) ?? nonEmpty(snapshot["normalModelSlug"]?.string) ?? id
            for window in [snapshot["primary"], snapshot["secondary"]] {
                guard let window, let used = window["usedPercent"]?.double else { continue }
                let minutes = window["windowDurationMins"]?.int
                let title = windowLabel(minutes) + (name.map { " · " + $0 } ?? "")
                bars.append(
                    PlanLimit(
                        title: title, used: used, resetsAt: date(window["resetsAt"]), window: minutes.map { Double($0) * 60 },
                        scope: PlanSnapshot.limitKey(id)))
            }
        }
        var extras: [PlanExtra] = []
        let credits = (snapshots.first { $0.id == "codex" } ?? snapshots.first)?.snapshot["credits"]
        if credits?["hasCredits"]?.bool == true, credits?["unlimited"]?.bool != true,
            let balance = credits?["balance"]?.string.flatMap(Double.init)
        {
            extras.append(PlanExtra("Credits", balance.formatted(.number.precision(.fractionLength(0)).locale(locale))))
        }
        let resets = codexResets(result["rateLimitResetCredits"])
        if let resets {
            let count = resets.available
            extras.append(PlanExtra(nil, count == 1 ? "1 full reset available" : "\(count) full resets available", isResets: true))
        }
        return PlanLimits(bars: bars, extras: extras, resets: resets)
    }

    static func codexResets(_ summary: JSONValue?) -> PlanResets? {
        guard let count = summary?["availableCount"]?.int, count > 0 else { return nil }
        let credits = (summary?["credits"]?.array ?? []).compactMap { credit -> PlanReset? in
            let status = credit["status"]?.string ?? "available"
            guard let id = nonEmpty(credit["id"]?.string), status == "available" || status == "redeeming" else { return nil }
            let expires = credit["expiresAt"] ?? .null
            return PlanReset(
                id: id, title: nonEmpty(credit["title"]?.string), grantedAt: date(credit["grantedAt"]),
                expiresAt: expires == .null ? nil : date(expires) ?? PlanReset.unreadable, redeeming: status == "redeeming")
        }
        return PlanResets(available: count, credits: credits.isEmpty ? nil : soonestFirst(credits))
    }

    static func soonestFirst(_ credits: [PlanReset]) -> [PlanReset] {
        credits.enumerated()
            .sorted { a, b in
                let (x, y) = (a.element.expiresAt ?? .distantFuture, b.element.expiresAt ?? .distantFuture)
                return x == y ? a.offset < b.offset : x < y
            }
            .map(\.element)
    }

    static func windowLabel(_ minutes: Int?) -> String {
        guard let minutes, minutes > 0 else { return "Limit" }
        switch minutes {
        case 300: return "5h limit"
        case 1440: return "Daily limit"
        case 10080: return "Weekly limit"
        case 43200: return "Monthly limit"
        default:
            if minutes % 1440 == 0 { return "\(minutes / 1440)d limit" }
            if minutes % 60 == 0 { return "\(minutes / 60)h limit" }
            return "\(minutes)m limit"
        }
    }

    public static func codexPlan(_ raw: String?) -> String {
        let named: [String: String] = [
            "prolite": "Pro Lite", "promax": "Pro Max", "ent26": "Enterprise", "enterprise_cbp_automation": "Enterprise",
            "enterprise_cbp_usage_based": "Enterprise", "self_serve_business_prolite": "Business",
            "self_serve_business_usage_based": "Business", "edu_plus": "Edu Plus", "edu_pro": "Edu Pro",
        ]
        guard let raw = nonEmpty(raw), raw != "unknown" else { return "ChatGPT" }
        let name = named[raw] ?? raw.split(separator: "_").map { $0.prefix(1).uppercased() + $0.dropFirst() }.joined(separator: " ")
        return "ChatGPT " + name
    }
}

extension PlanReading {
    static func date(_ value: JSONValue?) -> Date? {
        if let seconds = value?.double { return Date(timeIntervalSince1970: seconds) }
        guard let text = value?.string else { return nil }
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime]
        return formatter.date(from: text.replacing(/\.\d+/, with: ""))
    }

    static func plainReason(_ message: String?) -> String? {
        guard let line = message?.split(whereSeparator: \.isNewline).first?.trimmingCharacters(in: .whitespaces),
            !line.isEmpty, !line.hasPrefix("{"), !line.hasPrefix("[")
        else { return nil }
        return line.count > 120 ? String(line.prefix(119)) + "…" : line
    }

    private static func nonEmpty(_ text: String?) -> String? {
        guard let text, !text.isEmpty else { return nil }
        return text
    }
}

public enum PlanUsage {
    static let deadline: Duration = .seconds(30)

    public static func claude(_ session: ClaudeSession, executable: URL? = nil) async throws -> PlanReading {
        let account = await session.capabilities["account"]
        do {
            let usage = try await session.usage()
            if !PlanReading.claudeSignedIn(account), !(await claudeLoggedIn(executable)) {
                return PlanReading(account: .signedOut, limits: nil)
            }
            PlanSnapshotLog.shared.append(PlanSnapshot.claude(usage: usage, account: PlanSnapshot.account(email: account?["email"]?.string)))
            return reading(account: account, usage: usage, accountFile: await session.accountFile)
        } catch ClaudeSession.Failure.notRunning {
            throw ClaudeSession.Failure.notRunning
        } catch {
            if LoginLapse.of(error) { return PlanReading(account: .signedOut, limits: nil) }
            if !PlanReading.claudeSignedIn(account), !(await claudeLoggedIn(executable)) {
                return PlanReading(account: .signedOut, limits: nil)
            }
            let message = if case ClaudeSession.Failure.controlError(let text) = error { text } else { "\(error)" }
            return PlanReading.claude(account: account, failure: message)
        }
    }

    static func reading(account: JSONValue?, usage: JSONValue, accountFile: URL?, book: PlanWindowBook = .shared) -> PlanReading {
        let key = PlanWindowBook.key(accountFile: accountFile, email: account?["email"]?.string)
        if let key, let said = PlanReading.claudeHasSession(usage) { book.note(key, session: said) }
        return PlanReading.claude(account: account, usage: usage, hadSession: key.flatMap(book.hasSession))
    }

    public static func claude(executable: URL? = nil) async throws -> PlanReading {
        try await claude(executable: executable, timeout: deadline)
    }

    static func claude(executable: URL?, timeout: Duration) async throws -> PlanReading {
        try await bounded(timeout) {
            let session = try await ClaudeSession.start(
                .init(cwd: FileManager.default.homeDirectoryForCurrentUser, thinkingSummaries: false, executable: executable))
            defer { Task { await session.close() } }
            return try await withTaskCancellationHandler {
                try Task.checkCancellation()
                return try await claude(session, executable: executable)
            } onCancel: {
                Task { await session.close() }
            }
        }
    }

    public static func codex(_ server: CodexAppServer) async throws -> PlanReading {
        let replies = await server.requests([
            ("account/read", [:]),
            ("account/rateLimits/read", [:]),
        ])
        guard replies.count == 2 else { throw CodexAppServer.Failure.notRunning }
        return try codex(account: replies[0], rateLimits: replies[1])
    }

    static func codex(
        account accountReply: Result<JSONValue, any Error>, rateLimits: Result<JSONValue, any Error>, log: PlanSnapshotLog = .shared
    ) throws -> PlanReading {
        let account: JSONValue
        do { account = try accountReply.get() } catch let error where LoginLapse.of(error) { return PlanReading(account: .signedOut, limits: nil) }
        switch rateLimits {
        case .success(let limits):
            let email = PlanSnapshot.account(email: account["account"]?["email"]?.string)
            log.append(PlanSnapshot.codex(rateLimits: limits, account: email, source: "read"))
            return PlanReading.codex(account: account, rateLimits: limits)
        case .failure(let error) where LoginLapse.of(error):
            return PlanReading(account: .signedOut, limits: nil)
        case .failure(let error):
            let message = (error as? LocalizedError)?.errorDescription ?? "\(error)"
            return PlanReading.codex(account: account, rateLimits: nil, failure: message)
        }
    }

    public static func codex(executable: URL? = nil) async throws -> PlanReading {
        try await codex(executable: executable, timeout: deadline)
    }

    static func codex(executable: URL?, timeout: Duration) async throws -> PlanReading {
        try await bounded(timeout) {
            let server = try await CodexAppServer.start(cwd: FileManager.default.homeDirectoryForCurrentUser, executable: executable)
            defer { Task { await server.close() } }
            return try await withTaskCancellationHandler {
                try Task.checkCancellation()
                return try await codex(server)
            } onCancel: {
                Task { await server.close() }
            }
        }
    }

    struct ReadTimedOut: LocalizedError {
        var errorDescription: String? { "Usage request timed out" }
    }

    // Cancel and await the losing task, or a timeout leaves a detached CLI running.
    private static func bounded<Value: Sendable>(
        _ timeout: Duration, operation: @escaping @Sendable () async throws -> Value
    ) async throws -> Value {
        try Task.checkCancellation()
        return try await withThrowingTaskGroup(of: Value.self) { group in
            group.addTask { try await operation() }
            group.addTask {
                try await Task.sleep(for: timeout)
                throw ReadTimedOut()
            }
            defer { group.cancelAll() }
            guard let value = try await group.next() else { throw CancellationError() }
            return value
        }
    }

    // Reuse the attempt key on retries so Codex never spends a reset credit twice.
    static func resetParams(credit: String?, attempt: UUID) -> JSONValue {
        var params: [String: JSONValue] = ["idempotencyKey": .string(attempt.uuidString.lowercased())]
        if let credit { params["creditId"] = .string(credit) }
        return .object(params)
    }

    public static func useReset(_ server: CodexAppServer, credit: String?, attempt: UUID) async throws -> PlanResetOutcome {
        PlanResetOutcome(try await server.request("account/rateLimitResetCredit/consume", resetParams(credit: credit, attempt: attempt)))
    }

    public static func useReset(credit: String?, attempt: UUID, executable: URL? = nil) async throws -> PlanResetOutcome {
        let server = try await CodexAppServer.start(cwd: FileManager.default.homeDirectoryForCurrentUser, executable: executable)
        let deadline = Task {
            try await Task.sleep(for: Self.deadline)
            await server.close()
        }
        defer {
            deadline.cancel()
            Task { await server.close() }
        }
        return try await useReset(server, credit: credit, attempt: attempt)
    }

    private static func claudeLoggedIn(_ executable: URL?) async -> Bool {
        (try? await ClaudeAuth.status(executable: executable).loggedIn) ?? true
    }
}
