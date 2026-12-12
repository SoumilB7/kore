import AgentTools
import Foundation
import KoreTrust

package enum ServicePasses {
    package enum Checked: Equatable, Sendable {
        case sends(ServiceGrant)
        case none
        case unapproved(String)
    }

    package static func check(_ store: ServiceGrantStore, name: String, pass: String, machine: UUID, key: (UUID) -> Data?) -> Checked {
        guard let grant = store.load(name) else { return store.names().contains(name) ? .unapproved("unreadable") : .none }
        if let why = unapproved(grant, machine: machine, key: key) { return .unapproved(why) }
        if store.isRevoked(grant) { return .unapproved("revoked") }
        guard !pass.isEmpty, ServiceGrant.same(ServiceApproval.hash(pass), grant.passHash) else { return .none }
        return .sends(grant)
    }

    package static func unapproved(_ grant: ServiceGrant, machine: UUID, key: (UUID) -> Data?) -> String? {
        guard let approval = grant.approval else { return "unsigned" }
        guard approval.machine == machine else { return "another machine's" }
        guard let signer = key(approval.by) else { return "unknown signer" }
        guard let signature = Data(base64Encoded: grant.signature), approval.verify(signature, key: signer) else { return "bad signature" }
        return nil
    }

    package static func asked(_ request: ServiceRequest, to: String?, machine: UUID, now: Date) -> (approval: ServiceApproval, pass: String) {
        let pass = ServiceGrantStore.secret()
        let approval = ServiceApproval(
            name: request.name, machine: machine, to: to, from: request.from, passHash: ServiceApproval.hash(pass), made: Int(now.timeIntervalSince1970),
            by: UUID(uuid: UUID_NULL))
        return (approval, pass)
    }

    package static let anyProgramLine = "Any program running as you can use this pass"

    package static func cardNote(_ approval: ServiceApproval, toTitle: String?, machineName: String, replaces: Bool) -> String {
        let to = approval.to.map { id in toTitle.map { "\u{201C}\($0)\u{201D}" } ?? "chat \(ShortID.of(id))" } ?? "any chat"
        let from = approval.from.map { " from \($0)" } ?? ""
        return "Sends messages into \(to) on \(machineName)\(from), as any chat may. " + (approval.from == nil ? anyProgramLine + ". " : "")
            + (replaces ? "It replaces the service of that name: its old pass stops." : "Revoke it there any time.")
    }
}

private let UUID_NULL: uuid_t = (0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0)

extension ServiceGrant {
    package var approval: ServiceApproval? {
        guard let machine = UUID(uuidString: machine), let by = UUID(uuidString: by), !signature.isEmpty else { return nil }
        return ServiceApproval(name: name, machine: machine, to: to, from: from, passHash: passHash, made: created, by: by)
    }

    package init(_ approval: ServiceApproval, pass: String, toTitle: String?, signature: Data) {
        self.init(
            name: approval.name, secret: pass, to: approval.to, toTitle: toTitle, from: approval.from, machine: approval.machine.uuidString.lowercased(),
            passHash: approval.passHash, created: approval.made, by: approval.by.uuidString.lowercased(), signature: signature.base64EncodedString())
    }
}

package struct ServiceLimits: Sendable {
    package static let perMinute = ArsenalRules.sendsPerMinute
    package static let machinePerMinute = 30
    package static let opensPerMinute = 2
    package static let most = 32
    package static let failuresPerMinute = 10
    static let refusalQuiet: TimeInterval = 60

    private var each: [String: RateLimiter] = [:]
    private var failures: [Int32: RateLimiter] = [:]
    private var all = RateLimiter(limit: machinePerMinute, per: 60)
    private var opens: [String: RateLimiter] = [:]
    private var refused: [String: (since: Date, more: Int)] = [:]

    package init() {}

    package func blocked(_ caller: Int32, at now: Date) -> Date? { failures[caller]?.nextFree(at: now) }

    package mutating func failed(_ caller: Int32, at now: Date) {
        var mine = failures[caller] ?? RateLimiter(limit: Self.failuresPerMinute, per: 60)
        _ = mine.take(at: now)
        if failures[caller] == nil, failures.count >= 256 { failures = [:] }
        failures[caller] = mine
    }

    package mutating func attempt(_ key: String, at now: Date) -> Date? {
        var mine = each[key] ?? RateLimiter(limit: Self.perMinute, per: 60)
        if let free = [mine.nextFree(at: now), all.nextFree(at: now)].compactMap({ $0 }).max() { return free }
        _ = mine.take(at: now)
        _ = all.take(at: now)
        each[key] = mine
        return nil
    }

    package mutating func open(_ name: String, at now: Date) -> Date? {
        var mine = opens[name] ?? RateLimiter(limit: Self.opensPerMinute, per: 60)
        if let free = mine.nextFree(at: now) { return free }
        _ = mine.take(at: now)
        opens[name] = mine
        return nil
    }

    package mutating func refusal(_ key: String, at now: Date) -> Int? {
        if let last = refused[key], now.timeIntervalSince(last.since) < Self.refusalQuiet {
            refused[key] = (last.since, last.more + 1)
            return nil
        }
        let more = refused[key]?.more ?? 0
        if refused.count > 256 { refused = [:] }
        refused[key] = (now, 0)
        return more
    }
}
