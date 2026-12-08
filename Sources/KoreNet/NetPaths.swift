import Foundation
import KoreTrust
import Synchronization

/// The services a KoreNet port serves, by the name a hello asks for; any other name is refused.
package struct ServiceTable: Sendable {
    package struct Entry: Sendable, Equatable {
        package var policy: PolicyTable.Service
        /// The queue the policy table is asked about when the session opens.
        package var queue: PolicyTable.Queue
    }

    package var entries: [String: Entry]

    package init(_ entries: [String: Entry]) { self.entries = entries }

    /// v1: the link (ctl connection) and the bulk pipe.
    package static let v1 = ServiceTable([
        "link": Entry(policy: .link, queue: .interactive),
        "pipe": Entry(policy: .pipe, queue: .bulk),
    ])

    package subscript(name: String) -> Entry? { entries[name] }
}

/// The ways from this device to another, best first (phase 18 §1 "Liveness"): the tailnet, then
/// SSH `attach` (Mac → box only). Redial backoff 1, 2, 5, 10, 30, 60 s; a peer seen online on
/// the bus redials at once.
package enum NetPaths {
    package static let order: [Binding.Route] = [.tailnet, .ssh]

    /// The routes to try, in order, among those this pair has.
    package static func ordered(_ available: Set<Binding.Route>) -> [Binding.Route] { order.filter(available.contains) }

    /// Whether a new session on `incoming` replaces one up on `existing` for the same device: a
    /// tailnet hello replaces a zombie SSH attach, never the reverse; the same route replaces
    /// (the device reconnected).
    package static func replaces(incoming: Binding.Route, existing: Binding.Route) -> Bool {
        incoming == existing || (incoming == .tailnet && existing == .ssh)
    }

    package struct Backoff: Sendable, Equatable {
        package static let steps: [TimeInterval] = [1, 2, 5, 10, 30, 60]
        package private(set) var attempt = 0

        package init() {}

        /// The wait before the next dial.
        package mutating func next() -> TimeInterval {
            defer { attempt += 1 }
            return Self.steps[min(attempt, Self.steps.count - 1)]
        }

        /// Connected (or the peer came online): the next failure starts over.
        package mutating func reset() { attempt = 0 }
    }
}

/// Resume tickets a server hands out in welcomes: one live ticket per device, spent when a hello
/// presents it.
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

    /// Whether `ticket` is the device's live one; spent either way.
    package func redeem(_ ticket: Data, for device: UUID) -> Bool {
        live.withLock { $0.removeValue(forKey: device) } == ticket
    }
}

/// Pre-auth connections per source address: at most `perMinute` in any 60 s, judged on the
/// injected clock. What it gives back is bounded too, so no device the book holds can spend the
/// room every other device needs (Edge Cases NG-1, 2026-12-06).
package final class PreAuthLimiter: Sendable {
    package static let perMinute = 3
    package static let maxSources = 1024
    /// Handshakes under way at once from one source address, and from one node key.
    package static let atOnce = 2
    /// Proven links given back a minute per source: a Mac following a box between its nodes
    /// dials it a few times a minute; one churning without end spends its three.
    package static let provenPerMinute = 30
    /// Timeouts of a node the book holds given back a minute per source: the owner's phone on
    /// mobile data ran out of time three times in five minutes.
    package static let slowPerMinute = 1

    /// Why a connection costs its source nothing.
    package enum Refund: Sendable {
        /// Closed without a word (Kore's "is it there?" probe): it held nothing.
        case probe
        /// A node the book holds, not paused, that ran out of time.
        case slow
        /// Proven as a device the book holds, not paused.
        case proven
    }

    private struct Seen {
        var admitted: [String: [Date]] = [:]
        var slow: [String: [Date]] = [:]
        var proven: [String: [Date]] = [:]
    }
    private let seen = Mutex(Seen())
    private let clock: @Sendable () -> Date
    /// Handshakes under way at once per source and per node here (`atOnce`; tests on loopback,
    /// where every source is one address, lift it).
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

    /// Gives back the last admission of `source`, within what `why` allows a minute; whether it
    /// did.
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
