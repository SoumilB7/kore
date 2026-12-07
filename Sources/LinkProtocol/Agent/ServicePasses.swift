import AgentTools
import Foundation
import KoreTrust

/// A service's pass and its approval (`ServiceApproval`), on the machine it works on, Mac or box:
/// made only from an owner device's Allow, checked at every send. A file whose approval doesn't
/// check sends nothing, whatever pass it holds; a same-user program can write one, never sign one
/// (on a box: the owner's devices' keys aren't there at all).
package enum ServicePasses {
    package enum Checked: Equatable, Sendable {
        /// Approved, for this machine, and the pass is its own.
        case sends(ServiceGrant)
        /// No file of that name, or another pass.
        case none
        /// A file whose approval doesn't check: why, for the log.
        case unapproved(String)
    }

    /// The grant `name` names, if `pass` is its own and its approval checks.
    package static func check(_ store: ServiceGrantStore, name: String, pass: String, machine: UUID, key: (UUID) -> Data?) -> Checked {
        guard let grant = store.load(name) else { return store.names().contains(name) ? .unapproved("unreadable") : .none }
        if let why = unapproved(grant, machine: machine, key: key) { return .unapproved(why) }
        // Revoked or replaced here once, or older than one that was: a copy put back sends nothing.
        if store.isRevoked(grant) { return .unapproved("revoked") }
        guard !pass.isEmpty, ServiceGrant.same(ServiceApproval.hash(pass), grant.passHash) else { return .none }
        return .sends(grant)
    }

    /// Why `grant`'s approval doesn't check (nil: it does): made for another machine, signed by
    /// no owner device this one knows, or not by the one it names.
    package static func unapproved(_ grant: ServiceGrant, machine: UUID, key: (UUID) -> Data?) -> String? {
        guard let approval = grant.approval else { return "unsigned" }
        guard approval.machine == machine else { return "another machine's" }
        guard let signer = key(approval.by) else { return "unknown signer" }
        guard let signature = Data(base64Encoded: grant.signature), approval.verify(signature, key: signer) else { return "bad signature" }
        return nil
    }

    /// A request as the owner device is asked to sign it, with a fresh pass: `by` is the
    /// device that answers.
    package static func asked(_ request: ServiceRequest, to: String?, machine: UUID, now: Date) -> (approval: ServiceApproval, pass: String) {
        let pass = ServiceGrantStore.secret()
        let approval = ServiceApproval(
            name: request.name, machine: machine, to: to, from: request.from, passHash: ServiceApproval.hash(pass), made: Int(now.timeIntervalSince1970),
            by: UUID(uuid: UUID_NULL))
        return (approval, pass)
    }

    /// A pass with no `--from`, said plainly on the card.
    package static let anyProgramLine = "Any program running as you can use this pass"

    /// The card's lines: where it sends and from what.
    package static func cardNote(_ approval: ServiceApproval, toTitle: String?, machineName: String, replaces: Bool) -> String {
        let to = approval.to.map { id in toTitle.map { "\u{201C}\($0)\u{201D}" } ?? "chat \(ShortID.of(id))" } ?? "any chat"
        let from = approval.from.map { " from \($0)" } ?? ""
        return "Sends messages into \(to) on \(machineName)\(from), as any chat may. " + (approval.from == nil ? anyProgramLine + ". " : "")
            + (replaces ? "It replaces the service of that name: its old pass stops." : "Revoke it there any time.")
    }
}

/// The null UUID, for an approval not signed yet.
private let UUID_NULL: uuid_t = (0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0)

extension ServiceGrant {
    /// What the owner allowed, as it was signed; nil for a file that doesn't say it.
    package var approval: ServiceApproval? {
        guard let machine = UUID(uuidString: machine), let by = UUID(uuidString: by), !signature.isEmpty else { return nil }
        return ServiceApproval(name: name, machine: machine, to: to, from: from, passHash: passHash, made: created, by: by)
    }

    /// The pass the owner allowed: `approval` signed by `approval.by`.
    package init(_ approval: ServiceApproval, pass: String, toTitle: String?, signature: Data) {
        self.init(
            name: approval.name, secret: pass, to: approval.to, toTitle: toTitle, from: approval.from, machine: approval.machine.uuidString.lowercased(),
            passHash: approval.passHash, created: approval.made, by: approval.by.uuidString.lowercased(), signature: signature.base64EncodedString())
    }
}

/// A machine's services' limits, the same on a Mac and a box. A service's every send counts once,
/// sent or refused, against its own minute and the machine's; a try with no good pass (a wrong
/// one, a name with no grant, a caller that isn't the service's program) counts against the
/// process that tried, never against a service or the machine: a program can't try without end,
/// nor spend a real service's minute.
package struct ServiceLimits: Sendable {
    /// Each service's messages a minute, as a chat's (`ArsenalRules.sendsPerMinute`).
    package static let perMinute = ArsenalRules.sendsPerMinute
    /// All services' together: making more services doesn't make more room.
    package static let machinePerMinute = 30
    /// Chats a service opens (a closed one, one from History) a minute: each costs memory.
    package static let opensPerMinute = 2
    /// Services a machine keeps at most.
    package static let most = 32
    /// Failed tries a minute from one process.
    package static let failuresPerMinute = 10
    /// A burst of refusals is one journal line, then one a minute with how many more.
    package static let refusalQuiet: TimeInterval = 60

    private var each: [String: RateLimiter] = [:]
    private var failures: [Int32: RateLimiter] = [:]
    private var all = RateLimiter(limit: machinePerMinute, per: 60)
    private var opens: [String: RateLimiter] = [:]
    private var refused: [String: (since: Date, more: Int)] = [:]

    package init() {}

    /// Whether `caller` may try now: when its next try frees up, if it failed too often.
    package func blocked(_ caller: Int32, at now: Date) -> Date? { failures[caller]?.nextFree(at: now) }

    /// A failed try by `caller`.
    package mutating func failed(_ caller: Int32, at now: Date) {
        var mine = failures[caller] ?? RateLimiter(limit: Self.failuresPerMinute, per: 60)
        _ = mine.take(at: now)
        // Bounded: processes come and go; a full table starts again.
        if failures[caller] == nil, failures.count >= 256 { failures = [:] }
        failures[caller] = mine
    }

    /// One send by the service `key`, its pass good: when the next frees up if there's no room
    /// (nothing taken), nil once it's taken.
    package mutating func attempt(_ key: String, at now: Date) -> Date? {
        var mine = each[key] ?? RateLimiter(limit: Self.perMinute, per: 60)
        if let free = [mine.nextFree(at: now), all.nextFree(at: now)].compactMap({ $0 }).max() { return free }
        _ = mine.take(at: now)
        _ = all.take(at: now)
        each[key] = mine
        return nil
    }

    /// One chat opened for `name`: when the next frees up if there's no room, nil once taken.
    package mutating func open(_ name: String, at now: Date) -> Date? {
        var mine = opens[name] ?? RateLimiter(limit: Self.opensPerMinute, per: 60)
        if let free = mine.nextFree(at: now) { return free }
        _ = mine.take(at: now)
        opens[name] = mine
        return nil
    }

    /// A refusal for `key` (a service's name, or a process's `pid:<n>`): the number left out of the
    /// journal since its last line, when this one should be written; nil inside a burst (counted).
    package mutating func refusal(_ key: String, at now: Date) -> Int? {
        if let last = refused[key], now.timeIntervalSince(last.since) < Self.refusalQuiet {
            refused[key] = (last.since, last.more + 1)
            return nil
        }
        let more = refused[key]?.more ?? 0
        // Bounded.
        if refused.count > 256 { refused = [:] }
        refused[key] = (now, 0)
        return more
    }
}
