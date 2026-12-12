import Foundation

public enum UsageAttribution {}

public struct ClaudeTokens: Sendable, Equatable {
    public var input: Double
    public var output: Double
    public var cacheRead: Double
    public var cacheWrite5m: Double
    public var cacheWrite1h: Double

    public init(input: Double = 0, output: Double = 0, cacheRead: Double = 0, cacheWrite5m: Double = 0, cacheWrite1h: Double = 0) {
        self.input = input
        self.output = output
        self.cacheRead = cacheRead
        self.cacheWrite5m = cacheWrite5m
        self.cacheWrite1h = cacheWrite1h
    }

    public func merged(_ other: ClaudeTokens) -> ClaudeTokens {
        ClaudeTokens(
            input: max(input, other.input), output: max(output, other.output), cacheRead: max(cacheRead, other.cacheRead),
            cacheWrite5m: max(cacheWrite5m, other.cacheWrite5m), cacheWrite1h: max(cacheWrite1h, other.cacheWrite1h))
    }
}

extension UsageAttribution {
    struct Prices: Equatable {
        let input: Double
        let output: Double
        let cacheRead: Double
    }

    static func prices(_ model: String) -> Prices {
        let id = model.lowercased()
        let version = Self.version(id)
        if id.contains("opus") { return version >= 5.5 ? Prices(input: 4, output: 20, cacheRead: 0.2) : Prices(input: 5, output: 25, cacheRead: 0.5) }
        if id.contains("fable") { return version >= 5.1 ? Prices(input: 10, output: 50, cacheRead: 0.25) : Prices(input: 10, output: 50, cacheRead: 1) }
        if id.contains("sonnet") { return Prices(input: 2, output: 10, cacheRead: 0.2) }
        if id.contains("haiku") { return Prices(input: 0.1, output: 0.5, cacheRead: 0.01) }
        return Prices(input: 3, output: 15, cacheRead: 0.3)
    }

    static func version(_ id: String) -> Double {
        let parts = id.split(whereSeparator: { $0 == "-" || $0 == "." || $0 == "_" })
        guard let first = parts.firstIndex(where: { Int($0) != nil && $0.count <= 2 }), let major = Int(parts[first]) else { return 0 }
        let next = parts.index(after: first)
        let minor = next < parts.endIndex && parts[next].count <= 2 ? Int(parts[next]) ?? 0 : 0
        return Double(major) + Double(minor) / 10
    }

    public static func units(_ tokens: ClaudeTokens, model: String) -> Double {
        let price = prices(model)
        return tokens.input * price.input + tokens.output * price.output + tokens.cacheRead * price.cacheRead
            + tokens.cacheWrite5m * price.input * 1.25 + tokens.cacheWrite1h * price.input * 2
    }

    public static func codexUnits(input: Double, cached: Double, output: Double) -> Double {
        max(input - cached, 0) + cached * 0.1 + output * 8
    }
}

extension UsageAttribution {
    static func isScratch(_ cwd: String?) -> Bool {
        guard let cwd else { return false }
        return cwd.contains("/KoreDev/") || cwd.contains("/KoreBench") || cwd.hasPrefix("/tmp/") || cwd.hasPrefix("/private/tmp/")
            || cwd.hasPrefix("/private/var/folders/") || cwd.hasPrefix("/var/folders/")
    }

    public static func isKore(sdk: Bool, session: String, cwd: String?, at time: Date, known: KoreSessions.Known) -> Bool {
        guard sdk else { return false }
        if known.contains("claude", session) { return true }
        guard let since = known.since else { return !isScratch(cwd) }
        return time < since && !isScratch(cwd)
    }
}

public struct UsageCopy<Value: Sendable>: Sendable {
    public var key: UInt64
    var born: Date
    public var time: Date
    public var value: Value

    public init(key: UInt64, born: Date, time: Date, value: Value) {
        self.key = key
        self.born = born
        self.time = time
        self.value = value
    }
}

extension UsageAttribution {
    public static func dedupe<Value>(_ copies: [UsageCopy<Value>], merge: (Value, Value) -> Value) -> [UsageCopy<Value>] {
        var index: [UInt64: Int] = [:]
        var out: [UsageCopy<Value>] = []
        out.reserveCapacity(copies.count)
        for copy in copies {
            guard let at = index[copy.key] else {
                index[copy.key] = out.count
                out.append(copy)
                continue
            }
            let kept = out[at]
            let (owner, other) = copy.born < kept.born ? (copy, kept) : (kept, copy)
            var merged = owner
            merged.value = merge(owner.value, other.value)
            merged.time = min(kept.time, copy.time)
            out[at] = merged
        }
        return out
    }

    public static func key(_ bytes: some Sequence<UInt8>) -> UInt64 {
        var hash: UInt64 = 0xcbf2_9ce4_8422_2325
        for byte in bytes {
            hash ^= UInt64(byte)
            hash = hash &* 0x0000_0100_0000_01b3
        }
        return hash
    }

    public static func key(_ text: String) -> UInt64 { key(text.utf8) }
}

public struct UsageRequest: Sendable, Equatable {
    public var time: Date
    public var chat: String
    public var agent: String?
    public var folder: String?
    public var model: String
    public var units: Double
    public var kore: Bool
    public var limit: String?
    public var windows: [Tag]

    public struct Tag: Sendable, Equatable {
        public var minutes: Int
        public var resetsAt: Date

        public init(minutes: Int, resetsAt: Date) {
            self.minutes = minutes
            self.resetsAt = resetsAt
        }
    }

    public init(
        time: Date, chat: String, agent: String? = nil, folder: String? = nil, model: String = "", units: Double, kore: Bool,
        limit: String? = nil, windows: [Tag] = []
    ) {
        self.time = time
        self.chat = chat
        self.agent = agent
        self.folder = folder
        self.model = model
        self.units = units
        self.kore = kore
        self.limit = limit
        self.windows = windows
    }
}

public struct UsagePoint: Sendable, Equatable {
    public var time: Date
    public var used: Double
    public var before: String?

    public init(time: Date, used: Double, before: String? = nil) {
        self.time = time
        self.used = used
        self.before = before
    }
}

public struct UsageWindow: Sendable, Equatable {
    public var minutes: Int
    public var resetsAt: Date
    public var limit: String?
    public var used: Double

    public init(minutes: Int, resetsAt: Date, limit: String? = nil, used: Double) {
        self.minutes = minutes
        self.resetsAt = resetsAt
        self.limit = limit
        self.used = used
    }

    public var start: Date { resetsAt.addingTimeInterval(-Double(minutes) * 60) }
}

public struct UsageSpan: Sendable, Equatable {
    public var from: Date
    public var to: Date
    public var points: Double

    public init(from: Date, to: Date, points: Double) {
        self.from = from
        self.to = to
        self.points = points
    }
}

public struct ChatShare: Sendable, Equatable, Identifiable {
    public var id: String
    public var folder: String?
    public var title: String?
    public var points: Double
    public var agents: Int
    public var agentPoints: Double
    public var box: String?

    public init(id: String, folder: String? = nil, points: Double, agents: Int = 0, agentPoints: Double = 0, box: String? = nil) {
        self.id = id
        self.folder = folder
        self.points = points
        self.agents = agents
        self.agentPoints = agentPoints
        self.box = box
    }
}

public struct PlanSurface: Sendable, Equatable, Codable {
    public var name: String
    public var points: Double
    public var estimated: Bool

    public init(name: String, points: Double, estimated: Bool = false) {
        self.name = name
        self.points = points
        self.estimated = estimated
    }
}

public struct KoreShare: Sendable, Equatable {
    public var used: Double
    public var kore: Double
    public var chats: [ChatShare]
    public var clamped: Bool
    public var measured: Bool
    public var surfaces: [PlanSurface]
    public var elsewhere: [UsageSpan] = []

    public init(used: Double, kore: Double, chats: [ChatShare] = [], clamped: Bool = false, measured: Bool = false, surfaces: [PlanSurface] = []) {
        self.used = used
        self.kore = kore
        self.chats = chats
        self.clamped = clamped
        self.measured = measured
        self.surfaces = surfaces
    }

    public var outside: Double { max(used - kore, 0) }

    public var boxes: [(box: String, points: Double)] {
        var sums: [String: Double] = [:]
        for chat in chats { if let box = chat.box { sums[box, default: 0] += chat.points } }
        return sums.map { ($0.key, $0.value) }.sorted { $0.points == $1.points ? $0.box < $1.box : $0.points > $1.points }
    }
}

extension UsageAttribution {
    public static func inWindow(_ requests: [UsageRequest], _ window: UsageWindow, now: Date, scope: String? = nil, slack: TimeInterval = 1800)
        -> [UsageRequest]
    {
        let (start, end) = (window.start, min(now, window.resetsAt))
        let model = scope?.lowercased()
        return requests.filter { request in
            guard request.time >= start, request.time <= end else { return false }
            if let model { return request.model.lowercased().contains(model) }
            guard request.limit == window.limit else { return false }
            guard let tag = request.windows.first(where: { $0.minutes == window.minutes }) else { return true }
            return abs(tag.resetsAt.timeIntervalSince(window.resetsAt)) <= slack
        }
    }

    static let resetDrop: Double = 15

    public struct Split: Sendable, Equatable {
        public var points: [Double]
        public var elsewhere: Double
        public var spans: [UsageSpan]
    }

    struct Interval {
        var from: Date
        var to: Date
        var taken: [Int]
        var units: Double
        var rise: Double
    }

    public static func split(_ requests: [UsageRequest], points: [UsagePoint], window: UsageWindow, now: Date) -> Split {
        let end = min(now, window.resetsAt)
        var marks = [UsagePoint(time: window.start, used: 0)]
        marks += points.filter { $0.time > window.start && $0.time < end }.sorted { $0.time < $1.time }
        marks.append(UsagePoint(time: end, used: window.used))
        let times = placed(requests, after: marks)
        let order = requests.indices.sorted { times[$0] < times[$1] }
        var intervals: [Interval] = []
        intervals.reserveCapacity(marks.count)
        var next = 0
        var highest = 0.0
        for (from, to) in zip(marks, marks.dropFirst()) {
            var taken: [Int] = []
            while next < order.count, times[order[next]] <= to.time {
                if times[order[next]] >= from.time { taken.append(order[next]) }
                next += 1
            }
            if to.used < highest - resetDrop {
                intervals.removeAll()
                highest = 0
            }
            let rise = max(to.used - highest, 0)
            highest = max(highest, to.used)
            let units = taken.reduce(0.0) { $0 + requests[$1].units }
            intervals.append(Interval(from: from.time, to: to.time, taken: taken, units: units, rise: rise))
        }
        var shares = [Double](repeating: 0, count: requests.count)
        var spans: [UsageSpan] = []
        var elsewhere = 0.0
        for interval in intervals where interval.rise > 0 {
            guard !interval.taken.isEmpty else {
                elsewhere += interval.rise
                spans.append(UsageSpan(from: interval.from, to: interval.to, points: interval.rise))
                continue
            }
            for index in interval.taken {
                shares[index] += interval.units > 0 ? interval.rise * requests[index].units / interval.units : interval.rise / Double(interval.taken.count)
            }
        }
        return Split(points: shares, elsewhere: elsewhere, spans: spans)
    }

    static let reportLag: TimeInterval = 30

    static func placed(_ requests: [UsageRequest], after marks: [UsagePoint]) -> [Date] {
        var times = requests.map(\.time)
        let reports = marks.filter { $0.before != nil }
        guard !reports.isEmpty else { return times }
        var byChat: [String: [Int]] = [:]
        for (index, request) in requests.enumerated() where request.agent == nil { byChat[request.chat, default: []].append(index) }
        for report in reports {
            guard let chat = report.before, let mine = byChat[chat] else { continue }
            let due = mine.filter { requests[$0].time <= report.time && requests[$0].time >= report.time.addingTimeInterval(-reportLag) }
            guard let latest = due.max(by: { requests[$0].time < requests[$1].time }) else { continue }
            times[latest] = max(times[latest], report.time.addingTimeInterval(0.001))
        }
        return times
    }

    public static func clamp(_ kore: Double, chats: [ChatShare], used: Double, cap: Double? = nil) -> (kore: Double, chats: [ChatShare], clamped: Bool) {
        let limit = max(min(used, cap ?? used), 0)
        guard kore > limit, kore > 0 else { return (kore, chats, false) }
        let scale = limit / kore
        let scaled = chats.map { chat in
            var chat = chat
            chat.points *= scale
            chat.agentPoints *= scale
            return chat
        }
        return (limit, scaled, true)
    }

    static func rollup(_ requests: [UsageRequest], points: [Double]) -> [ChatShare] {
        var chats: [String: ChatShare] = [:]
        var agents: [String: Set<String>] = [:]
        for (request, share) in zip(requests, points) where request.kore {
            var chat = chats[request.chat] ?? ChatShare(id: request.chat, folder: request.agent == nil ? request.folder : nil, points: 0)
            chat.points += share
            if chat.folder == nil, request.agent == nil { chat.folder = request.folder }
            if let agent = request.agent {
                chat.agentPoints += share
                agents[request.chat, default: []].insert(agent)
            }
            chats[request.chat] = chat
        }
        return chats.values
            .map { chat in
                var chat = chat
                chat.agents = agents[chat.id]?.count ?? 0
                return chat
            }
            .filter { $0.points > 0 }
            .sorted { $0.points == $1.points ? $0.id < $1.id : $0.points > $1.points }
    }

    public static func share(
        _ requests: [UsageRequest], points: [UsagePoint], window: UsageWindow, now: Date, scope: String? = nil, surfaces: [PlanSurface] = [],
        cap: Double? = nil
    ) -> KoreShare {
        let inside = inWindow(requests, window, now: now, scope: scope)
        let pointsInside = points.filter { $0.time > window.start && $0.time < min(now, window.resetsAt) }
        let split = split(inside, points: pointsInside, window: window, now: now)
        let chats = rollup(inside, points: split.points)
        let kore = chats.reduce(0) { $0 + $1.points }
        var cap = cap
        if !surfaces.isEmpty {
            let floor = surfaces.filter { !$0.estimated }.reduce(0) { $0 + $1.points }
            cap = min(cap ?? window.used, max(window.used - floor, 0))
        }
        let clamped = clamp(kore, chats: chats, used: window.used, cap: cap)
        let surfaces = surfaces.map { surface in
            guard surface.estimated else { return surface }
            return PlanSurface(name: surface.name, points: max(surface.points - clamped.kore, 0), estimated: true)
        }
        var share = KoreShare(
            used: window.used, kore: clamped.kore, chats: clamped.chats, clamped: clamped.clamped, measured: !pointsInside.isEmpty,
            surfaces: surfaces)
        share.elsewhere = split.spans
        return share
    }

    public static func surfaces(_ breakdown: JSONValue?, used: Double) -> [PlanSurface] {
        (breakdown?["rows"]?.array ?? []).compactMap { row in
            guard let name = row["display_name"]?.string, let percent = row["percent"]?.double else { return nil }
            return PlanSurface(name: name, points: used * percent / 100, estimated: row["key"]?.string == "claude_code")
        }
    }
}
