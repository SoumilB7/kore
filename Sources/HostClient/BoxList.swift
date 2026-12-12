import Foundation
import KoreCore
import LinkProtocol
import Observation

@MainActor @Observable
package final class BoxList {
    package enum Status: Equatable, Sendable {
        case unknown
        case probing
        case ready
        case notSetUp
        case stopped
        case noGrant
        case stale
        case working(String)
        case failed(String, Action?)
        case unreachable(String, Action?)
    }

    package typealias Action = BoxFix

    package struct Note: Equatable, Sendable {
        package var line: String
        package var action: Action?

        package init(line: String, action: Action? = nil) {
            self.line = line
            self.action = action
        }

        package var more: [Action] {
            switch action {
            case .trust(let offer)?: return [.copy(offer.command), .checkAgain]
            case .copy?: return [.checkAgain]
            default: return []
            }
        }
    }

    package struct Box: Identifiable, Equatable, Sendable {
        package var alias: String
        package var status = Status.unknown
        package var folders: [BoxFolder] = []
        package var older = false
        package var fresh = false
        package var warning: String?
        package var own: NetNodeWire.Own?
        package var machine: BoxMachine?
        package var parity: BoxParity?
        package var id: String { alias }

        package init(alias: String) { self.alias = alias }

        package static func beforeRekey(_ version: String) -> Bool {
            let parts = HostWire.versionParts(version)
            return !parts.isEmpty && parts.lexicographicallyPrecedes([0, 3, 7])
        }

        package var kind: String? { machine?.kind }

        package var opensFolders: Bool {
            switch status {
            case .ready: return true
            case .unknown, .probing: return !folders.isEmpty
            default: return false
            }
        }

        package var note: Note? {
            switch status {
            case .probing where folders.isEmpty: return Note(line: "Connecting…")
            case .working(let step): return Note(line: step)
            case .notSetUp:
                if let why = machine?.unsupported(alias) { return Note(line: why) }
                return Note(line: "Not set up on \(NodeNames.name(alias))", action: .setUp)
            case .stopped: return Note(line: "Stopped on \(NodeNames.name(alias))", action: .start)
            case .noGrant:
                if let version = machine?.koreHostVersion, Self.beforeRekey(version) {
                    return Note(line: "\(NodeNames.name(alias)) doesn't know this Mac · update kore-host on \(NodeNames.name(alias))", action: .setUp)
                }
                return Note(line: "\(NodeNames.name(alias)) doesn't know this Mac", action: .setUp)
            case .stale: return Note(line: "\(NodeNames.name(alias)) needs an update", action: .update)
            case .failed(let why, let action): return Note(line: why, action: action)
            case .unreachable(let why, let action): return Note(line: why, action: action)
            case .ready:
                if older { return Note(line: "\(NodeNames.name(alias)) needs an update", action: .update) }
                if let warning { return Note(line: warning) }
                if let rekeyed = machine?.facts?.rekeyed?.first { return Note(line: "On \(NodeNames.name(alias)): \(rekeyed)") }
                if fresh {
                    guard let own else { return Note(line: "Ready") }
                    return Note(line: "Ready · " + own.line, action: own.signedIn ? nil : own.page.map { .signIn($0) })
                }
                if let machine {
                    if ![BoxAgent.claude, .codex].contains(where: { machine.has($0.rawValue) }) {
                        return Note(line: "No agents on \(NodeNames.name(alias)) yet", action: .setUpAgents)
                    }
                    if let missing = machine.missing(alias) {
                        return Note(line: missing.line, action: missing.command.map { machine.installsWithoutPassword(missing.tool) ? .install(missing.tool) : .copy($0) })
                    }
                }
                if let count = parity?.differences.count, count > 0 {
                    return Note(line: count == 1 ? "1 difference from this Mac" : "\(count) differences from this Mac", action: .differences(count))
                }
                return folders.isEmpty ? Note(line: "No folders on \(NodeNames.name(alias))") : nil
            case .unknown, .probing: return nil
            }
        }
    }

    package private(set) var boxes: [Box] = []

    package static let shared: BoxList = {
        let list = BoxList()
        list.followLiveLinks()
        list.follow(.default)
        return list
    }()

    @ObservationIgnored private let defaults: UserDefaults?
    @ObservationIgnored private let hosts: () -> [String]
    @ObservationIgnored private let connection: @MainActor (String) -> HostConnection
    @ObservationIgnored private let makeSetup: @MainActor (String, String) -> BoxSetup
    @ObservationIgnored package var cacheRoot: URL
    @ObservationIgnored private var probes: [String: Task<Void, Never>] = [:]
    @ObservationIgnored private var rekeys: (any NSObjectProtocol)?
    @ObservationIgnored private var busy: Set<String> = []
    @ObservationIgnored private var working: [String: String] = [:]
    @ObservationIgnored package var net: @MainActor () -> KoreNetSwitch? = { KoreNetSwitch.shared }
    @ObservationIgnored package var directory: @MainActor () -> NodeDirectory = { .shared }
    @ObservationIgnored private var kitConsent = false
    @ObservationIgnored package var patience: Duration = .seconds(20)

    @ObservationIgnored package var onNet: (@MainActor (String) -> Bool)?
    @ObservationIgnored var netBox: @MainActor (String) -> BoxUpdates.Box? = { _ in nil }
    @ObservationIgnored package var linkOnNet: @MainActor (String) -> Bool = { _ in true }
    @ObservationIgnored package var netJobs: @MainActor (String) -> NetJobs? = { _ in nil }

    private func followLiveLinks() {
        netBox = { alias in
            guard let link = HostConnection.live(alias), link.isOnline else { return nil }
            return BoxUpdates.Box(link)
        }
        linkOnNet = { HostConnection.live($0).map { $0.route?.isNet == true } ?? true }
        netJobs = { alias in
            guard let link = HostConnection.live(alias), link.isOnline else { return nil }
            return NetJobs(caps: link.caps) { await link.job($0) }
        }
    }
    @ObservationIgnored package var updates: @MainActor () -> BoxUpdates = { .shared }
    @ObservationIgnored package var appVersion: () -> String? = { HostWire.appVersion }
    @ObservationIgnored var buildCommit: () -> String? = { BoxHostBuild.here.commit }
    @ObservationIgnored package var pushBinary: @Sendable (String) async throws -> (url: URL, temporary: Bool) = { platform in
        try await BoxBinary.local(BoxBinary.Request(platform: platform))
    }
    @ObservationIgnored var updateTick: Duration = .seconds(1)

    private struct NetLink { let before: Int? }
    private func netLink(_ alias: String) -> NetLink? {
        if let onNet { return onNet(alias) ? NetLink(before: nil) : nil }
        let link = connection(alias)
        let up = link.isOnline && link.route?.isNet == true
        guard up || (!link.isOnline && link.netUpAt != nil) else { return nil }
        return NetLink(before: link.netUpAt)
    }

    private func upOnNet(_ alias: String, since net: NetLink) -> Bool {
        if let onNet { return onNet(alias) }
        let link = connection(alias)
        return (link.isOnline && link.route?.isNet == true) || link.netUpAt != net.before
    }

    static func sshLine(_ status: Status?) -> Bool {
        switch status {
        case .failed?, .working?, .unreachable(_, .copy?)?: true
        default: false
        }
    }

    @ObservationIgnored package var settle: Duration = .seconds(1)

    private static let listedKey = "boxHosts"
    private static let grantsNamedKey = "boxGrantsNamed"
    private static let handGrant = "laptop"

    package init(
        defaults: UserDefaults? = .standard, hosts: @escaping () -> [String] = { SSHHosts.aliases() },
        cacheRoot: URL = HostCache.root(), connection: (@MainActor (String) -> HostConnection)? = nil,
        setup: @escaping @MainActor (String, String) -> BoxSetup = { BoxSetup(alias: $0, grant: $1) }
    ) {
        self.defaults = defaults
        self.hosts = hosts
        self.cacheRoot = cacheRoot
        self.connection =
            connection ?? { alias in
                HostConnection.named(alias, grant: BoxSetup.grant(for: alias, defaults: defaults), command: BoxSetup.command(for: alias, defaults: defaults))
            }
        makeSetup = setup
        if let defaults, !defaults.bool(forKey: Self.grantsNamedKey) {
            for alias in defaults.stringArray(forKey: Self.listedKey) ?? [] where defaults.string(forKey: "boxGrant." + alias) == nil {
                BoxSetup.setGrant(Self.handGrant, for: alias, defaults: defaults)
            }
            defaults.set(true, forKey: Self.grantsNamedKey)
        }
        reload()
    }

    private var listed: [String] {
        var seen = Set<String>()
        let directory = directory()
        return (defaults?.stringArray(forKey: Self.listedKey) ?? []).filter { key in
            let valid = NodeDirectory.isNodeKey(key) ? directory.all[key.lowercased()].map { $0.ssh.map(BoxAddress.valid) ?? ($0.rekeyed || $0.enrolled) } == true : BoxAddress.valid(key)
            return valid && seen.insert(key).inserted
        }
    }

    package func reload() {
        let old = Dictionary(boxes.map { ($0.alias, $0) }, uniquingKeysWith: { a, _ in a })
        boxes = listed.map { alias in
            var box = old[alias] ?? Box(alias: alias)
            if box.folders.isEmpty { box.folders = HostCache(alias: alias, root: cacheRoot).state()?.folders ?? [] }
            if box.machine == nil { box.machine = BoxMachine.cached(alias, root: cacheRoot) }
            return box
        }
    }

    package func rekeyed(from old: String, to new: String) {
        guard old != new, let i = boxes.firstIndex(where: { $0.alias == old }) else { return }
        if boxes.contains(where: { $0.alias == new }) {
            boxes.remove(at: i)
        } else {
            boxes[i].alias = new
        }
        reload()
    }

    package func follow(_ center: NotificationCenter) {
        if let rekeys { center.removeObserver(rekeys) }
        rekeys = center.addObserver(forName: .koreNodeRekeyed, object: nil, queue: nil) { [weak self] note in
            guard let old = note.userInfo?["old"] as? String, let new = note.userInfo?["new"] as? String else { return }
            if Thread.isMainThread {
                MainActor.assumeIsolated { self?.rekeyed(from: old, to: new) }
            } else {
                Task { @MainActor in self?.rekeyed(from: old, to: new) }
            }
        }
    }

    package func suggestions(_ typed: String = "") -> [String] {
        let shown = Set(listed)
        let typed = typed.trimmingCharacters(in: .whitespaces).lowercased()
        let rest = hosts().filter { !shown.contains($0) }
        return typed.isEmpty ? rest : rest.filter { $0.lowercased().hasPrefix(typed) } + rest.filter { !$0.lowercased().hasPrefix(typed) && $0.lowercased().contains(typed) }
    }

    package static func alias(_ typed: String) -> String? {
        BoxAddress(typed)?.name
    }

    package func add(_ typed: String) {
        if NodeDirectory.isNodeKey(typed), directory().sshAlias(forKey: typed) == nil, let entry = directory().all[typed.lowercased()] {
            let id = entry.id.raw
            if !listed.contains(id) { defaults?.set(listed + [id], forKey: Self.listedKey) }
            if box(id) == nil { boxes.append(Box(alias: id)) }
            return
        }
        guard let alias = Self.alias(typed) else { return }
        if !listed.contains(alias) { defaults?.set(listed + [alias], forKey: Self.listedKey) }
        if box(alias) == nil { boxes.append(Box(alias: alias)) }
    }

    package func remove(_ key: String) {
        let names = forgetter.forget(key, listed: listed)
        for name in names {
            probes[name]?.cancel()
            probes[name] = nil
            busy.remove(name)
            working[name] = nil
            logins[name] = nil
        }
        boxes.removeAll { names.contains($0.alias) }
    }

    @discardableResult
    package func dropOrphans() -> [String] {
        forgetter.dropOrphans(listed: listed)
    }

    private var forgetter: BoxForget {
        BoxForget(defaults: defaults, directory: directory(), hosts: cacheRoot, net: net())
    }

    package func box(_ key: String) -> Box? {
        if let box = boxes.first(where: { $0.alias == key }) { return box }
        return listedAlias(key).flatMap { alias in boxes.first { $0.alias == alias } }
    }

    package func listedAlias(_ key: String) -> String? {
        if boxes.contains(where: { $0.alias == key }) { return key }
        let entries = directory().all
        guard !entries.isEmpty else { return nil }
        guard let entry = entries[key.lowercased()] ?? entries.values.first(where: { $0.ssh == key }) else { return nil }
        let names = Set([entry.id.raw, entry.ssh].compactMap { $0 })
        return boxes.first { names.contains($0.alias) }?.alias
    }

    package func link(_ alias: String) -> HostConnection { connection(alias) }

    package func probe(_ alias: String) async {
        if working[listedAlias(alias) ?? alias] != nil { return }
        if let running = probes[alias] { return await running.value }
        let task = Task { await run(alias) }
        probes[alias] = task
        await task.value
        probes[alias] = nil
    }

    package func addFolder(_ alias: String, path: String) async -> Result<BoxFolder, HostRefusal> {
        await linked(alias) { connection in
            let result = await connection.addFolder(path)
            if case .success = result { self.update(alias) { $0.folders = connection.folders } }
            return result
        } ?? .failure(HostRefusal(message: "Can't reach \(NodeNames.name(alias))"))
    }

    private func run(_ key: String) async {
        let alias = listedAlias(key) ?? key
        guard working[alias] == nil else { return }
        update(alias) {
            $0.status = .probing
            $0.fresh = false
        }
        let wantsMachine = box(alias)?.machine == nil
        let finding = wantsMachine && netLink(alias) == nil && hasSSH(alias) ? Task { await detect(alias, beside: true) } : nil
        let found: (folders: [BoxFolder], older: Bool)? = await linked(alias) { (await $0.listFolders(), $0.hostOlder) }
        if let found {
            update(alias) {
                $0.status = .ready
                $0.folders = found.folders
                $0.older = found.older
            }
        }
        if found != nil || box(alias)?.status == .stale { KoreNetSwitch.shared?.upgrades?.reached(alias, fresh: true) }
        _ = await finding?.value
        if wantsMachine, finding == nil, box(alias)?.machine == nil, netJobs(alias) != nil || hasSSH(alias) { await detect(alias, beside: true) }
    }

    package struct NetJobs {
        package var caps: [String]
        package var run: @MainActor (JobWire.Ask) async -> JobWire.Result?

        package init(caps: [String], run: @escaping @MainActor (JobWire.Ask) async -> JobWire.Result?) {
            self.caps = caps
            self.run = run
        }
    }

    private enum JobRoute {
        case ssh
        case net(BoxRan)
        case failed(BoxSetup.Failure)
    }

    private func lookRoute(_ alias: String, _ ask: JobWire.Ask) async -> JobRoute {
        if netJobs(alias) == nil, hasSSH(alias) { return .ssh }
        switch await job(alias, ask) {
        case .success(let ran): return .net(ran)
        case .failure(let why): return .failed(why)
        }
    }

    private func job(_ alias: String, _ ask: JobWire.Ask) async -> Result<BoxRan, BoxSetup.Failure> {
        let name = NodeNames.name(alias)
        var linked = netJobs(alias)
        if linked == nil { linked = await waitForLink(alias) }
        guard let jobs = linked else {
            return .failure(BoxSetup.Failure(message: hasSSH(alias) ? Self.linkDownLine(name) : Self.netOnlyLine(name), fix: .tryAgain))
        }
        guard jobs.caps.contains(JobWire.cap) else { return .failure(Self.needsUpdate(name)) }
        guard let result = await jobs.run(ask) else { return .failure(BoxSetup.Failure(message: "\(name) didn't answer", fix: .tryAgain)) }
        return .success(BoxRan(status: result.status, output: result.output))
    }

    private func hasSSH(_ alias: String) -> Bool { directory().sshAlias(forKey: alias) != nil }

    @ObservationIgnored package var linkWait: Duration = .seconds(20)

    private func waitForLink(_ alias: String) async -> NetJobs? {
        let clock = ContinuousClock()
        let until = clock.now + linkWait
        while clock.now < until {
            try? await Task.sleep(for: .milliseconds(250))
            if let jobs = netJobs(alias) { return jobs }
        }
        return nil
    }

    package static func needsUpdate(_ name: String) -> BoxSetup.Failure {
        BoxSetup.Failure(message: "\(name) needs a kore-host update for this", fix: .update)
    }

    private func unlooked(_ alias: String) -> BoxSetup.Failure {
        let name = NodeNames.name(alias)
        if let jobs = netJobs(alias) {
            if !jobs.caps.contains(JobWire.cap) { return Self.needsUpdate(name) }
        } else if !hasSSH(alias) {
            return BoxSetup.Failure(message: Self.netOnlyLine(name), fix: .tryAgain)
        }
        return BoxSetup.Failure(message: "Check \(name) first", fix: .tryAgain)
    }

    package static func linkDownLine(_ name: String) -> String { "\(name) isn't connected · its kore-host link is down" }

    package static func netOnlyLine(_ name: String) -> String { "\(name) isn't connected · it's reached over KoreNet only, and its link is down" }

    @discardableResult
    package func detect(_ alias: String, deep: Bool = true, beside: Bool = false) async -> BoxMachine? {
        try? await look(alias, deep: deep, beside: beside).get()
    }

    package func look(_ alias: String, deep: Bool = true, beside: Bool = false) async -> Result<BoxMachine, BoxSetup.Failure> {
        do throws(BoxSetup.Failure) {
            let machine: BoxMachine
            var bySSH = false
            switch await lookRoute(alias, JobWire.Ask(id: "", job: .detect, deep: deep)) {
            case .ssh:
                machine = try await makeSetup(alias, BoxSetup.grant(for: alias, defaults: defaults)).detect(deep: deep)
                bySSH = true
            case .net(let ran):
                guard ran.ok, let found = BoxMachine.parse(ran.output) else {
                    throw BoxSetup.Failure(message: "Couldn't look at \(NodeNames.name(alias)) over KoreNet" + (ran.lastLine.isEmpty ? "" : ": " + ran.lastLine), fix: .tryAgain)
                }
                machine = found
            case .failed(let why):
                throw why
            }
            machine.keep(alias, root: cacheRoot)
            if !NodeDirectory.isNodeKey(alias) { directory().noteFound(machine.hostname, alias: alias) }
            if bySSH { noteKeys(alias) }
            update(alias) { $0.machine = machine }
            await compare(alias)
            return .success(machine)
        } catch {
            if beside {} else if case .probing = box(alias)?.status {} else if box(alias)?.status != .ready {
                update(alias) { $0.status = .unreachable(error.message, error.fix) }
            }
            return .failure(error)
        }
    }

    @ObservationIgnored private var mac: BoxMachine?
    @ObservationIgnored package var findMac: @Sendable () async -> BoxMachine? = { await MacMachine.find() }

    @ObservationIgnored private var logins: [String: (mac: [String: BoxLogin], box: [String: BoxLogin])] = [:]

    package func compare(_ alias: String, macLogins: [String: BoxLogin]? = nil, boxLogins: [String: BoxLogin]? = nil, refresh: Bool = false) async {
        guard let key = listedAlias(alias), let machine = box(key)?.machine else { return }
        let said = (mac: macLogins ?? logins[key]?.mac ?? [:], box: boxLogins ?? logins[key]?.box ?? [:])
        logins[key] = said
        if mac == nil || refresh { mac = await findMac() }
        guard let mac else { return }
        update(key) { $0.parity = BoxParity.compare(mac: mac, box: machine, name: alias, macLogins: said.mac, boxLogins: said.box) }
    }

    package func install(_ agent: BoxAgent, on alias: String) async -> BoxSetup.Failure? {
        guard let machine = box(alias)?.machine else { return unlooked(alias) }
        let name = NodeNames.name(alias)
        switch agent.install(on: machine, name: alias) {
        case .failure(let why): return why
        case .success:
            let ran: BoxRan
            switch await job(alias, JobWire.Ask(id: "", job: .agent, name: agent.rawValue)) {
            case .success(let done): ran = done
            case .failure(let why): return why
            }
            let found = await detect(alias)
            guard ran.ok else {
                return BoxSetup.Failure(message: "\(agent.rawValue) didn't install" + (ran.lastLine.isEmpty ? "" : ": " + ran.lastLine), fix: nil)
            }
            guard let found else { return BoxSetup.Failure(message: "\(agent.rawValue) installed, but \(name) didn't answer after", fix: .tryAgain) }
            guard found.has(agent.rawValue) || found.versions[agent.rawValue] != nil else {
                return BoxSetup.Failure(message: "\(agent.rawValue) installed, but \(name) doesn't find it on its PATH", fix: nil)
            }
            if let now = found.versions[agent.rawValue], let before = machine.versions[agent.rawValue],
                BoxMachine.versionParts(before) == BoxMachine.versionParts(now),
                let here = mac?.versions[agent.rawValue], BoxMachine.older(now, than: here), let shown = BoxMachine.majorMinor(now)
            {
                return BoxSetup.Failure(message: "\(agent.rawValue) is still \(shown) on \(name)", fix: nil)
            }
            return nil
        }
    }

    package func installTool(_ tool: String, on alias: String) async -> BoxSetup.Failure? {
        guard let machine = box(alias)?.machine, machine.toolScript(tool) != nil else { return nil }
        let ran: BoxRan
        switch await job(alias, JobWire.Ask(id: "", job: .tool, name: tool)) {
        case .success(let done): ran = done
        case .failure(let why): return why
        }
        await detect(alias)
        return ran.ok ? nil : BoxSetup.Failure(message: "\(tool) didn't install: \(ran.lastLine)")
    }

    package func setGitIdentity(name: String?, email: String?, on alias: String) async -> BoxSetup.Failure? {
        let ran: BoxRan
        switch await job(alias, JobWire.Ask(id: "", job: .git, name: name, email: email)) {
        case .success(let done): ran = done
        case .failure(let why): return why
        }
        await detect(alias, deep: false)
        return ran.ok ? nil : BoxSetup.Failure(message: "git on \(NodeNames.name(alias)) didn't take it: \(ran.lastLine)")
    }

    package func act(_ action: Action, on key: String) async {
        if listedAlias(key) == nil, NodeDirectory.isNodeKey(key), directory().all[key.lowercased()] != nil { add(key) }
        let alias = listedAlias(key) ?? key
        switch action {
        case .setUp, .update:
            let working = HostConnection.live(alias)?.chats.values.filter(\.running).count ?? 0
            if working > 0 {
                let line = working == 1 ? "1 chat is working on \(NodeNames.name(alias))" : "\(working) chats are working on \(NodeNames.name(alias))"
                update(alias) { $0.status = .failed(line, action == .setUp ? .setUpAnyway : .updateAnyway) }
                return
            }
            await act(action == .setUp ? .setUpAnyway : .updateAnyway, on: alias)
        case .setUpAnyway: await setUp(alias)
        case .start: await perform(alias, grant: nil, retry: .start) { setup, _ in try await setup.start(); return nil }
        case .updateAnyway: await updateBox(alias)
        case .updateOlder: await updateBox(alias, downgrade: true)
        case .trust(let offer): await trust(offer, on: alias)
        case .tryAgain, .checkAgain:
            let said = box(alias)?.status
            update(alias) { $0.status = .working("Checking \(NodeNames.name(alias))…") }
            if !Self.sshLine(said), let net = netLink(alias) {
                update(alias) { $0.status = .unknown }
                await probe(alias)
                if box(alias)?.status == .ready, upOnNet(alias, since: net) { return }
                update(alias) { $0.status = .working("Checking \(NodeNames.name(alias))…") }
            }
            guard await detect(alias) != nil else { return }
            update(alias) { $0.status = .unknown }
            await probe(alias)
        case .install(let tool):
            update(alias) { $0.status = .working("Installing \(tool) on \(NodeNames.name(alias))…") }
            let failed = await installTool(tool, on: alias)
            update(alias) { $0.status = failed.map { .failed($0.message, $0.fix) } ?? .ready }
        case .installLinuxKit(let update):
            kitConsent = true
            await act(update ? .update : .setUp, on: alias)
        case .setUpAgents, .differences, .copy, .showLog, .signIn, .relogin: break
        }
    }

    package func setUp(_ alias: String) async {
        let grant = BoxSetup.macGrantName()
        await perform(alias, grant: grant, retry: .setUp) { setup, step in try await setup.run(allow: true, step: step) }
    }

    private func perform(
        _ alias: String, grant: String?, retry: Action,
        _ work: @escaping @MainActor (BoxSetup, @escaping @MainActor @Sendable (String) -> Void) async throws -> BoxSetup.Done?
    ) async {
        guard box(alias) != nil else {
            return HostLog.note(alias, "setup", "not listed here")
        }
        guard hasSSH(alias) else {
            HostLog.note(alias, "setup", "no SSH: reached over KoreNet only")
            return update(alias) { $0.status = .failed(Self.netOnlyLine(NodeNames.name(alias)), .tryAgain) }
        }
        guard !busy.contains(alias) else {
            let step = working[alias].map { " · " + $0 } ?? ""
            let what = retry == .start ? "Start" : retry == .update ? "Update" : "Set up"
            return update(alias) { $0.status = .working("\(what) is already running" + step) }
        }
        busy.insert(alias)
        defer {
            busy.remove(alias)
            working[alias] = nil
        }
        var setup = makeSetup(alias, grant ?? BoxSetup.grant(for: alias, defaults: defaults))
        setup.mayInstallKit = kitConsent
        setup.signInOwn = KoreNetSwitch.shared?.on == true
        setup.openURL = { BoxUpgrades.shared.openURL($0) }
        let first = retry == .start ? "Starting…" : "Checking \(NodeNames.name(alias))…"
        working[alias] = first
        update(alias) { $0.status = .working(first) }
        do {
            let done = try await work(setup) { [weak self] line in
                guard let self, self.working[alias] != nil else { return }
                self.working[alias] = line
                self.update(alias) { $0.status = .working(line) }
            }
            if let done {
                done.machine.keep(alias, root: cacheRoot)
                if !NodeDirectory.isNodeKey(alias) { directory().noteFound(done.machine.hostname, alias: alias) }
                update(alias) {
                    $0.warning = done.warning
                    $0.machine = done.machine
                    $0.own = done.own
                }
            }
        } catch {
            let why = (error as? BoxSetup.Failure) ?? BoxSetup.Failure(message: "Couldn't reach \(NodeNames.name(alias))", fix: .tryAgain)
            HostLog.note(alias, "setup failed", why.message)
            if retry == .setUp, BoxSetup.isNewKey(why.message) { setUpStopped.insert(alias) }
            update(alias) { $0.status = .failed(why.message, why.fix ?? retry) }
            return
        }
        if let grant { BoxSetup.setGrant(grant, for: alias, defaults: defaults) }
        noteKeys(alias)
        working[alias] = nil
        update(alias) { $0.status = .working("Connecting…") }
        HostConnection.live(alias)?.retry()
        for attempt in 0..<3 {
            if attempt > 0 { try? await Task.sleep(for: settle) }
            await probe(alias)
            guard let status = box(alias)?.status, status == .stopped || status == .probing else { break }
        }
        if box(alias)?.status == .ready {
            update(alias) { $0.fresh = true }
            await compare(alias)
        }
    }

    private func updateBox(_ alias: String, downgrade: Bool = false) async {
        let name = NodeNames.name(alias)
        let onNet = linkOnNet(alias), over = onNet ? "over KoreNet" : "over its link"
        if let box = netBox(alias), onNet || box.caps.contains(UpdateWire.cap) || box.caps.contains(UpdateWire.pushCap) {
            var unreleased: String??
            let updates = updates(), mine = appVersion()
            let released = updates.latest.map { latest in
                ReleaseManifest.newer(latest, than: box.version) && !(mine.map { ReleaseManifest.newer($0, than: latest) } ?? false)
            } ?? false
            if !downgrade, released, box.caps.contains(UpdateWire.cap), case .asked(let version) = updates.askNow(box, mine: mine) {
                return await followUpdate(alias, box: box.alias, to: version)
            }
            if box.caps.contains(UpdateWire.pushCap), let mine {
                if !downgrade, ReleaseManifest.newer(box.version, than: mine) {
                    return update(alias) { $0.status = .failed("\(name) has kore-host \(box.version), newer than this Mac's \(mine)", .updateOlder(mine)) }
                }
                if updates.push(box, version: mine, commit: buildCommit(), downgrade: downgrade, binary: pushBinary) {
                    return await followUpdate(alias, box: box.alias, to: mine)
                }
            }
            if !downgrade, box.caps.contains(UpdateWire.cap) {
                switch updates.askNow(box, mine: mine) {
                case .asked(let version): return await followUpdate(alias, box: box.alias, to: version)
                case .notReleased(let mine): unreleased = .some(mine)
                case .unsent: break
                }
            }
            let words: String
            if downgrade {
                words = "\(name) takes no older build \(over)"
            } else if !box.caps.contains(UpdateWire.cap) {
                words = "\(name)'s kore-host is too old to update \(over)"
            } else if let unreleased {
                words = unreleased.map { "\(name) updates \(over) once Kore \($0) is released" } ?? "\(name) has the latest release"
            } else {
                words = "\(name) didn't take the update \(over)"
            }
            HostLog.note(alias, "update", words)
            return update(alias) { $0.status = .failed(words, .tryAgain) }
        }
        await perform(alias, grant: nil, retry: .update) { setup, step in try await setup.run(allow: false, step: step) }
    }

    private func followUpdate(_ alias: String, box key: String, to version: String) async {
        let name = NodeNames.name(alias)
        update(alias) { $0.status = .working("Updating \(name) to \(version)…") }
        let updates = updates()
        let started = ContinuousClock.now
        while ContinuousClock.now - started < .seconds(BoxUpdates.workingFor) {
            try? await Task.sleep(for: updateTick)
            if let work = updates.work[key] {
                guard work.done != nil else { continue }
                update(alias) { $0.status = .working("Connecting…") }
                await probe(alias)
                if box(alias)?.status == .ready { update(alias) { $0.fresh = true } }
                return
            }
            let said = updates.said[key]
            let line = said.map { $0.line.isEmpty ? "\(name) didn't update (\($0.outcome.rawValue))" : "\(name) didn't update · \($0.line)" }
                ?? "\(name) didn't update"
            update(alias) { $0.status = said?.outcome == .current ? .ready : .failed(line, .update) }
            return
        }
        update(alias) { $0.status = .failed("\(name) didn't come back on \(version) · check again", .tryAgain) }
    }

    private func linked<T>(_ alias: String, _ work: (HostConnection) async -> T) async -> T? {
        let connection = connection(alias)
        connection.retain()
        defer { connection.release() }
        let end = ContinuousClock.now + patience
        while ContinuousClock.now < end, !connection.isOnline, connection.phase != .offline || connection.dialing {
            if case .refused = connection.phase { break }
            try? await Task.sleep(for: .milliseconds(100))
        }
        guard connection.isOnline else {
            let status = Self.status(alias, phase: connection.phase, reason: connection.lastReason, lateHello: connection.lateHello)
            update(alias) { $0.status = status }
            return nil
        }
        return await work(connection)
    }

    package static func status(_ alias: String, phase: HostConnection.Phase, reason: String?, lateHello: Bool = false) -> Status {
        if lateHello { return .unreachable("\(NodeNames.name(alias)) waited too long for this Mac", .tryAgain) }
        if case .refused(let why) = phase {
            switch why {
            case .version: return .stale
            case .auth: return .noGrant
            case .replaced: return .unreachable(why.line(alias), nil)
            case .paused: return .unreachable(why.line(alias), nil)
            case .oldKey: return .unreachable(why.line(alias), nil)
            }
        }
        let unreachable = Status.unreachable("Can't reach \(NodeNames.name(alias))", .tryAgain)
        guard let ended = SSHTransport.exit(of: reason) else {
            let said = reason?.lowercased() ?? ""
            return said.contains("not found") || said.contains("no such file") ? .notSetUp : unreachable
        }
        switch ended.status {
        case AttachExit.cantRun, AttachExit.notFound: return .notSetUp
        case AttachExit.notRunning.rawValue: return .stopped
        case AttachExit.noGrant.rawValue: return .noGrant
        case AttachExit.noRuntime.rawValue: return .unreachable("\(NodeNames.name(alias)) stops kore-host when you log out · sudo loginctl enable-linger", nil)
        case AttachExit.sshFailed:
            let why = BoxSetup.sshFailure(alias, ended.line)
            return .unreachable(why.message, why.fix)
        default: return unreachable
        }
    }

    private func update(_ key: String, _ change: (inout Box) -> Void) {
        guard let alias = listedAlias(key), let i = boxes.firstIndex(where: { $0.alias == alias }) else { return }
        change(&boxes[i])
        if Self.sshOnly(boxes[i].status), netJobs(alias) != nil {
            HostLog.note(alias, "ssh line dropped", "linked on KoreNet")
            boxes[i].status = .ready
            return
        }
        if let line = Self.newKeyLine(boxes[i].status) { lookForKey(alias, line: line) }
    }

    static func sshOnly(_ status: Status) -> Bool {
        switch status {
        case .notSetUp, .noGrant, .failed(_, .trust?), .failed(_, .setUp?), .failed(_, .setUpAnyway?), .unreachable(_, .setUp?): true
        case .failed(let line, .copy?), .unreachable(let line, .copy?): BoxSetup.isNewKey(line) || line.contains("host key")
        default: false
        }
    }

    package func injectStatus(_ key: String, _ status: Status) { update(key) { $0.status = status } }

    @ObservationIgnored private var setUpStopped: Set<String> = []
    @ObservationIgnored private var scanning: Set<String> = []
    @ObservationIgnored package var keygen = BoxHostKey.keygen
    @ObservationIgnored var scanKey: (@Sendable (String, BoxShell, String) async -> (fingerprints: [String], lines: [String])?)? =
        KoreLog.isTestProcess ? nil : { @Sendable alias, shell, keygen in await BoxHostKey.scan(alias, shell: shell, keygen: keygen) }
    @ObservationIgnored var knownHosts: String?

    @ObservationIgnored package var knownKeys: (@Sendable (String, BoxShell, String) async -> Set<String>)? =
        KoreLog.isTestProcess ? nil : { @Sendable alias, shell, keygen in await BoxHostKey.known(alias, shell: shell, keygen: keygen) }
    static let keysKey = "boxHostKeys."

    func keysSeen(_ ssh: String) -> Set<String> { Set(defaults?.stringArray(forKey: Self.keysKey + ssh) ?? []) }

    private func noteKeys(_ alias: String) {
        let ssh = directory().sshAlias(forKey: alias) ?? alias
        guard let knownKeys, let defaults, !NodeDirectory.isNodeKey(ssh) else { return }
        let shell = makeSetup(alias, BoxSetup.grant(for: alias, defaults: defaults)).shell
        let keygen = keygen
        Task { @MainActor in
            let keys = await knownKeys(ssh, shell, keygen)
            guard !keys.isEmpty, box(alias) != nil else { return }
            defaults.set(keys.sorted(), forKey: Self.keysKey + ssh)
        }
    }

    private static func newKeyLine(_ status: Status) -> String? {
        switch status {
        case .failed(let line, .copy?), .unreachable(let line, .copy?): return BoxSetup.isNewKey(line) ? line : nil
        default: return nil
        }
    }

    private func lookForKey(_ alias: String, line: String) {
        guard hasSSH(alias), let scanKey, scanning.insert(alias).inserted else { return }
        let ssh = directory().sshAlias(forKey: alias) ?? alias
        let shell = makeSetup(alias, BoxSetup.grant(for: alias, defaults: defaults)).shell
        let keygen = keygen
        Task { @MainActor in
            let found = await scanKey(ssh, shell, keygen)
            scanning.remove(alias)
            guard let found, let box = box(alias), Self.newKeyLine(box.status) == line else { return }
            let against = BoxHostKey.against(keysSeen(ssh), found.lines)
            if against == .different {
                HostLog.note(alias, "host key", "different: " + found.fingerprints.joined(separator: ", "))
                update(alias) { $0.status = .failed(BoxHostKey.differentLine(ssh, found.fingerprints), .copy(BoxAddress(ssh)?.command() ?? "ssh " + ssh)) }
                return
            }
            let offer = BoxHostKey.Offer(
                ssh: ssh, fingerprints: found.fingerprints, lines: found.lines, command: BoxAddress(ssh)?.command() ?? "ssh " + ssh, moved: against == .same,
                setUp: setUpStopped.contains(alias))
            HostLog.note(alias, "host key", "new: " + found.fingerprints.joined(separator: ", "))
            update(alias) { $0.status = .failed(offer.line, .trust(offer)) }
        }
    }

    private func trust(_ offer: BoxHostKey.Offer, on alias: String) async {
        update(alias) { $0.status = .working("Trusting \(offer.ssh)'s key…") }
        let shell = makeSetup(alias, BoxSetup.grant(for: alias, defaults: defaults)).shell
        let file: String
        if let knownHosts { file = knownHosts } else { file = await BoxHostKey.knownHostsFile(offer.ssh, shell: shell) }
        switch await BoxHostKey.trust(offer, shell: shell, file: file, keygen: keygen) {
        case nil:
            HostLog.note(alias, "host key", "trusted: " + offer.fingerprints.joined(separator: ", "))
            defaults?.set(Array(keysSeen(offer.ssh).union(BoxHostKey.keys(offer.lines))), forKey: Self.keysKey + offer.ssh)
            setUpStopped.remove(alias)
            await act(offer.setUp ? .setUp : .checkAgain, on: alias)
        case .changed?:
            update(alias) { $0.status = .failed("\(offer.ssh) showed another key just now · not trusted", .checkAgain) }
        case .unreachable?:
            update(alias) { $0.status = .failed("Can't reach \(offer.ssh) to check its key again", .checkAgain) }
        case .unwritable(let path)?:
            update(alias) { $0.status = .failed("Couldn't add the key to \(path)", .copy(offer.command)) }
        }
    }

    @ObservationIgnored private var lookedOnReturn: [String: ContinuousClock.Instant] = [:]

    package func lookAgainOnReturn() {
        let now = ContinuousClock.now
        for box in boxes {
            let waits: Bool
            switch box.status {
            case .failed(_, .copy?), .unreachable(_, .copy?), .failed(_, .trust?): waits = true
            default: waits = false
            }
            guard waits, !busy.contains(box.alias), scanning.isEmpty || !scanning.contains(box.alias) else { continue }
            if let last = lookedOnReturn[box.alias], now - last < .seconds(10) { continue }
            lookedOnReturn[box.alias] = now
            let alias = box.alias
            Task { await act(.checkAgain, on: alias) }
        }
    }
}
