import Foundation

public struct UsageCueBook: Sendable, Equatable {
    public enum Kind: String, Sendable, Hashable {
        case fiveHour = "5h"
        case weekly = "7d"
    }

    public struct Limit: Sendable, Hashable {
        public var kind: Kind
        public var scope: String?

        public init(_ kind: Kind, scope: String? = nil) {
            self.kind = kind
            self.scope = scope
        }

        public init?(minutes: Int, scope: String?) {
            switch minutes {
            case 300: self.init(.fiveHour, scope: scope)
            case 10080: self.init(.weekly, scope: scope)
            default: return nil
            }
        }

        var key: String { scope.map { kind.rawValue + ":" + $0 } ?? kind.rawValue }
    }

    public struct Reading: Sendable, Equatable {
        public var limit: Limit
        public var used: Double
        public var resetsAt: Date?

        public init(_ limit: Limit, used: Double, resetsAt: Date?) {
            self.limit = limit
            self.used = used
            self.resetsAt = resetsAt
        }
    }

    public struct Track: Sendable, Equatable {
        public var used: Double
        public var step: Int?
        public var resetsAt: Date?
    }

    public struct Cue: Sendable, Equatable {
        public var limit: Limit
        public var step: Int
        public var resetsAt: Date?
        public var fiveHour: Double?
        public var weekly: Double?

        public var atLimit: Bool { step >= 100 }
    }

    public static let first = 80
    public static let stride = 5
    public static let slack: TimeInterval = 600
    public static let fall: Double = 5

    public private(set) var tracks: [String: [Limit: Track]] = [:]
    public private(set) var dismissed: [String: Int]

    public init(dismissed: [String: Int] = [:]) {
        self.dismissed = dismissed
    }

    public static func step(_ used: Double) -> Int? {
        guard used.isFinite, used >= Double(first) - 1e-9 else { return nil }
        let step = Int(((used + 1e-9) / Double(stride)).rounded(.down)) * stride
        return min(max(step, first), 100)
    }

    @discardableResult
    public mutating func take(_ account: String, _ readings: [Reading]) -> [(limit: Limit, step: Int)] {
        var risen: [(limit: Limit, step: Int)] = []
        var mine = tracks[account] ?? [:]
        for reading in readings {
            let old = mine[reading.limit]
            let same = old.map { Self.sameWindow($0, reading) } ?? false
            var track: Track
            if let old, same {
                track = old
                track.used = max(old.used, reading.used)
                track.resetsAt = reading.resetsAt ?? old.resetsAt
                track.step = [old.step, Self.step(reading.used)].compactMap { $0 }.max()
            } else {
                track = Track(used: reading.used, step: Self.step(reading.used), resetsAt: reading.resetsAt)
                if old != nil { forget(account, reading.limit) }
            }
            if let step = track.step, !same || step > (old?.step ?? 0) {
                risen.append((reading.limit, step))
            }
            mine[reading.limit] = track
        }
        tracks[account] = mine
        return risen
    }

    public func cue(_ account: String, now: Date) -> Cue? {
        let live = (tracks[account] ?? [:]).filter { Self.live($0.value, now: now) }
        let shown = live.compactMap { limit, track -> (limit: Limit, track: Track, step: Int)? in
            guard let step = track.step else { return nil }
            if let hid = dismissedStep(account, limit, track.resetsAt), hid >= step { return nil }
            return (limit, track, step)
        }
        .max { a, b in
            if a.step != b.step { return a.step < b.step }
            if a.limit.kind != b.limit.kind { return a.limit.kind == .fiveHour }
            if a.track.used != b.track.used { return a.track.used < b.track.used }
            return a.limit.key > b.limit.key
        }
        guard let shown else { return nil }
        func fill(_ kind: Kind) -> Double? {
            live.filter { $0.key.kind == kind }.map { min(max($0.value.used / 100, 0), 1) }.max()
        }
        return Cue(limit: shown.limit, step: shown.step, resetsAt: shown.track.resetsAt, fiveHour: fill(.fiveHour), weekly: fill(.weekly))
    }

    @discardableResult
    public mutating func dismiss(_ account: String, now: Date) -> [(limit: Limit, step: Int)] {
        var hid: [(limit: Limit, step: Int)] = []
        for (limit, track) in tracks[account] ?? [:] where Self.live(track, now: now) {
            guard let step = track.step else { continue }
            for key in dismissed.keys where matches(key, account, limit, track.resetsAt) { dismissed[key] = nil }
            dismissed[Self.key(account, limit, track.resetsAt)] = step
            hid.append((limit, step))
        }
        return hid
    }

    @discardableResult
    public mutating func prune(now: Date) -> Bool {
        let ended = dismissed.keys.filter { key in
            guard let seconds = key.split(separator: "|").last.flatMap({ Double($0) }) else { return false }
            return Date(timeIntervalSince1970: seconds).addingTimeInterval(Self.slack) < now
        }
        for key in ended { dismissed[key] = nil }
        return !ended.isEmpty
    }

    public func nextEnd(after now: Date) -> Date? {
        tracks.values.flatMap(\.values).compactMap { $0.step == nil ? nil : $0.resetsAt }.filter { $0 > now }.min()
    }

    func dismissedStep(_ account: String, _ limit: Limit, _ resetsAt: Date?) -> Int? {
        dismissed.filter { matches($0.key, account, limit, resetsAt) }.values.max()
    }

    static func key(_ account: String, _ limit: Limit, _ resetsAt: Date?) -> String {
        [account, limit.key, resetsAt.map { String(Int($0.timeIntervalSince1970.rounded())) } ?? "-"].joined(separator: "|")
    }

    private func matches(_ key: String, _ account: String, _ limit: Limit, _ resetsAt: Date?) -> Bool {
        let prefix = account + "|" + limit.key + "|"
        guard key.hasPrefix(prefix) else { return false }
        let rest = key.dropFirst(prefix.count)
        guard let resetsAt else { return rest == "-" }
        guard let seconds = Double(rest) else { return false }
        return abs(seconds - resetsAt.timeIntervalSince1970) <= Self.slack
    }

    private mutating func forget(_ account: String, _ limit: Limit) {
        let prefix = account + "|" + limit.key + "|"
        for key in dismissed.keys where key.hasPrefix(prefix) { dismissed[key] = nil }
    }

    static func sameWindow(_ track: Track, _ reading: Reading) -> Bool {
        if let a = track.resetsAt, let b = reading.resetsAt, abs(a.timeIntervalSince(b)) > slack { return false }
        return reading.used >= track.used - fall
    }

    static func live(_ track: Track, now: Date) -> Bool { track.resetsAt.map { $0 > now } ?? true }
}

extension UsageCueBook {
    public static let defaultsKey = "usageCueDismissed"

    public static func load(_ defaults: UserDefaults, now: Date = Date()) -> UsageCueBook {
        let saved = (defaults.dictionary(forKey: defaultsKey) ?? [:]).compactMapValues { ($0 as? NSNumber)?.intValue }
        var book = UsageCueBook(dismissed: saved)
        if book.prune(now: now) { book.save(defaults) }
        return book
    }

    public func save(_ defaults: UserDefaults) {
        if dismissed.isEmpty {
            defaults.removeObject(forKey: Self.defaultsKey)
        } else {
            defaults.set(dismissed, forKey: Self.defaultsKey)
        }
    }
}

extension UsageCueBook.Reading {
    public static func from(_ snapshot: PlanSnapshot?) -> [Self] {
        (snapshot?.windows ?? []).compactMap { window in
            UsageCueBook.Limit(minutes: window.minutes, scope: window.limit).map { Self($0, used: window.used, resetsAt: window.resetsAt) }
        }
    }

    public static func from(_ reading: PlanReading) -> [Self] {
        guard reading.account.access == .plan else { return [] }
        return (reading.limits?.bars ?? []).compactMap { bar in
            guard bar.idle != true, let window = bar.window, let limit = UsageCueBook.Limit(minutes: Int((window / 60).rounded()), scope: bar.scope) else {
                return nil
            }
            return Self(limit, used: bar.used, resetsAt: bar.resetsAt)
        }
    }
}
