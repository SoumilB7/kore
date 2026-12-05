import Foundation
import KoreCore
import LinkProtocol
import Observation

/// The boxes this Mac lists: the hosts whose kore-host has answered once, and the ones added by
/// hand, each with what a probe last found and its folders. Nothing dials until a box is asked
/// about (its row opened): never on a timer. The other SSH hosts are suggestions for adding one.
@MainActor @Observable
package final class BoxList {
    package enum Status: Equatable, Sendable {
        /// Not probed this run.
        case unknown
        case probing
        /// kore-host answered.
        case ready
        /// SSH worked, but kore-host isn't on the box (or can't run there).
        case notSetUp
        /// kore-host is on the box, but its service isn't running.
        case stopped
        /// The box has no grant for this Mac, or turned its grant away.
        case noGrant
        /// The box's kore-host is too old to talk to this Kore.
        case stale
        /// Setting up, updating or starting: the step under way.
        case working(String)
        /// A step failed: why, and what fixes it.
        case failed(String, Action?)
        /// SSH or kore-host didn't answer: why, and what fixes it.
        case unreachable(String, Action?)
    }

    /// What a box's line offers.
    package typealias Action = BoxFix

    /// The one line under an opened box, and the action beside it.
    package struct Note: Equatable, Sendable {
        package var line: String
        package var action: Action?

        package init(line: String, action: Action? = nil) {
            self.line = line
            self.action = action
        }

        /// What else the line offers after its action: beside Trust, Copy (for Terminal) and Check
        /// again; after a step the user does outside Kore (a Copy), Check again right there.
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
        /// Its kore-host answered, but is older than this Kore's.
        package var older = false
        /// Set up or updated a moment ago: "Ready" until the next probe.
        package var fresh = false
        /// Set up fine, with a catch to say (linger off).
        package var warning: String?
        /// Kore's tailnet there as Set up's last step left it (said with "Ready").
        package var own: NetNodeWire.Own?
        /// What the machine is, as last found (kept across runs).
        package var machine: BoxMachine?
        /// What it lacks next to this Mac, as last compared.
        package var parity: BoxParity?
        package var id: String { alias }

        package init(alias: String) { self.alias = alias }

        /// kore-host before 0.3.7: no `rekey`, so a Mac's new identity key never gets in there.
        package static func beforeRekey(_ version: String) -> Bool {
            let parts = HostWire.versionParts(version)
            return !parts.isEmpty && parts.lexicographicallyPrecedes([0, 3, 7])
        }

        /// The hover card's line: what kind of machine, and how kore-host runs there.
        package var kind: String? { machine?.kind }

        /// Its folders can be browsed: kore-host answered (or answered before and is being
        /// asked again); never while it's set up, updated or can't be reached.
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
                // A box from before 0.3.7 can't take this Mac's new key: Set up updates it.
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
                // A Mac's key replaced there over SSH: the owner's to know, whoever did it.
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
    /// Kore's copies of the boxes (`Kore/hosts`): KoreNet's folders are beside it (`nodes/`,
    /// `net/`). Tests point it at their own.
    @ObservationIgnored package var cacheRoot: URL
    @ObservationIgnored private var probes: [String: Task<Void, Never>] = [:]
    @ObservationIgnored private var rekeys: (any NSObjectProtocol)?
    @ObservationIgnored private var busy: Set<String> = []
    /// Set up, Update or Start under way, by box: the step it's on (a second press says so, and
    /// no probe meanwhile puts the box's old line back).
    @ObservationIgnored private var working: [String: String] = [:]
    /// KoreNet's switch (Kore: the shared one; tests: theirs or none): a forgotten box's pin in
    /// this Mac's book goes, and phones hear the directory.
    @ObservationIgnored package var net: @MainActor () -> KoreNetSwitch? = { KoreNetSwitch.shared }
    /// KoreNet's boxes (Kore: the shared directory; tests: theirs).
    @ObservationIgnored package var directory: @MainActor () -> NodeDirectory = { .shared }
    /// The user said yes to Swift's Linux kit this run (asked once, on the box's line).
    @ObservationIgnored private var kitConsent = false
    /// How long a probe waits for kore-host's state.
    @ObservationIgnored package var patience: Duration = .seconds(20)

    /// The box's link on KoreNet, for Check again (a test's own: now and after its probe alike).
    @ObservationIgnored package var onNet: (@MainActor (String) -> Bool)?
    /// The box as its link knows it while that link is up (on KoreNet or SSH's), for Update.
    /// Kore's list (`shared`) asks the alias's live link; any other list (a test's) has none
    /// unless it sets its own, so another test's link to the same alias is never its.
    @ObservationIgnored package var netBox: @MainActor (String) -> BoxUpdates.Box? = { _ in nil }
    /// Whether the box's link is up on KoreNet, else on SSH's route (`shared`: the live link's).
    @ObservationIgnored package var linkOnNet: @MainActor (String) -> Bool = { _ in true }
    /// A box's setup jobs over its link while that link is up, on KoreNet or SSH's route; nil
    /// when it isn't (`shared`: the live link's).
    @ObservationIgnored package var netJobs: @MainActor (String) -> NetJobs? = { _ in nil }

    /// `shared`'s: the alias's live link, whoever holds it.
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
    /// Box updates over the link (Kore: the shared one).
    @ObservationIgnored package var updates: @MainActor () -> BoxUpdates = { .shared }
    /// This Kore's version (tests: theirs).
    @ObservationIgnored package var appVersion: () -> String? = { HostWire.appVersion }
    /// This Kore's source commit, for the push's audit (tests: theirs).
    @ObservationIgnored package var buildCommit: () -> String? = { BoxHostBuild.here.commit }
    /// This Mac's kore-host for a box's platform, to push over the link (tests: theirs).
    @ObservationIgnored package var pushBinary: @Sendable (String) async throws -> (url: URL, temporary: Bool) = { platform in
        try await BoxBinary.local(BoxBinary.Request(platform: platform))
    }
    /// How often an update over KoreNet is looked at while it runs.
    @ObservationIgnored package var updateTick: Duration = .seconds(1)

    /// The box's link on KoreNet: up there now, or asleep and last up there (`before`: the up it
    /// was last). Nil when it isn't.
    private struct NetLink { let before: Int? }
    private func netLink(_ alias: String) -> NetLink? {
        if let onNet { return onNet(alias) ? NetLink(before: nil) : nil }
        let link = connection(alias)
        let up = link.isOnline && link.route?.isNet == true
        guard up || (!link.isOnline && link.netUpAt != nil) else { return nil }
        return NetLink(before: link.netUpAt)
    }

    /// After a probe: the link was up on KoreNet (still, or again since `net`).
    private func upOnNet(_ alias: String, since net: NetLink) -> Bool {
        if let onNet { return onNet(alias) }
        let link = connection(alias)
        return (link.isOnline && link.route?.isNet == true) || link.netUpAt != net.before
    }

    /// A line only SSH can answer again: a host key's, a Trust's, Set up's, a command copied for
    /// Terminal (its key, a reset), or steps under way (Trust's own look after).
    static func sshLine(_ status: Status?) -> Bool {
        switch status {
        case .failed?, .working?, .unreachable(_, .copy?)?: true
        default: false
        }
    }

    /// Between tries to reach a box its setup just started.
    @ObservationIgnored package var settle: Duration = .seconds(1)

    private static let listedKey = "boxHosts"
    /// Set once the boxes listed before each Mac named its own grant keep the name they were set
    /// up with by hand.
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

    /// The kept boxes that are aliases or destinations (`BoxAddress`): any other is left out on
    /// load, and one kept twice is listed once.
    private var listed: [String] {
        var seen = Set<String>()
        let directory = directory()
        return (defaults?.stringArray(forKey: Self.listedKey) ?? []).filter { key in
            // A KoreNet id is one when its box is in this list's directory and its alias, if it
            // still has one (its SSH route forgotten, KoreNet carries it), is.
            // One claimed over KoreNet (enrolled there, no alias at all) is listed by its id too.
            let valid = NodeDirectory.isNodeKey(key) ? directory.all[key.lowercased()].map { $0.ssh.map(BoxAddress.valid) ?? ($0.rekeyed || $0.enrolled) } == true : BoxAddress.valid(key)
            return valid && seen.insert(key).inserted
        }
    }

    /// The list again from what's kept; what's known of each box stays.
    package func reload() {
        let old = Dictionary(boxes.map { ($0.alias, $0) }, uniquingKeysWith: { a, _ in a })
        boxes = listed.map { alias in
            var box = old[alias] ?? Box(alias: alias)
            if box.folders.isEmpty { box.folders = HostCache(alias: alias, root: cacheRoot).state()?.folders ?? [] }
            if box.machine == nil { box.machine = BoxMachine.cached(alias, root: cacheRoot) }
            return box
        }
    }

    /// A box's stores moved from `old` (its alias) to `new` (its KoreNet id): its row goes by the
    /// id from now on, with what's known of it (status, folders, machine). `NodeMigration` already
    /// rewrote the kept list; a row the id has already is the one kept.
    package func rekeyed(from old: String, to new: String) {
        guard old != new, let i = boxes.firstIndex(where: { $0.alias == old }) else { return }
        if boxes.contains(where: { $0.alias == new }) {
            boxes.remove(at: i)
        } else {
            boxes[i].alias = new
        }
        reload()
    }

    /// Follows each rekey posted on `center` (`koreNodeRekeyed`): Kore's own list does, from the
    /// start.
    package func follow(_ center: NotificationCenter) {
        if let rekeys { center.removeObserver(rekeys) }
        // Posted on the main actor (`NodeRekeyer`): followed before the post returns.
        rekeys = center.addObserver(forName: .koreNodeRekeyed, object: nil, queue: nil) { [weak self] note in
            guard let old = note.userInfo?["old"] as? String, let new = note.userInfo?["new"] as? String else { return }
            if Thread.isMainThread {
                MainActor.assumeIsolated { self?.rekeyed(from: old, to: new) }
            } else {
                Task { @MainActor in self?.rekeyed(from: old, to: new) }
            }
        }
    }

    /// SSH hosts not listed yet, for Add a box…, those starting with `typed` first.
    package func suggestions(_ typed: String = "") -> [String] {
        let shown = Set(listed)
        let typed = typed.trimmingCharacters(in: .whitespaces).lowercased()
        let rest = hosts().filter { !shown.contains($0) }
        return typed.isEmpty ? rest : rest.filter { $0.lowercased().hasPrefix(typed) } + rest.filter { !$0.lowercased().hasPrefix(typed) && $0.lowercased().contains(typed) }
    }

    /// What's typed as a box, trimmed: an alias from the SSH config or `user@host[:port]`; nil when
    /// it can't be one. The panel, the popup and sync all check with `BoxAddress` (letters, digits,
    /// `._-`, never an option or a shell character).
    package static func alias(_ typed: String) -> String? {
        BoxAddress(typed)?.name
    }

    /// Add a box…: listed from now on (in Kore's own list, not the SSH config), answered or not.
    package func add(_ typed: String) {
        // A box known on KoreNet only (no SSH alias to name it by): listed by its id.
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

    /// Forgets a box on this Mac, by any key it goes by (its alias or its KoreNet id): every
    /// trace of it here goes (`BoxForget`), so adding it again is a first add. Nothing changes on
    /// the box.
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

    /// At launch, after the rekeys are finished: KoreNet's entries and this Mac's book records of
    /// boxes no longer listed go (a Remove that left them, or a crash mid-Remove). Twice is once.
    @discardableResult
    package func dropOrphans() -> [String] {
        forgetter.dropOrphans(listed: listed)
    }

    private var forgetter: BoxForget {
        BoxForget(defaults: defaults, directory: directory(), hosts: cacheRoot, net: net())
    }

    /// The listed box `key` names: its alias as listed, or the box listed under its other key
    /// (listed by alias while KoreNet keys it by id, or the other way round).
    package func box(_ key: String) -> Box? {
        if let box = boxes.first(where: { $0.alias == key }) { return box }
        return listedAlias(key).flatMap { alias in boxes.first { $0.alias == alias } }
    }

    /// The alias a box is listed under, for a key that isn't one: the KoreNet id an alias
    /// moved to, or the alias behind an id. Nil when no listed box goes by it.
    package func listedAlias(_ key: String) -> String? {
        if boxes.contains(where: { $0.alias == key }) { return key }
        let entries = directory().all
        guard !entries.isEmpty else { return nil }
        // Its KoreNet entry, by id or by the alias it was set up by: the box goes by both.
        guard let entry = entries[key.lowercased()] ?? entries.values.first(where: { $0.ssh == key }) else { return nil }
        let names = Set([entry.id.raw, entry.ssh].compactMap { $0 })
        return boxes.first { names.contains($0.alias) }?.alias
    }

    /// The box's link, for what holds it a while (its agents popup): retain, then release.
    package func link(_ alias: String) -> HostConnection { connection(alias) }

    /// Dials the box's kore-host once: its state and folders, then the link closes unless a window
    /// holds it. A probe already under way is the one waited on.
    package func probe(_ alias: String) async {
        // A set-up's steps own the line until they end (the probe after them is its own).
        if working[listedAlias(alias) ?? alias] != nil { return }
        if let running = probes[alias] { return await running.value }
        let task = Task { await run(alias) }
        probes[alias] = task
        await task.value
        probes[alias] = nil
    }

    /// A folder already on the box, added to what it serves.
    package func addFolder(_ alias: String, path: String) async -> Result<BoxFolder, HostRefusal> {
        await linked(alias) { connection in
            let result = await connection.addFolder(path)
            if case .success = result { self.update(alias) { $0.folders = connection.folders } }
            return result
        } ?? .failure(HostRefusal(message: "Can't reach \(NodeNames.name(alias))"))
    }

    private func run(_ key: String) async {
        let alias = listedAlias(key) ?? key
        // Set up is copying or granting: its own probe comes after, this one would only put the
        // box's old line ("doesn't know this Mac") back over its steps.
        guard working[alias] == nil else { return }
        update(alias) {
            $0.status = .probing
            $0.fresh = false
        }
        // The machine, once per box (kept after): on KoreNet, by the link once it's up (never SSH
        // beside a live link); else beside the link, over its own SSH session.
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
        // U0: reached over SSH, it moves to KoreNet when it isn't there yet (KoreNet on).
        if found != nil || box(alias)?.status == .stale { KoreNetSwitch.shared?.upgrades?.reached(alias, fresh: true) }
        _ = await finding?.value
        // A box reached over KoreNet only is looked at once its link is up (never waited on here).
        if wantsMachine, finding == nil, box(alias)?.machine == nil, netJobs(alias) != nil || hasSSH(alias) { await detect(alias, beside: true) }
    }

    // MARK: Over KoreNet first

    /// The link's setup jobs (`host.job`): what the box takes, and one job's run.
    package struct NetJobs {
        package var caps: [String]
        package var run: @MainActor (JobWire.Ask) async -> JobWire.Result?

        package init(caps: [String], run: @escaping @MainActor (JobWire.Ask) async -> JobWire.Result?) {
            self.caps = caps
            self.run = run
        }
    }

    /// Where the look at a box runs: over SSH (no link up yet: first setup), over the link (its
    /// end), or nowhere.
    private enum JobRoute {
        case ssh
        case net(BoxRan)
        case failed(BoxSetup.Failure)
    }

    /// The look at a box: over SSH only while no link is up and it has an alias (first setup: no
    /// kore-host to ask yet); else asked over the link.
    private func lookRoute(_ alias: String, _ ask: JobWire.Ask) async -> JobRoute {
        if netJobs(alias) == nil, hasSSH(alias) { return .ssh }
        switch await job(alias, ask) {
        case .success(let ran): return .net(ran)
        case .failure(let why): return .failed(why)
        }
    }

    /// A job over the box's link, on KoreNet or SSH's route, never as a shell over SSH (the
    /// owner's rule: Kore and kore-host collaborate, this Mac isn't the box's owner). With no link
    /// up it waits for one (`linkWait`); a box whose kore-host takes no jobs needs an update first.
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

    /// The box goes by an SSH alias (its own, or a rekeyed box's): SSH may be its fallback. A box
    /// claimed over KoreNet has none, and nothing of it goes over SSH.
    private func hasSSH(_ alias: String) -> Bool { directory().sshAlias(forKey: alias) != nil }

    /// How long a job on a box reached over KoreNet only waits for its link to come back.
    @ObservationIgnored package var linkWait: Duration = .seconds(20)

    /// The box's link up on KoreNet within `linkWait`, or nil.
    private func waitForLink(_ alias: String) async -> NetJobs? {
        let clock = ContinuousClock()
        let until = clock.now + linkWait
        while clock.now < until {
            try? await Task.sleep(for: .milliseconds(250))
            if let jobs = netJobs(alias) { return jobs }
        }
        return nil
    }

    /// A linked box whose kore-host takes no jobs (0.3.10): updated first, over its link.
    package static func needsUpdate(_ name: String) -> BoxSetup.Failure {
        BoxSetup.Failure(message: "\(name) needs a kore-host update for this", fix: .update)
    }

    /// No machine known yet, so nothing to install from: why, from the link, with nothing run
    /// (0.3.10b O1: a linked 0.3.10 box said "Check mybox first", and its check can only fail the
    /// same way). Linked with no jobs: it needs an update; reached over KoreNet only with its link
    /// down: that; else check it first.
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

    // MARK: The machine

    /// Finds what the box is (one ssh session, reading only) and keeps it; compares it with this
    /// Mac again. Nil, with the line set, when ssh failed; `beside` a probe's link, whose own
    /// answer is the line, it never sets it.
    @discardableResult
    package func detect(_ alias: String, deep: Bool = true, beside: Bool = false) async -> BoxMachine? {
        try? await look(alias, deep: deep, beside: beside).get()
    }

    /// `detect`, with why it failed (Check again says it).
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
            // Only when nothing better is known: the link's own answer says more.
            if beside {} else if case .probing = box(alias)?.status {} else if box(alias)?.status != .ready {
                update(alias) { $0.status = .unreachable(error.message, error.fix) }
            }
            return .failure(error)
        }
    }

    /// This Mac as a box would be found: once a run, again with `refresh`.
    @ObservationIgnored private var mac: BoxMachine?
    @ObservationIgnored package var findMac: @Sendable () async -> BoxMachine? = { await MacMachine.find() }

    /// Each box's logins as last said (this Mac's, the box's): a compare after a fresh look at the
    /// machine (an install's) keeps them.
    @ObservationIgnored private var logins: [String: (mac: [String: BoxLogin], box: [String: BoxLogin])] = [:]

    /// The box against this Mac, from the machines as found and the logins each side said (nil:
    /// as they were last said).
    package func compare(_ alias: String, macLogins: [String: BoxLogin]? = nil, boxLogins: [String: BoxLogin]? = nil, refresh: Bool = false) async {
        guard let key = listedAlias(alias), let machine = box(key)?.machine else { return }
        let said = (mac: macLogins ?? logins[key]?.mac ?? [:], box: boxLogins ?? logins[key]?.box ?? [:])
        logins[key] = said
        if mac == nil || refresh { mac = await findMac() }
        guard let mac else { return }
        update(key) { $0.parity = BoxParity.compare(mac: mac, box: machine, name: alias, macLogins: said.mac, boxLogins: said.box) }
    }

    /// Installs or updates a CLI there, then finds the machine again and says how it went: nil
    /// when the CLI is there and not older than this Mac's; else the failure's one line (the
    /// script's own last line, a timeout, a look afterwards that failed, a version unchanged).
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
            // Every install ends with a fresh look, failed or not: the card shows what's there now.
            let found = await detect(alias)
            guard ran.ok else {
                return BoxSetup.Failure(message: "\(agent.rawValue) didn't install" + (ran.lastLine.isEmpty ? "" : ": " + ran.lastLine), fix: nil)
            }
            guard let found else { return BoxSetup.Failure(message: "\(agent.rawValue) installed, but \(name) didn't answer after", fix: .tryAgain) }
            guard found.has(agent.rawValue) || found.versions[agent.rawValue] != nil else {
                return BoxSetup.Failure(message: "\(agent.rawValue) installed, but \(name) doesn't find it on its PATH", fix: nil)
            }
            // The same version as before and still older than this Mac's: the update didn't take.
            if let now = found.versions[agent.rawValue], let before = machine.versions[agent.rawValue],
                BoxMachine.versionParts(before) == BoxMachine.versionParts(now),
                let here = mac?.versions[agent.rawValue], BoxMachine.older(now, than: here), let shown = BoxMachine.majorMinor(now)
            {
                return BoxSetup.Failure(message: "\(agent.rawValue) is still \(shown) on \(name)", fix: nil)
            }
            return nil
        }
    }

    /// A tool that installs without a password there (Homebrew), then the machine again.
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

    /// This Mac's git name and email, set there.
    package func setGitIdentity(name: String?, email: String?, on alias: String) async -> BoxSetup.Failure? {
        let ran: BoxRan
        switch await job(alias, JobWire.Ask(id: "", job: .git, name: name, email: email)) {
        case .success(let done): ran = done
        case .failure(let why): return why
        }
        await detect(alias, deep: false)
        return ran.ok ? nil : BoxSetup.Failure(message: "git on \(NodeNames.name(alias)) didn't take it: \(ran.lastLine)")
    }

    // MARK: Setting a box up

    /// The line's action: set up (or grant this Mac again), start the service, update, try again,
    /// install a tool, or install Swift's Linux kit and set up again. Set up agents, Fix, Copy and
    /// Show log are the view's.
    package func act(_ action: Action, on key: String) async {
        // Devices names a box by its KoreNet id, the Welcome by its alias: the listed one. One
        // known on KoreNet but not listed (claimed there) is listed now, so its card says how it went
        // (0.3.10b: Check again over KoreNet left the card blank).
        if listedAlias(key) == nil, NodeDirectory.isNodeKey(key), directory().all[key.lowercased()] != nil { add(key) }
        let alias = listedAlias(key) ?? key
        switch action {
        case .setUp, .update:
            // Restarting it ends the turns running there: asked once first.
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
            // Its link on KoreNet and no line only SSH answers: the link first, and answered over
            // KoreNet that's the answer. Its SSH alias may name an address nothing answers (an old
            // LAN one): never waited on then.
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

    /// kore-host on the box, its service, and this Mac's grant (named after this Mac), then the link.
    package func setUp(_ alias: String) async {
        let grant = BoxSetup.macGrantName()
        await perform(alias, grant: grant, retry: .setUp) { setup, step in try await setup.run(allow: true, step: step) }
    }

    /// Runs one of the box's steps, then reaches it, a few times while its service comes up.
    private func perform(
        _ alias: String, grant: String?, retry: Action,
        _ work: @escaping @MainActor (BoxSetup, @escaping @MainActor @Sendable (String) -> Void) async throws -> BoxSetup.Done?
    ) async {
        guard box(alias) != nil else {
            // Nothing listed by that key: nothing to show a line on, so it's in the log.
            return HostLog.note(alias, "setup", "not listed here")
        }
        // Set up, Start and Update over SSH: a box reached over KoreNet only has none to go by.
        guard hasSSH(alias) else {
            HostLog.note(alias, "setup", "no SSH: reached over KoreNet only")
            return update(alias) { $0.status = .failed(Self.netOnlyLine(NodeNames.name(alias)), .tryAgain) }
        }
        guard !busy.contains(alias) else {
            // Pressed again while it runs: the line says so, with the step it's on.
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
        // Kore's tailnet is how this Mac reaches its boxes by default: Set up signs it in there.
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
            // A new host key stopped Set up: its Trust goes on with it.
            if retry == .setUp, BoxSetup.isNewKey(why.message) { setUpStopped.insert(alias) }
            update(alias) { $0.status = .failed(why.message, why.fix ?? retry) }
            return
        }
        if let grant { BoxSetup.setGrant(grant, for: alias, defaults: defaults) }
        noteKeys(alias)
        // The box's part is done: probes may say how it is from here.
        working[alias] = nil
        update(alias) { $0.status = .working("Connecting…") }
        // A window already on the box dials again now.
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

    // MARK: Updating a box

    /// Update, over the box's link while it's on KoreNet (0.3.10: it went over SSH, which said
    /// "this goes over SSH, and SSH doesn't answer" with the box linked): the latest release when
    /// one is as new as this Kore (`host.update`: the box fetches it, or takes this Mac's checked
    /// copy); else this Mac's own build, pushed (`host.update.push`, a full grant's, the owner's
    /// OK). An older build than the box's goes only when picked (`downgrade`). SSH only when the
    /// link can do neither; one that doesn't answer then says so plainly.
    private func updateBox(_ alias: String, downgrade: Bool = false) async {
        let name = NodeNames.name(alias)
        // Linked (on KoreNet or SSH's route), the update is the link's request. Only a kore-host
        // too old to take one over an SSH link is put there again over SSH, as Set up puts it
        // (nothing there could be asked); on KoreNet never.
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
            // A box that takes no push: the latest release even when this Kore is newer, else why not.
            if !downgrade, box.caps.contains(UpdateWire.cap) {
                switch updates.askNow(box, mine: mine) {
                case .asked(let version): return await followUpdate(alias, box: box.alias, to: version)
                case .notReleased(let mine): unreleased = .some(mine)
                case .unsent: break
                }
            }
            // Linked, it never goes over SSH (the owner's rule): why not, plainly.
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

    /// An update asked for over KoreNet, on the box's line until the box restarts on it (then
    /// looked at as after Set up), or says why not.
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
            // Its answer ended it: busy, current, or failed, in the box's own words.
            let said = updates.said[key]
            let line = said.map { $0.line.isEmpty ? "\(name) didn't update (\($0.outcome.rawValue))" : "\(name) didn't update · \($0.line)" }
                ?? "\(name) didn't update"
            update(alias) { $0.status = said?.outcome == .current ? .ready : .failed(line, .update) }
            return
        }
        update(alias) { $0.status = .failed("\(name) didn't come back on \(version) · check again", .tryAgain) }
    }

    // MARK: Reaching a box

    /// Runs `work` while the box is linked (dialling it if no window holds it), or says why it
    /// can't be: nil then, the status set.
    private func linked<T>(_ alias: String, _ work: (HostConnection) async -> T) async -> T? {
        let connection = connection(alias)
        connection.retain()
        defer { connection.release() }
        let end = ContinuousClock.now + patience
        // `.offline` with a dial under way isn't an end: a first add's tailnet try turned away
        // (the box still holds this Mac's old key) falls back to SSH at once, and that SSH link
        // gives the box the new key. Only an end with no dial after it is one.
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

    /// Why a box didn't link, from how its link ended: ssh's exit status (attach's own codes, the
    /// shell's 126 and 127, ssh's 255) or the box's refusal.
    package static func status(_ alias: String, phase: HostConnection.Phase, reason: String?, lateHello: Bool = false) -> Status {
        if lateHello { return .unreachable("\(NodeNames.name(alias)) waited too long for this Mac", .tryAgain) }
        if case .refused(let why) = phase {
            switch why {
            case .version: return .stale
            case .auth: return .noGrant
            // Another Kore here took over: nothing to set up, and setting up would log it out.
            case .replaced: return .unreachable(why.line(alias), nil)
            case .paused: return .unreachable(why.line(alias), nil)
            case .oldKey: return .unreachable(why.line(alias), nil)
            }
        }
        let unreachable = Status.unreachable("Can't reach \(NodeNames.name(alias))", .tryAgain)
        guard let ended = SSHTransport.exit(of: reason) else {
            // A link that ended without ssh's status: what it said.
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
        // Linked on KoreNet, what only SSH answers never shows nor waits (a host key's Trust,
        // Set up): the link is the way to the box, and it answers.
        if Self.sshOnly(boxes[i].status), netJobs(alias) != nil {
            HostLog.note(alias, "ssh line dropped", "linked on KoreNet")
            boxes[i].status = .ready
            return
        }
        if let line = Self.newKeyLine(boxes[i].status) { lookForKey(alias, line: line) }
    }

    /// A line only SSH answers: Set up's, or a host key's (Trust, a new or changed key).
    static func sshOnly(_ status: Status) -> Bool {
        switch status {
        case .notSetUp, .noGrant, .failed(_, .trust?), .failed(_, .setUp?), .failed(_, .setUpAnyway?), .unreachable(_, .setUp?): true
        case .failed(let line, .copy?), .unreachable(let line, .copy?): BoxSetup.isNewKey(line) || line.contains("host key")
        default: false
        }
    }

    /// Puts a status on a box's line as a step would (tests).
    package func injectStatus(_ key: String, _ status: Status) { update(key) { $0.status = status } }

    // MARK: A new host key

    /// Set up was stopped by a new host key: its Trust goes on with Set up.
    @ObservationIgnored private var setUpStopped: Set<String> = []
    @ObservationIgnored private var scanning: Set<String> = []
    /// ssh-keygen (tests: a stand-in).
    @ObservationIgnored package var keygen = BoxHostKey.keygen
    /// Looks for a new host key's fingerprint (`BoxHostKey.scan`); tests set their own, and a test
    /// process without one never runs ssh for it.
    @ObservationIgnored package var scanKey: (@Sendable (String, BoxShell, String) async -> (fingerprints: [String], lines: [String])?)? =
        KoreLog.isTestProcess ? nil : { @Sendable alias, shell, keygen in await BoxHostKey.scan(alias, shell: shell, keygen: keygen) }
    /// Where Trust writes (tests: theirs); nil: the file ssh's config names.
    @ObservationIgnored package var knownHosts: String?

    /// The keys ssh trusts a box with (`BoxHostKey.known`); tests set their own, as `scanKey`.
    @ObservationIgnored package var knownKeys: (@Sendable (String, BoxShell, String) async -> Set<String>)? =
        KoreLog.isTestProcess ? nil : { @Sendable alias, shell, keygen in await BoxHostKey.known(alias, shell: shell, keygen: keygen) }
    static let keysKey = "boxHostKeys."

    /// The SSH keys a box last had over `ssh`: what a new one is compared with. None for a box
    /// Kore hasn't reached over it since it keeps them, or one forgotten.
    package func keysSeen(_ ssh: String) -> Set<String> { Set(defaults?.stringArray(forKey: Self.keysKey + ssh) ?? []) }

    /// ssh just reached the box, so its key is one known_hosts holds: kept, for when its address changes.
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

    /// A status that's ssh's "host key is new" (before its fingerprint is known).
    private static func newKeyLine(_ status: Status) -> String? {
        switch status {
        case .failed(let line, .copy?), .unreachable(let line, .copy?): return BoxSetup.isNewKey(line) ? line : nil
        default: return nil
        }
    }

    /// The key the box shows, captured by ssh: the line then shows its fingerprint and Trust.
    /// While ssh can't get it, the line stays as it was (Copy, Check again).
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

    /// Trust: the key added as ssh's `accept-new` adds it (only while the box still shows it),
    /// then Set up goes on, or the box is looked at again.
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

    // MARK: Back from outside Kore

    @ObservationIgnored private var lookedOnReturn: [String: ContinuousClock.Instant] = [:]

    /// Kore came to the front again: a box whose line waits on something done outside Kore (a
    /// command copied for Terminal, a host key) is looked at again, at most every 10 s each.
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
