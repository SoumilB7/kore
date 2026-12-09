import Foundation
import LinkProtocol
import Observation

package struct BoxUpgradeReport: Equatable, Sendable {
    package var fields: [String: String]

    package static func parse(_ output: String) -> BoxUpgradeReport? {
        var fields: [String: String] = [:]
        for line in output.split(whereSeparator: \.isNewline) {
            guard let colon = line.firstIndex(of: ":") else { continue }
            let key = line[..<colon].trimmingCharacters(in: .whitespaces)
            guard !key.isEmpty, key.allSatisfy({ $0.isLetter }) else { continue }
            fields[key] = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
        }
        guard fields["state"] != nil, fields["version"] != nil else { return nil }
        return BoxUpgradeReport(fields: fields)
    }

    package subscript(_ key: String) -> String? { fields[key] }

    package var version: String? { fields["version"] }
    package var state: String { fields["state"] ?? "" }
    package var error: String? { fields["error"] }
    package var login: String? { fields["login"].flatMap { $0.hasPrefix("https://") ? $0 : nil } }
    package var macOS: Bool { fields["os"] == "macos" }
    package var kore: Bool { fields["tailnet"] == "kore" }
    package var account: String? { fields["account"].flatMap { $0.isEmpty ? nil : $0 } }
    package var action: String? { fields["action"].flatMap { $0.isEmpty ? nil : $0 } }
    var linkMinor: Int? { fields["link"].flatMap { $0.split(separator: ".").last }.flatMap { Int($0) } }

    package func old(want: String?) -> Bool {
        if let minor = linkMinor, minor < LinkProto.boxMinor { return true }
        if fields["update"]?.hasPrefix("failed") == true { return true }
        if let want, let version, HostWire.versionParts(version).lexicographicallyPrecedes(HostWire.versionParts(want)) { return true }
        return false
    }
}

package struct BoxUpgradeShell: Sendable {
    package var upgrade: @Sendable (_ alias: String, _ command: String, _ grant: String, _ want: String?) async -> BoxRan
    package var push: @Sendable (_ alias: String, _ grant: String) async -> BoxSetup.Failure?
    package var relogin: (@Sendable (_ alias: String, _ command: String, _ grant: String, _ want: String?) async -> BoxRan)?
    package var linked = false

    package init(
        upgrade: @escaping @Sendable (String, String, String, String?) async -> BoxRan, push: @escaping @Sendable (String, String) async -> BoxSetup.Failure?,
        relogin: (@Sendable (String, String, String, String?) async -> BoxRan)? = nil
    ) {
        self.upgrade = upgrade
        self.push = push
        self.relogin = relogin
    }

    package static func line(command: String, grant: String, want: String?, relogin: Bool = false) -> String {
        "\(command) upgrade --grant '\(grant)'" + (want.map { " --want '\($0)'" } ?? "") + (relogin ? " --relogin" : "")
    }

    static let notLinked: Int32 = -2

    @MainActor static func overLink(_ link: HostConnection, relogin: Bool, wait: Duration = .seconds(20)) async -> BoxRan {
        let name = NodeNames.name(link.alias)
        link.retain()
        defer { link.release() }
        let until = ContinuousClock.now + wait
        while !link.isOnline, ContinuousClock.now < until { try? await Task.sleep(for: .milliseconds(100)) }
        guard link.isOnline else { return BoxRan(status: notLinked, output: BoxList.linkDownLine(name)) }
        guard link.caps.contains(JobWire.cap) else { return BoxRan(status: 1, output: BoxRequests.updateLine(name)) }
        guard let result = await link.job(JobWire.Ask(id: "", job: .upgrade, relogin: relogin ? true : nil)) else {
            return BoxRan(status: notLinked, output: "\(name) didn't answer")
        }
        return BoxRan(status: result.status, output: result.output)
    }

    package static let standard: BoxUpgradeShell = {
        var shell = BoxUpgradeShell(
            upgrade: { alias, _, _, _ in await overLink(BoxList.shared.link(alias), relogin: false) },
            push: { alias, grant in
                do {
                    try await BoxSetup(alias: alias, grant: grant).run(allow: false) { _ in }
                    return nil
                } catch {
                    return (error as? BoxSetup.Failure) ?? BoxSetup.Failure(message: "\(error)")
                }
            },
            relogin: { alias, _, _, _ in await overLink(BoxList.shared.link(alias), relogin: true) })
        shell.linked = true
        return shell
    }()
}

package struct BoxUpgradeFacts: Equatable, Sendable {
    package var working: String?
    package var note: String?
    package var fix: BoxFix?
    package var joinedAt: Date?

    package init(working: String? = nil, note: String? = nil, fix: BoxFix? = nil, joinedAt: Date? = nil) {
        self.working = working
        self.note = note
        self.fix = fix
        self.joinedAt = joinedAt
    }
}

@MainActor @Observable
package final class BoxUpgrades {
    package static let shared = BoxUpgrades()

    package private(set) var joins: [String: BoxNetJoin] = [:]
    package private(set) var joinedAt: [String: Date] = [:]
    package private(set) var revision = 0

    @ObservationIgnored private var runners: [String: any BoxNetJoinRunner] = [:]
    @ObservationIgnored private var tried: [String: Mark] = [:]
    @ObservationIgnored package private(set) var started = 0

    @ObservationIgnored package var net: @MainActor () -> KoreNetSwitch? = { KoreNetSwitch.shared }
    @ObservationIgnored package var directory: NodeDirectory?
    private var book: NodeDirectory { directory ?? .shared }
    @ObservationIgnored package var boxes: @MainActor () -> [String] = { BoxList.shared.boxes.map(\.alias) }
    @ObservationIgnored package var link: @MainActor (String) -> HostConnection = { BoxList.shared.link($0) }
    @ObservationIgnored package var shell = BoxUpgradeShell.standard
    @ObservationIgnored package var openURL: @MainActor (URL) -> Void = { _ in }
    @ObservationIgnored package var now: @MainActor () -> Date = { Date() }
    @ObservationIgnored package var sleep: @Sendable (Duration) async -> Void = { try? await Task.sleep(for: $0) }
    @ObservationIgnored package var want: String? = HostWire.appVersion

    nonisolated package static let shownFor: Duration = .seconds(5)
    nonisolated package static let retryAfter: TimeInterval = 30
    nonisolated static let retryWaits: [Duration] = [.seconds(60), .seconds(300), .seconds(900)]
    @ObservationIgnored private var automatic: Set<String> = []
    @ObservationIgnored private var reconnecting: Set<String> = []
    @ObservationIgnored private var retries: [String: (count: Int, wait: Task<Void, Never>?)] = [:]

    private struct Mark {
        var state: String
        var at: Date
        var failed: Bool
        var netUps: Int
    }

    package init() {}

    package func needs(_ key: String) -> Bool {
        guard let net = net(), net.on else { return false }
        let key = current(key)
        if NetPauses.shared.contains(key) { return false }
        guard let entry = book.entry(forKey: key) else { return !NodeDirectory.isNodeKey(key) }
        if NodeDirectory.isNodeKey(key), entry.ssh == nil { return false }
        return !(entry.enrolled && entry.on)
    }

    private func state(_ key: String) -> String {
        let net = net()
        let entry = book.entry(forKey: key)
        return "\(net?.generation ?? 0)|\(String(describing: net?.state))|\(entry?.enrolled == true)|\(entry?.on == true)|\(entry?.nodeKey != nil)"
    }

    package func reached(_ key: String, fresh: Bool) {
        let key = current(key)
        guard let net = net(), net.on, net.state.reaches, needs(key), running(key) == nil else { return }
        if let mark = tried[key], mark.state == state(key) {
            guard fresh, mark.failed, now().timeIntervalSince(mark.at) >= Self.retryAfter else { return }
        }
        started += 1
        _ = begin(key, net: net, auto: true)
    }

    package func repin(_ key: String) {
        let key = current(key)
        reconnecting.insert(key)
        reached(key, fresh: true)
        if running(key) == nil { reconnecting.remove(key) }
    }

    private func retryLater(_ key: String) {
        let count = retries[key]?.count ?? 0
        guard count < Self.retryWaits.count else { return }
        retries[key]?.wait?.cancel()
        let wait = Self.retryWaits[count]
        let task = Task { [weak self, sleep] in
            await sleep(wait)
            guard !Task.isCancelled, let self else { return }
            self.retries[key]?.wait = nil
            guard let net = self.net(), net.on, net.state.reaches, self.needs(key), self.running(key) == nil else { return }
            self.started += 1
            _ = self.begin(key, net: net, auto: true)
        }
        retries[key] = (count + 1, task)
    }

    package func retryFailed() {
        for (key, mark) in tried where mark.failed { reached(key, fresh: true) }
    }

    package func retryFailed(_ key: String) {
        let key = current(key)
        if tried[key]?.failed == true { reached(key, fresh: true) }
    }

    package func switchedOn() {
        for alias in boxes() { reached(alias, fresh: true) }
    }

    package func running(_ key: String) -> (join: BoxNetJoin, runner: any BoxNetJoinRunner)? {
        let key = current(key)
        guard let join = joins[key], let runner = runners[key], !join.ending.over else { return nil }
        return (join, runner)
    }

    package func relogin(_ key: String) {
        let key = current(key)
        guard let net = net(), running(key) == nil else { return }
        automatic.remove(key)
        let join = BoxNetJoin(key: key, name: NodeNames.name(key))
        let runner = BoxNetJoinRun(connection: link(key), net: net, directory: book, shell: shell, auto: false, openURL: openURL, sleep: sleep, want: want)
        runner.relogin = true
        adopt(join, runner)
        runner.start(join)
    }

    package func runner(for key: String) -> (any BoxNetJoinRunner)? {
        guard let net = net() else { return nil }
        return BoxNetJoinRun(connection: link(key), net: net, directory: book, shell: shell, auto: false, openURL: openURL, sleep: sleep, want: want)
    }

    package func adopt(_ join: BoxNetJoin, _ runner: any BoxNetJoinRunner) {
        joins[join.key] = join
        runners[join.key] = runner
        (runner as? BoxNetJoinRun)?.ended = { [weak self] join in self?.ended(join) }
    }

    private func begin(_ key: String, net: KoreNetSwitch, auto: Bool) -> BoxNetJoin {
        if auto { automatic.insert(key) } else { automatic.remove(key) }
        let join = BoxNetJoin(key: key, name: NodeNames.name(key))
        if reconnecting.contains(key) { join.verb = "Reconnecting" }
        let runner = BoxNetJoinRun(connection: link(key), net: net, directory: book, shell: shell, auto: auto, openURL: openURL, sleep: sleep, want: want)
        adopt(join, runner)
        runner.start(join)
        return join
    }

    private func current(_ key: String) -> String {
        guard !NodeDirectory.isNodeKey(key) else { return key }
        if let moved = book.all.values.first(where: { $0.ssh == key && $0.rekeyed }) { return moved.id.raw }
        return HostConnection.current(key)
    }

    private func names(_ key: String) -> [String] {
        var all = [key, current(key)]
        if let ssh = book.entry(forKey: key)?.ssh { all.append(ssh) }
        return all
    }

    private func ended(_ join: BoxNetJoin) {
        guard joins[join.key] === join else { return }
        runners[join.key] = nil
        let key = current(join.key)
        if key != join.key {
            joins[join.key] = nil
            joins[key] = join
        }
        let joined = join.ending == .done || join.ending == .relayed
        tried[key] = Mark(state: state(key), at: now(), failed: !joined, netUps: HostConnection.netUps)
        let auto = automatic.remove(join.key) != nil || automatic.remove(key) != nil
        reconnecting.remove(join.key)
        reconnecting.remove(key)
        if joined {
            retries[key]?.wait?.cancel()
            retries[key] = nil
        } else if auto, join.ending != .working {
            retryLater(key)
        }
        HostLog.note(key, "korenet upgrade", joined ? "joined" : (join.line ?? "cancelled"))
        if join.ending == .working { joins[key] = nil }
        guard joined else { return }
        let at = now()
        joinedAt[key] = at
        Task { [weak self, sleep] in
            await sleep(Self.shownFor)
            guard let self, self.joinedAt[key] == at else { return }
            self.joinedAt[key] = nil
            if self.joins[key]?.warning == nil { self.joins[key] = nil }
            self.revision += 1
        }
    }

    package func forget(_ keys: Set<String>) {
        var stopping: [(any BoxNetJoinRunner, BoxNetJoin)] = []
        for key in keys {
            if let runner = runners[key], let join = joins[key], !join.ending.over { stopping.append((runner, join)) }
            runners[key] = nil
            joins[key] = nil
            joinedAt[key] = nil
            tried[key] = nil
            retries[key]?.wait?.cancel()
            retries[key] = nil
            automatic.remove(key)
            reconnecting.remove(key)
        }
        for (runner, join) in stopping { runner.cancel(join) }
        revision += 1
    }

    package func facts(_ key: String) -> BoxUpgradeFacts? {
        _ = revision
        let names = self.names(key)
        if let at = names.lazy.compactMap({ self.joinedAt[$0] }).first { return BoxUpgradeFacts(joinedAt: at) }
        guard let join = names.lazy.compactMap({ self.joins[$0] }).first else { return nil }
        if let line = join.working { return BoxUpgradeFacts(working: line) }
        let on = join.ending == .done || join.ending == .relayed
        let listening = book.entry(forKey: current(key)).map { $0.enrolled && $0.listening } ?? false
        let gaveUp = tried[current(key)]?.netUps ?? Int.max
        if join.ending == .unreachable, names.contains(where: { name in
            HostConnection.existing(name).map { ($0.isOnline && $0.route?.isNet == true) || ($0.netUpAt.map { $0 > gaveUp } ?? false) } ?? false
        }) { return nil }
        guard let line = join.line, on || join.ending == .unreachable || !listening else { return nil }
        return BoxUpgradeFacts(note: line, fix: on ? .copy(BoxNetJoin.lingerLine) : join.fix)
    }
}
