import Foundation
import KoreCore

package struct AccountUsage: Codable, Sendable, Equatable {
    package struct Limit: Codable, Sendable, Equatable {
        package var kind: String
        package var used: Int
        package var resetsAt: Int64?

        package init(kind: String, used: Int, resetsAt: Int64?) {
            self.kind = kind
            self.used = used
            self.resetsAt = resetsAt
        }
    }

    package var login: String
    package var email: String?
    package var active: Bool
    package var plan: String?
    package var limits: [Limit]

    package init(login: String, email: String?, active: Bool, plan: String?, limits: [Limit]) {
        self.login = login
        self.email = email
        self.active = active
        self.plan = plan
        self.limits = limits
    }

    package static func limits(_ readings: [UsageCueBook.Reading]) -> [Limit] {
        var out: [String: Limit] = [:]
        for reading in readings where reading.limit.scope == nil {
            let limit = Limit(kind: reading.limit.kind.rawValue, used: whole(reading.used), resetsAt: reading.resetsAt.map(ms))
            out[limit.kind] = merge(out[limit.kind], limit)
        }
        return ordered(out)
    }

    package static func limits(_ tracks: [UsageCueBook.Limit: UsageCueBook.Track]) -> [Limit] {
        limits(tracks.map { UsageCueBook.Reading($0.key, used: $0.value.used, resetsAt: $0.value.resetsAt) })
    }

    package static func merge(_ a: [Limit], _ b: [Limit]) -> [Limit] {
        var out: [String: Limit] = [:]
        for limit in a + b { out[limit.kind] = merge(out[limit.kind], limit) }
        return ordered(out)
    }

    private static func merge(_ old: Limit?, _ new: Limit) -> Limit {
        guard let old else { return new }
        switch (old.resetsAt, new.resetsAt) {
        case (let a?, let b?) where abs(a - b) > slack: return a > b ? old : new
        default:
            var kept = old.used >= new.used ? old : new
            kept.resetsAt = kept.resetsAt ?? old.resetsAt ?? new.resetsAt
            return kept
        }
    }

    static let slack = Int64(UsageCueBook.slack * 1000)

    private static func ordered(_ limits: [String: Limit]) -> [Limit] {
        [UsageCueBook.Kind.fiveHour.rawValue, UsageCueBook.Kind.weekly.rawValue].compactMap { limits[$0] }
    }

    static func whole(_ used: Double) -> Int { used.isFinite ? max(Int(used.rounded()), 0) : 0 }

    static func ms(_ date: Date) -> Int64 { Int64(date.timeIntervalSince1970.rounded()) * 1000 }

    package static func mask(_ email: String) -> String {
        guard let at = email.firstIndex(of: "@") else { return String(email.prefix(2)) + "••••" }
        let domain = email[email.index(after: at)...]
        guard let dot = domain.lastIndex(of: "."), dot > domain.startIndex else {
            return String(email[..<at].prefix(2)) + "••••@••" + String(domain.suffix(2))
        }
        return String(email[..<at].prefix(2)) + "••••@••" + String(domain[..<dot].suffix(2)) + domain[dot...]
    }

    package static func pill(plan: String?, perToken: Bool) -> String? {
        if perToken { return "API" }
        guard var plan = plan?.trimmingCharacters(in: .whitespaces), !plan.isEmpty else { return nil }
        for product in ["Claude ", "ChatGPT "] where plan.hasPrefix(product) { plan.removeFirst(product.count) }
        return plan.isEmpty ? nil : plan
    }

    package static func pill(_ reading: PlanReading) -> String? {
        if case .perToken = reading.account.access { return pill(plan: reading.account.plan, perToken: true) }
        return pill(plan: reading.account.plan, perToken: false)
    }
}
