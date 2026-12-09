import Foundation
import KoreTrust
import Synchronization

package struct ServiceTable: Sendable {
    package struct Entry: Sendable, Equatable {
        package var policy: PolicyTable.Service
        package var queue: PolicyTable.Queue
    }

    package var entries: [String: Entry]

    package init(_ entries: [String: Entry]) { self.entries = entries }

    package static let v1 = ServiceTable([
        "link": Entry(policy: .link, queue: .interactive),
        "pipe": Entry(policy: .pipe, queue: .bulk),
    ])

    package subscript(name: String) -> Entry? { entries[name] }
}

package enum NetPaths {
    package static let order: [Binding.Route] = [.tailnet, .ssh]

    package static func ordered(_ available: Set<Binding.Route>) -> [Binding.Route] { order.filter(available.contains) }

    package static func replaces(incoming: Binding.Route, existing: Binding.Route) -> Bool {
        incoming == existing || (incoming == .tailnet && existing == .ssh)
    }

    package struct Backoff: Sendable, Equatable {
        package static let steps: [TimeInterval] = [1, 2, 5, 10, 30, 60]
        package private(set) var attempt = 0

        package init() {}

        package mutating func next() -> TimeInterval {
            defer { attempt += 1 }
            return Self.steps[min(attempt, Self.steps.count - 1)]
        }

        package mutating func reset() { attempt = 0 }
    }
}

package final class ResumeTickets: Sendable {
    package static let size = 16
    private let live = Mutex<[UUID: Data]>([:])
    private let random: @Sendable (Int) -> Data

    package init(random: @escaping @Sendable (Int) -> Data = { secureRandom($0) }) { self.random = random }

    package func issue(for device: UUID) -> Data {
        let ticket = random(Self.size)
        live.withLock { $0[device] = ticket }
        return ticket
    }

    package func redeem(_ ticket: Data, for device: UUID) -> Bool {
        live.withLock { $0.removeValue(forKey: device) } == ticket
    }
}

package final class PreAuthLimiter: Sendable {
    package static let perMinute = 3
    static let maxSources = 1024
    package static let atOnce = 2
    static let provenPerMinute = 30
    static let slowPerMinute = 1

    package enum Refund: Sendable {
        case probe
        case slow
        case proven
    }

    private struct Seen {
        var admitted: [String: [Date]] = [:]
        var slow: [String: [Date]] = [:]
        var proven: [String: [Date]] = [:]
    }
    private let seen = Mutex(Seen())
    private let clock: @Sendable () -> Date
    package let atOnce: Int

    package init(clock: @escaping @Sendable () -> Date = { Date() }, atOnce: Int = PreAuthLimiter.atOnce) {
        self.clock = clock
        self.atOnce = atOnce
    }

    package func admit(_ source: String) -> Bool {
        let now = clock()
        return seen.withLock { all in
            var times = Self.recent(all.admitted[source], now)
            guard times.count < Self.perMinute else {
                all.admitted[source] = times
                return false
            }
            times.append(now)
            all.admitted[source] = times
            if all.admitted.count > Self.maxSources {
                all.admitted = all.admitted.filter { !Self.recent($0.value, now).isEmpty }
                all.slow = all.slow.filter { !Self.recent($0.value, now).isEmpty }
                all.proven = all.proven.filter { !Self.recent($0.value, now).isEmpty }
            }
            return true
        }
    }

    @discardableResult
    package func refund(_ source: String, _ why: Refund = .probe) -> Bool {
        let now = clock()
        return seen.withLock { all in
            guard var times = all.admitted[source], !times.isEmpty else { return false }
            switch why {
            case .probe:
                break
            case .slow:
                let given = Self.recent(all.slow[source], now)
                guard given.count < Self.slowPerMinute else { return false }
                all.slow[source] = given + [now]
            case .proven:
                let given = Self.recent(all.proven[source], now)
                guard given.count < Self.provenPerMinute else { return false }
                all.proven[source] = given + [now]
            }
            times.removeLast()
            all.admitted[source] = times.isEmpty ? nil : times
            return true
        }
    }

    private static func recent(_ times: [Date]?, _ now: Date) -> [Date] {
        (times ?? []).filter { now.timeIntervalSince($0) < 60 }
    }
}
