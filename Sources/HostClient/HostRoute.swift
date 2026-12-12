import Foundation
import KoreCore
import LinkProtocol
import src

package enum HostRoute: Equatable, Sendable {
    case net
    case ssh(alias: String, grant: String)

    package var isNet: Bool { self == .net }
}

@MainActor
package protocol NetRouter: AnyObject {
    func transport(for connection: HostConnection) -> (any HostTransport)?
    func using(_ connection: HostConnection, _ inUse: Bool)
    func said(_ node: NetNodeWire.Node, on connection: HostConnection)
    func sshTransport(for connection: HostConnection) -> (any HostTransport)?
    func forgotten(_ connection: HostConnection) -> Bool
    func oldKeyOnNet(_ connection: HostConnection) -> String?
    func otherNodeOnline(_ connection: HostConnection) -> Bool
    func canDial(_ connection: HostConnection) -> Bool
    func pipeDial(for connection: HostConnection) -> (@Sendable () throws -> NetTransport.Opened)?
    func ready(_ connection: HostConnection)
}

extension NetRouter {
    package func sshTransport(for connection: HostConnection) -> (any HostTransport)? { nil }
    package func forgotten(_ connection: HostConnection) -> Bool { false }
    package func oldKeyOnNet(_ connection: HostConnection) -> String? { nil }
    package func otherNodeOnline(_ connection: HostConnection) -> Bool { false }
    package func canDial(_ connection: HostConnection) -> Bool { true }
    package func pipeDial(for connection: HostConnection) -> (@Sendable () throws -> NetTransport.Opened)? { nil }
    package func ready(_ connection: HostConnection) {}
}

extension HostConnection {
    package nonisolated static func units(
        provider: String, model: String, input: Int, output: Int, cacheRead: Int, cacheWrite5m: Int, cacheWrite1h: Int
    ) -> Double {
        provider == "codex"
            ? UsageAttribution.codexUnits(input: Double(input), cached: Double(cacheRead), output: Double(output))
            : UsageAttribution.units(
                ClaudeTokens(
                    input: Double(input), output: Double(output), cacheRead: Double(cacheRead), cacheWrite5m: Double(cacheWrite5m),
                    cacheWrite1h: Double(cacheWrite1h)), model: model)
    }

    package static func forwarded(_ line: UsageLine, key: String, title: String?) -> ForwardedRequest {
        let model = line.model ?? ""
        return ForwardedRequest(
            cli: line.provider, chat: key + "/" + line.chat, request: line.id, time: Date(timeIntervalSince1970: Double(line.at) / 1000), model: model,
            agent: line.agent,
            units: units(
                provider: line.provider, model: model, input: line.input, output: line.output, cacheRead: line.cacheRead,
                cacheWrite5m: line.cacheWrite5m, cacheWrite1h: line.cacheWrite1h),
            title: title, account: line.acct)
    }

    package static func planSnapshot(_ line: UsageLine, key: String, source: String) -> PlanSnapshot? {
        guard let plan = line.plan, let acct = line.acct, !acct.isEmpty, !acct.hasPrefix("plan:") else { return nil }
        let windows = plan.map {
            PlanSnapshot.Window(minutes: $0.minutes, used: $0.used, resetsAt: $0.resets.map { Date(timeIntervalSince1970: Double($0) / 1000) }, limit: $0.limit)
        }
        guard !windows.isEmpty else { return nil }
        let chat = line.chat.isEmpty || line.provider != "claude" ? nil : key + "/" + line.chat
        return PlanSnapshot(
            at: Date(timeIntervalSince1970: Double(line.at) / 1000), cli: line.provider, account: acct, source: source, windows: windows, chat: chat)
    }
}

package enum NodeNames {
    package static func name(_ key: String) -> String { NodeDirectory.shared.name(forKey: key) }
}

extension Notification.Name {
    package static let koreNodeWillRekey = Notification.Name("KoreNodeWillRekey")
    package static let koreNodeRekeyed = Notification.Name("KoreNodeRekeyed")
}

@MainActor
package final class LinkWake {
    private let center: NotificationCenter
    private var observer: NSObjectProtocol?

    package static func woke(_ why: String) {
        HostConnection.probeAll(why)
        KoreNetSwitch.shared?.phonesLook?()
        KoreNetSwitch.shared?.upgrades?.retryFailed()
    }

    package init(center: NotificationCenter, name: Notification.Name, probe: @escaping @MainActor (String) -> Void = { LinkWake.woke($0) }) {
        self.center = center
        observer = center.addObserver(forName: name, object: nil, queue: .main) { _ in
            MainActor.assumeIsolated { probe("wake") }
        }
    }

    isolated deinit {
        if let observer { center.removeObserver(observer) }
    }
}

@MainActor
package final class PathChanges {
    package struct Path: Equatable, Sendable {
        package var satisfied: Bool
        package var interfaces: Set<String>

        package init(satisfied: Bool, interfaces: Set<String>) {
            self.satisfied = satisfied
            self.interfaces = interfaces
        }
    }

    package var wait: Duration
    package var sleep: @Sendable (Duration) async -> Void = { try? await Task.sleep(for: $0) }
    private let fire: @MainActor () -> Void
    private var last: Path?
    private var pending: Task<Void, Never>?
    package private(set) var fired = 0

    package init(wait: Duration = .seconds(3), fire: @escaping @MainActor () -> Void = {
        HostConnection.networkChanged()
        KoreNetSwitch.shared?.phonesLook?()
        KoreNetSwitch.shared?.upgrades?.retryFailed()
    }) {
        self.wait = wait
        self.fire = fire
    }

    package func observe(_ path: Path) {
        defer { last = path }
        guard let last, last.satisfied != path.satisfied || (path.satisfied && last.interfaces != path.interfaces) else { return }
        pending?.cancel()
        let (sleep, wait) = (sleep, wait)
        pending = Task { [weak self] in
            await sleep(wait)
            guard let self, !Task.isCancelled else { return }
            self.pending = nil
            self.fired += 1
            self.fire()
        }
    }
}
