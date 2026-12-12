import Foundation

package enum UsageWire {
    package static let since = "usage.since"
    package static let page = "usage.page"

    package struct Since: Codable, Equatable, Sendable {
        package var t = UsageWire.since
        package var id: String
        package var cursor: Int?
        package var plan: Bool?

        package init(id: String, cursor: Int?, plan: Bool? = nil) {
            self.id = id
            self.cursor = cursor
            self.plan = plan
        }
    }

    package struct Page: Codable, Equatable, Sendable {
        package var t = UsageWire.page
        package var id: String
        package var lines: [UsageLine]
        package var cursor: Int
        package var more: Bool

        package init(id: String, lines: [UsageLine], cursor: Int, more: Bool) {
            self.id = id
            self.lines = lines
            self.cursor = cursor
            self.more = more
        }
    }
}

package struct PlanWindowWire: Codable, Equatable, Sendable {
    package var minutes: Int
    package var used: Double
    package var resets: Int64?
    package var limit: String?

    package init(minutes: Int, used: Double, resets: Int64?, limit: String? = nil) {
        (self.minutes, self.used, self.resets, self.limit) = (minutes, used, resets, limit)
    }
}

package struct UsageLine: Codable, Equatable, Sendable {
    package var n: Int
    package var at: Int64
    package var chat: String
    package var provider: String
    package var id: String
    package var model: String?
    package var agent: String?
    package var input: Int
    package var output: Int
    package var cacheRead: Int
    package var cacheWrite5m: Int
    package var cacheWrite1h: Int
    package var acct: String?
    package var plan: [PlanWindowWire]?

    package var isPlan: Bool { plan != nil }

    package init(
        n: Int, at: Int64, chat: String, provider: String, id: String, model: String?, agent: String?, input: Int, output: Int, cacheRead: Int,
        cacheWrite5m: Int, cacheWrite1h: Int, acct: String? = nil, plan: [PlanWindowWire]? = nil
    ) {
        self.n = n
        self.at = at
        self.chat = chat
        self.provider = provider
        self.id = id
        self.model = model
        self.agent = agent
        self.input = input
        self.output = output
        self.cacheRead = cacheRead
        self.cacheWrite5m = cacheWrite5m
        self.cacheWrite1h = cacheWrite1h
        self.acct = acct
        self.plan = plan
    }

    package static func plan(n: Int, at: Int64, provider: String, acct: String, readings: [PlanWindowWire], chat: String? = nil) -> UsageLine {
        UsageLine(
            n: n, at: at, chat: chat ?? "", provider: provider, id: "plan-\(at)-\(n)", model: nil, agent: nil, input: 0, output: 0, cacheRead: 0,
            cacheWrite5m: 0, cacheWrite1h: 0, acct: acct, plan: readings)
    }
}
